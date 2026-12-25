package com.usagelimits.core.cliproxy

import com.usagelimits.core.auth.OAuthCredentials
import com.usagelimits.core.cliproxy.CliProxyRefusedException.Reason
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.network.HttpClient
import com.usagelimits.core.network.HttpResponse
import com.usagelimits.core.network.JsonSupport
import com.usagelimits.core.network.ProviderEndpoints
import com.usagelimits.core.network.ProviderException
import com.usagelimits.providers.UsageProvider
import com.usagelimits.providers.UsageResult
import com.usagelimits.providers.antigravity.AntigravityProvider
import com.usagelimits.providers.claude.ClaudeProvider
import com.usagelimits.providers.claude.ClaudeUsageParser
import com.usagelimits.providers.codex.CodexProvider
import com.usagelimits.providers.xai.XaiProvider
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.InternalCoroutinesApi
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.job
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import okhttp3.Call
import okhttp3.ConnectionPool
import okhttp3.EventListener
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.Response
import okio.Buffer
import java.io.IOException
import java.util.concurrent.TimeUnit

/**
 * Nothing more may be asked for this account. Not a [ProviderException], because the providers catch
 * those per host or per view and would go on asking.
 */
internal sealed class CliProxyHaltException(message: String) : Exception(message)

/** The server answered with an [outcome] that ends the pass. It is stored with the server only. */
internal class CliProxyStoppedException(val outcome: CliProxyOutcome) :
    CliProxyHaltException("The CLIProxyAPI pass ended: ${outcome.name}")

/** The app itself sent nothing, so there is no outcome to store. */
internal class CliProxyRefusedException(val reason: Reason) :
    CliProxyHaltException("No CLIProxyAPI request was sent: ${reason.name}") {

    enum class Reason {
        /** The request is not on [CliProxyAllowlist], or the address is none OkHttp can use. */
        NOT_ALLOWED,

        /** The gate is closed, after a rejected key or during a ban. */
        HELD,

        /** There is no key, it could not be read, or no header can carry it. */
        KEY_UNAVAILABLE,
    }
}

/**
 * The only code that sends the management key.
 *
 * [key] is read for each request and never kept. [maySend] is asked last, directly before each
 * send. [report] is told every list outcome and every call outcome that stops the pass, before the
 * caller sees it; recording it where [maySend] looks is what stops a request that was waiting.
 */
internal class CliProxyClient @androidx.annotation.VisibleForTesting internal constructor(
    private val address: CliProxyAddress,
    private val key: suspend () -> String?,
    private val maySend: suspend () -> Boolean,
    private val report: suspend (CliProxyOutcome) -> Unit,
    private val calls: Call.Factory,
) {
    constructor(
        address: CliProxyAddress,
        key: suspend () -> String?,
        maySend: suspend () -> Boolean,
        report: suspend (CliProxyOutcome) -> Unit,
    ) : this(address, key, maySend, report, transport)

    private val upstreamSlots = Semaphore(MAX_UPSTREAM_REQUESTS)

    /** @throws CliProxyRefusedException when nothing was sent */
    suspend fun listAccounts(): CliProxyList {
        val answer = send(CliProxyAllowlist.LIST)
        return CliProxyProtocol.readList(answer.status, answer.body).also { report(it.outcome) }
    }

    /**
     * Lets the server send one provider request with the credential [authIndex].
     *
     * @throws CliProxyRefusedException when nothing was sent
     */
    suspend fun call(
        authIndex: String,
        provider: ProviderId,
        method: String,
        url: String,
        headers: Map<String, String>,
        body: String?,
    ): CliProxyReply {
        val payload = buildJsonObject {
            put("auth_index", authIndex)
            put("method", method)
            put("url", url)
            putJsonObject("header") { headers.forEach { (name, value) -> put(name, value) } }
            if (body != null) put("data", body)
        }
        return upstreamSlots.withPermit {
            val answer = send(CliProxyAllowlist.CALL, provider, payload)
            // Reported before the slot is free, so that a waiting call cannot slip out in between.
            CliProxyProtocol.readCall(answer.status, answer.body).also { if (it.outcome.stopsPass) report(it.outcome) }
        }
    }

    /** A null [status] is a transport failure. */
    private class Answer(val status: Int?, val body: String)

    private suspend fun send(
        route: CliProxyAllowlist.Route,
        provider: ProviderId? = null,
        payload: JsonObject? = null,
    ): Answer = withContext(Dispatchers.IO) {
        if (!CliProxyAllowlist.allows(route, provider, payload)) throw CliProxyRefusedException(Reason.NOT_ALLOWED)
        // The address rules admit a few names OkHttp does not, such as broken punycode.
        val url = (address.base + API_ROOT + route.route).toHttpUrlOrNull()
            ?: throw CliProxyRefusedException(Reason.NOT_ALLOWED)
        val request = Request.Builder()
            .url(url)
            .header("Authorization", "Bearer ${currentKey()}")
            .header("Accept", "application/json")
            .method(route.method, payload?.let { HttpClient.jsonBody(it.toString()) })
            .build()
        // Last, so that nothing this request waited for can outdate the answer.
        if (!maySend()) throw CliProxyRefusedException(Reason.HELD)
        execute(request)
    }

    private suspend fun currentKey(): String {
        val stored = try {
            key()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            null
        }
        // Outside printable ASCII no header can carry the key.
        if (stored.isNullOrBlank() || stored.any { it !in ' '..'~' }) {
            throw CliProxyRefusedException(Reason.KEY_UNAVAILABLE)
        }
        return stored
    }

    @OptIn(InternalCoroutinesApi::class)
    private suspend fun execute(request: Request): Answer {
        val context = currentCoroutineContext()
        val call = calls.newCall(request)
        // OkHttp repeats a request after "503, Retry-After: 0" even with every retry switched off.
        var refusedFollowUp: Int? = null
        call.addEventListener(object : EventListener() {
            override fun followUpDecision(call: Call, networkResponse: Response, nextRequest: Request?) {
                if (nextRequest == null) return
                refusedFollowUp = networkResponse.code
                call.cancel()
            }
        })
        // Cancel the OkHttp call as soon as the coroutine starts cancelling, so a blocked read ends.
        val cancellation = context.job.invokeOnCompletion(onCancelling = true, invokeImmediately = true) { cause ->
            if (cause != null) call.cancel()
        }
        return try {
            context.ensureActive()
            call.execute().use { Answer(it.code, readBody(it)) }
        } catch (_: IOException) {
            context.ensureActive()
            Answer(refusedFollowUp, "")
        } finally {
            cancellation.dispose()
        }
    }

    /** Only a 200 and a 403 are read further. A body over the limit reads as an unexpected answer. */
    private fun readBody(response: Response): String {
        if (response.code != 200 && response.code != 403) return ""
        val capped = response.peekBody(MAX_BODY_BYTES + 1)
        return if (capped.contentLength() > MAX_BODY_BYTES) "" else capped.string()
    }

    companion object {
        private const val API_ROOT = "/v8/management"
        private const val MAX_UPSTREAM_REQUESTS = 3
        private const val MAX_BODY_BYTES = 8L * 1024 * 1024

        /** Without cache, cookie jar, authenticator and interceptors, which OkHttp leaves out by default. */
        @get:androidx.annotation.VisibleForTesting
        internal val transport: OkHttpClient by lazy {
            OkHttpClient.Builder()
                .followRedirects(false)
                .followSslRedirects(false)
                .retryOnConnectionFailure(false)
                .connectTimeout(15, TimeUnit.SECONDS)
                // The server waits up to 60 seconds for the provider.
                .readTimeout(70, TimeUnit.SECONDS)
                .writeTimeout(30, TimeUnit.SECONDS)
                // Long enough for the requests of one pass. An older connection may be closed on the
                // server's side, and without retries that would fail the next list request.
                .connectionPool(ConnectionPool(MAX_UPSTREAM_REQUESTS, 5, TimeUnit.SECONDS))
                .build()
        }
    }
}

/**
 * The [HttpClient] a provider gets for one synced credential: every request goes through
 * [CliProxyClient.call] and is sent once, whatever `retries` says.
 *
 * The parameters for token requests have no effect, because no token endpoint is on the allowlist.
 */
internal class CliProxyHttp(
    private val client: CliProxyClient,
    private val authIndex: String,
    private val provider: ProviderId,
) : HttpClient(noDirectTraffic) {

    override suspend fun request(
        url: String,
        method: String,
        headers: Map<String, String>,
        body: RequestBody?,
        retries: Int,
        badRequestMeansExpired: Boolean,
        oneTimeGrant: Boolean,
        devicePoll: Boolean,
    ): HttpResponse {
        val sent = headers.filterKeys {
            !it.equals("Authorization", ignoreCase = true) && !it.equals("Host", ignoreCase = true)
        } + ("Authorization" to CliProxyAllowlist.AUTHORIZATION)
        val reply =
            client.call(authIndex, provider, method, url, sent, body?.let { Buffer().also(it::writeTo).readUtf8() })

        val delivered = reply.delivered
        if (delivered == null) {
            if (reply.outcome.stopsPass) throw CliProxyStoppedException(reply.outcome)
            throw ProviderException.CliProxyFailed(checkNotNull(reply.outcome.message).sentence)
        }
        if (delivered.status !in 200..299) {
            throw statusFailure(delivered.status, delivered.retryAfter, delivered.date)
        }
        return HttpResponse(delivered.status, delivered.body)
    }

    private companion object {
        /** What [HttpClient] itself would send, such as a download, must not go around the server. */
        val noDirectTraffic: OkHttpClient by lazy {
            OkHttpClient.Builder().addInterceptor { throw IOException("No direct request for a synced account") }.build()
        }
    }
}

/** What an identity request returned; null is unknown. [plan] is already a label. */
internal data class CliProxyIdentityReading(
    val email: String?,
    val stableId: String?,
    val workspace: String?,
    val plan: String?,
) {
    override fun toString(): String =
        "CliProxyIdentityReading(stableId=${stableId != null}, workspace=${workspace != null}, email=${email != null})"
}

/**
 * Reads one synced credential through the server, with the provider clients direct accounts use.
 *
 * Both reads throw [ProviderException] for what concerns this account only, and
 * [CliProxyHaltException] when nothing more may be asked.
 */
internal class CliProxyReader(
    client: CliProxyClient,
    authIndex: String,
    private val provider: ProviderId,
    nowMs: () -> Long = System::currentTimeMillis,
) {
    private val http = CliProxyHttp(client, authIndex, provider)

    private val usage: UsageProvider = when (provider) {
        ProviderId.CLAUDE -> ClaudeProvider(http, nowMs)
        ProviderId.CODEX -> CodexProvider(http, nowMs)
        ProviderId.XAI -> XaiProvider(http, nowMs)
        ProviderId.ANTIGRAVITY -> AntigravityProvider(http, nowMs)
        else -> throw IllegalArgumentException("${provider.id} is not synced from CLIProxyAPI")
    }

    /** [account] gives the attributes a provider sends along, such as the project. */
    suspend fun fetchUsage(account: ProviderAccount): UsageResult =
        usage.fetchUsage(account, placeholderCredentials)

    /**
     * Not `fetchProfile`: that reads an ID token, falls back to the address as the id, and asks
     * Antigravity for a project, which is not allowed here. [workspace] is the Codex workspace the
     * list gave, if any.
     */
    suspend fun fetchIdentity(workspace: String? = null): CliProxyIdentityReading = when (provider) {
        ProviderId.CLAUDE -> {
            val profile = read(
                ProviderEndpoints.Claude.PROFILE_URL,
                "anthropic-beta" to ProviderEndpoints.Claude.BETA_HEADER,
                "Content-Type" to "application/json",
            )
            val account = JsonSupport.obj(profile, "account")
            CliProxyIdentityReading(
                email = JsonSupport.string(account, "email"),
                stableId = JsonSupport.string(account, "uuid"),
                workspace = JsonSupport.string(JsonSupport.obj(profile, "organization"), "uuid"),
                plan = ClaudeUsageParser.parsePlan(profile),
            )
        }
        ProviderId.CODEX -> {
            val payload = read(
                ProviderEndpoints.Codex.USAGE_URL,
                "Content-Type" to "application/json",
                "User-Agent" to ProviderEndpoints.Codex.USER_AGENT,
                *listOfNotNull(workspace?.let { ProviderEndpoints.Codex.HEADER_ACCOUNT_ID to it }).toTypedArray(),
            )
            CliProxyIdentityReading(
                email = JsonSupport.string(payload, "email"),
                stableId = null,
                workspace = JsonSupport.string(payload, "account_id"),
                plan = null,
            )
        }
        ProviderId.ANTIGRAVITY -> {
            val payload = read(ProviderEndpoints.Antigravity.USERINFO_ENDPOINT)
            CliProxyIdentityReading(
                email = JsonSupport.string(payload, "email"),
                stableId = JsonSupport.string(payload, "id"),
                workspace = null,
                plan = null,
            )
        }
        else -> CliProxyIdentityReading(
            email = null,
            stableId = JsonSupport.string(read(ProviderEndpoints.Xai.ME_URL), "user_id"),
            workspace = null,
            plan = null,
        )
    }

    private suspend fun read(url: String, vararg headers: Pair<String, String>): JsonObject =
        JsonSupport.parseObject(http.request(url, headers = mapOf("Accept" to "application/json", *headers)).body)

    private companion object {
        val placeholderCredentials = OAuthCredentials(
            accessToken = CliProxyAllowlist.TOKEN_PLACEHOLDER,
            refreshToken = null,
            idToken = null,
            expiresAt = null,
        )
    }
}
