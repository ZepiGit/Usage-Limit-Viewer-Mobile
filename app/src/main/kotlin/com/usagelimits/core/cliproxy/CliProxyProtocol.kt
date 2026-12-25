package com.usagelimits.core.cliproxy

import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.compareUnicodeScalars
import com.usagelimits.core.network.ProviderEndpoints
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** The English sentences that are stored or shown; the UI translates them when it shows them. */
internal enum class CliProxyMessage(val sentence: String) {
    KEY_REJECTED("CLIProxyAPI rejected the management key. Check it in Settings."),
    BANNED("CLIProxyAPI has blocked this device's address for a while after failed sign-ins."),
    REMOTE_DISABLED("Remote management is not available in CLIProxyAPI. Check that it is turned on and has a key."),
    BLOCKED("Access to the CLIProxyAPI server was blocked."),
    NOT_FOUND("No CLIProxyAPI management API was found at this address."),
    REDIRECTED("The CLIProxyAPI address redirects elsewhere. Enter the final address in Settings."),
    SERVER_ERROR("The CLIProxyAPI server reported an error."),
    UNREACHABLE("The CLIProxyAPI server could not be reached."),
    INVALID_RESPONSE("The CLIProxyAPI server sent an unexpected answer."),
    CREDENTIAL_UNAVAILABLE("CLIProxyAPI could not use its sign-in for this account."),
    RELAY_FAILED("CLIProxyAPI could not reach the provider."),
    PROVIDER_REFUSED("The provider refused CLIProxyAPI's sign-in for this account."),
    SIGN_IN_REQUIRED("Sign in to this account again in CLIProxyAPI."),
    INCOMPLETE("Part of the CLIProxyAPI account list could not be read, so no accounts were hidden."),
}

/** Not a [CliProxyMessage], because nothing was sent and it is never stored; the UI translates it too. */
internal const val CLIPROXY_KEY_UNREADABLE = "The stored key could not be read. Enter it again."

/** How a request to the server ended. [stopsPass] marks what is about the server, not one account. */
internal enum class CliProxyOutcome(val message: CliProxyMessage?, val stopsPass: Boolean) {
    /** List only. */
    COMPLETE(null, false),

    /** List only: the readable entries count, but nothing may be hidden. */
    INCOMPLETE(CliProxyMessage.INCOMPLETE, false),

    /** Call only: the provider answered, with whatever status. */
    DELIVERED(null, false),
    CREDENTIAL_UNAVAILABLE(CliProxyMessage.CREDENTIAL_UNAVAILABLE, false),
    RELAY_FAILED(CliProxyMessage.RELAY_FAILED, false),
    INVALID_RESPONSE(CliProxyMessage.INVALID_RESPONSE, false),
    KEY_REJECTED(CliProxyMessage.KEY_REJECTED, true),
    BANNED(CliProxyMessage.BANNED, true),
    REMOTE_DISABLED(CliProxyMessage.REMOTE_DISABLED, true),
    BLOCKED(CliProxyMessage.BLOCKED, true),
    NOT_FOUND(CliProxyMessage.NOT_FOUND, true),
    REDIRECTED(CliProxyMessage.REDIRECTED, true),
    SERVER_ERROR(CliProxyMessage.SERVER_ERROR, true),
    UNREACHABLE(CliProxyMessage.UNREACHABLE, true),
}

/** One credential file of the server. Formatting shows no text the server sent. */
internal sealed interface CliProxyListEntry {
    val id: String
    val enabled: Boolean

    data class Supported(
        override val id: String,
        /** Null only for a disabled entry, which is never asked for anything. */
        val authIndex: String?,
        val provider: ProviderId,
        val email: String?,
        val workspace: String?,
        val project: String?,
        /** The raw value; the provider's plan formatter makes the label. */
        val plan: String?,
        override val enabled: Boolean,
        val needsSignIn: Boolean,
    ) : CliProxyListEntry {
        override fun toString(): String =
            "Supported(provider=${provider.id}, enabled=$enabled, needsSignIn=$needsSignIn)"
    }

    data class Unsupported(
        override val id: String,
        val type: String,
        override val enabled: Boolean,
    ) : CliProxyListEntry {
        override fun toString(): String = "Unsupported(enabled=$enabled)"
    }
}

/** [entries] is null unless [outcome] is COMPLETE or INCOMPLETE. */
internal data class CliProxyList(val outcome: CliProxyOutcome, val entries: List<CliProxyListEntry>?)

/** The provider's own answer. [retryAfter] and [date] are the raw header values. */
internal data class CliProxyDelivered(val status: Int, val retryAfter: String?, val date: String?, val body: String) {
    override fun toString(): String = "CliProxyDelivered(status=$status)"
}

/** [delivered] is set exactly when [outcome] is DELIVERED. */
internal data class CliProxyReply(val outcome: CliProxyOutcome, val delivered: CliProxyDelivered?)

internal enum class CliProxyConnection { RECONNECT_REQUIRED, UNCHANGED, AS_DIRECT }

/** What a synced account stores. A null [message] with [stored] set means: as for a direct account. */
internal data class CliProxyReading(
    val send: Boolean,
    val message: CliProxyMessage?,
    val connection: CliProxyConnection,
    val stored: Boolean,
)

internal enum class CliProxyTrigger { AUTOMATIC, MANUAL, TEST }

/** How answers are read and when nothing may be sent: `shared/test-vectors/cliproxy-responses.json`. */
internal object CliProxyProtocol {

    private const val BAN_MINUTES = 30L
    private val NUMBER = Regex("-?(0|[1-9][0-9]*)(\\.[0-9]+)?([eE][+-]?[0-9]+)?")

    private val supported =
        listOf(ProviderId.CLAUDE, ProviderId.CODEX, ProviderId.XAI, ProviderId.ANTIGRAVITY).associateBy { it.id }

    /** Reads the answer to `GET /credentials`. A null [status] is a transport failure. */
    fun readList(status: Int?, body: String): CliProxyList {
        if (status != 200) return CliProxyList(statusOutcome(status, body), null)
        val root = jsonObject(body)
        val files = root?.get("files") as? JsonArray ?: return CliProxyList(CliProxyOutcome.INVALID_RESPONSE, null)

        val seen = HashSet<String>()
        val entries = files.mapNotNull { readEntry(it, seen) }
        val complete = entries.size == files.size &&
            (root["has_more"]?.let { boolean(it) == false } ?: true) &&
            (root["total"]?.let { total -> number(total)?.let { it <= files.size } ?: false } ?: true)
        return CliProxyList(if (complete) CliProxyOutcome.COMPLETE else CliProxyOutcome.INCOMPLETE, entries)
    }

    /** Null when the entry is unreadable. Its id still counts as [seen]. */
    private fun readEntry(element: JsonElement, seen: MutableSet<String>): CliProxyListEntry? {
        val entry = element as? JsonObject ?: return null
        val id = text(entry, "id") ?: text(entry, "name") ?: return null
        if (!seen.add(id)) return null
        val type = (text(entry, "type") ?: text(entry, "provider"))?.lowercase() ?: return null
        val disabled = boolean(entry["disabled"]) ?: return null
        val enabled = !disabled && !text(entry, "status").equals("disabled", ignoreCase = true)

        if (text(entry, "account_type").equals("api_key", ignoreCase = true)) {
            return CliProxyListEntry.Unsupported(id, "$type (API key)", enabled)
        }
        val provider = supported[type] ?: return CliProxyListEntry.Unsupported(id, type, enabled)
        val authIndex = text(entry, "auth_index")
        if (enabled && authIndex == null) return null

        val claims = (entry["id_token"] as? JsonObject)?.takeIf { provider == ProviderId.CODEX }
        return CliProxyListEntry.Supported(
            id = id,
            authIndex = authIndex,
            provider = provider,
            email = text(entry, "email"),
            workspace = claims?.let { text(it, "chatgpt_account_id") },
            project = if (provider == ProviderId.ANTIGRAVITY) text(entry, "project_id") else null,
            plan = when (provider) {
                ProviderId.CODEX -> claims?.let { text(it, "plan_type") }
                ProviderId.CLAUDE -> text(entry, "rate_limit_tier") ?: text(entry, "organization_type")
                else -> null
            },
            enabled = enabled,
            needsSignIn = boolean(entry["requires_sign_in"]) == true,
        )
    }

    /** Reads the answer to `POST /requests/api-call`. A null [status] is a transport failure. */
    fun readCall(status: Int?, body: String): CliProxyReply = when (status) {
        200 -> readDelivered(body)?.let { CliProxyReply(CliProxyOutcome.DELIVERED, it) }
            ?: CliProxyReply(CliProxyOutcome.INVALID_RESPONSE, null)
        400 -> CliProxyReply(CliProxyOutcome.CREDENTIAL_UNAVAILABLE, null)
        in 500..599 -> CliProxyReply(CliProxyOutcome.RELAY_FAILED, null)
        else -> CliProxyReply(statusOutcome(status, body), null)
    }

    private fun readDelivered(body: String): CliProxyDelivered? {
        val root = jsonObject(body) ?: return null
        val status = (root["status_code"] as? JsonPrimitive)?.takeUnless { it.isString }?.content?.toIntOrNull()
            ?.takeIf { it in 100..599 } ?: return null
        val inner = string(root["body"]) ?: return null
        val header = root["header"] as? JsonObject
        return CliProxyDelivered(status, firstValue(header, "Retry-After"), firstValue(header, "Date"), inner)
    }

    /** Of several spellings of [name] the first by UTF-8 bytes that has a value counts. */
    private fun firstValue(header: JsonObject?, name: String): String? =
        header?.entries.orEmpty().filter { it.key.equals(name, ignoreCase = true) }
            .sortedWith { a, b -> compareUnicodeScalars(a.key, b.key) }
            .firstNotNullOfOrNull { string((it.value as? JsonArray)?.firstOrNull()) }

    /** The outcomes both routes share, for every status they do not name themselves. */
    private fun statusOutcome(status: Int?, body: String): CliProxyOutcome = when (status) {
        null -> CliProxyOutcome.UNREACHABLE
        401 -> CliProxyOutcome.KEY_REJECTED
        403 -> {
            val error = jsonObject(body)?.let { text(it, "error") }.orEmpty()
            when {
                error.contains("IP banned", ignoreCase = true) -> CliProxyOutcome.BANNED
                error.contains("remote management disabled", ignoreCase = true) ||
                    error.contains("remote management key not set", ignoreCase = true) -> CliProxyOutcome.REMOTE_DISABLED
                else -> CliProxyOutcome.BLOCKED
            }
        }
        404 -> CliProxyOutcome.NOT_FOUND
        in 300..399 -> CliProxyOutcome.REDIRECTED
        else -> CliProxyOutcome.SERVER_ERROR
    }

    /**
     * What an account stores after [outcome], a call outcome. It is null only for an account that
     * [needsSignIn], because nothing is sent for one. [innerStatus] is the delivered status.
     */
    fun reading(needsSignIn: Boolean, outcome: CliProxyOutcome?, innerStatus: Int?): CliProxyReading {
        if (needsSignIn) {
            return CliProxyReading(
                send = false, CliProxyMessage.SIGN_IN_REQUIRED, CliProxyConnection.RECONNECT_REQUIRED, stored = true,
            )
        }
        val result = requireNotNull(outcome) { "a sent request has an outcome" }
        return when {
            result.stopsPass -> CliProxyReading(send = true, null, CliProxyConnection.UNCHANGED, stored = false)
            result == CliProxyOutcome.DELIVERED && innerStatus == 401 ->
                CliProxyReading(send = true, CliProxyMessage.PROVIDER_REFUSED, CliProxyConnection.UNCHANGED, stored = true)
            result == CliProxyOutcome.DELIVERED ->
                CliProxyReading(send = true, null, CliProxyConnection.AS_DIRECT, stored = true)
            else -> CliProxyReading(send = true, result.message, CliProxyConnection.UNCHANGED, stored = true)
        }
    }

    /** Whether a request may leave the device, [minutesSince] the stored [last] outcome. */
    fun maySend(last: CliProxyOutcome?, minutesSince: Long, trigger: CliProxyTrigger): Boolean = when {
        trigger == CliProxyTrigger.TEST -> true
        last == CliProxyOutcome.KEY_REJECTED -> false
        // A negative age means the clock was set back; the ban must not last until it catches up.
        last == CliProxyOutcome.BANNED -> minutesSince !in 0 until BAN_MINUTES
        else -> true
    }

    /**
     * Whether [received] takes the place of the [stored] outcome, with its own time. Several calls
     * are under way at once, so a late answer must not lift what an earlier one holds back.
     */
    fun replacesStored(stored: CliProxyOutcome?, minutesSince: Long, received: CliProxyOutcome): Boolean = when {
        // A list that was read proves that the server accepted the key.
        received == CliProxyOutcome.COMPLETE || received == CliProxyOutcome.INCOMPLETE -> true
        maySend(stored, minutesSince, CliProxyTrigger.AUTOMATIC) -> true
        // A repeated rejection is a new check with a new time.
        else -> received == CliProxyOutcome.KEY_REJECTED ||
            (stored == CliProxyOutcome.BANNED && received == CliProxyOutcome.BANNED)
    }

    /** Whole minutes, rounded down also for a time in the future. */
    fun minutesSince(atMs: Long, nowMs: Long): Long = Math.floorDiv(nowMs - atMs, 60_000L)

    /** [body] as a JSON object, or null. The parser's exception quotes its input, so it ends here. */
    private fun jsonObject(body: String): JsonObject? {
        val root = try {
            Json.parseToJsonElement(body)
        } catch (_: IllegalArgumentException) {
            return null
        } catch (_: StackOverflowError) {
            // The parser recurses into arrays, and the server decides how deep they are nested.
            return null
        }
        return (root as? JsonObject)?.takeIf(::hasOnlyJsonLiterals)
    }

    /**
     * The tree reader takes any unquoted word for a literal, even when it is not lenient. The walk
     * keeps its own stack, because the server decides how deep the tree is.
     */
    private fun hasOnlyJsonLiterals(root: JsonObject): Boolean {
        val pending = ArrayDeque<JsonElement>()
        pending.addLast(root)
        while (pending.isNotEmpty()) {
            when (val element = pending.removeLast()) {
                is JsonObject -> pending.addAll(element.values)
                is JsonArray -> pending.addAll(element)
                is JsonPrimitive -> {
                    val literal = element.isString || element is JsonNull || boolean(element) != null ||
                        NUMBER.matches(element.content)
                    if (!literal) return false
                }
            }
        }
        return true
    }

    /** A JSON string without surrounding blanks; empty or of another type is missing. */
    fun text(source: JsonObject?, name: String): String? = string(source?.get(name))?.trimmed()?.ifEmpty { null }

    private fun string(element: JsonElement?): String? = (element as? JsonPrimitive)?.takeIf { it.isString }?.content

    private fun boolean(element: JsonElement?): Boolean? =
        (element as? JsonPrimitive)?.takeUnless { it.isString }?.content?.toBooleanStrictOrNull()

    private fun number(element: JsonElement): Double? =
        (element as? JsonPrimitive)?.takeUnless { it.isString }?.content?.toDoubleOrNull()
}

/** Everything that may be asked of a server: `shared/test-vectors/cliproxy-requests.json`. */
internal object CliProxyAllowlist {

    data class Route(val method: String, val route: String)

    data class Upstream(val provider: ProviderId, val method: String, val url: String)

    /** The server replaces this with the credential's own token. */
    const val TOKEN_PLACEHOLDER = "\$TOKEN\$"
    const val AUTHORIZATION = "Bearer $TOKEN_PLACEHOLDER"

    val LIST = Route("GET", "/credentials")
    val CALL = Route("POST", "/requests/api-call")

    val upstream: Set<Upstream> = buildSet {
        add(Upstream(ProviderId.CLAUDE, "GET", ProviderEndpoints.Claude.USAGE_URL))
        add(Upstream(ProviderId.CLAUDE, "GET", ProviderEndpoints.Claude.PROFILE_URL))
        add(Upstream(ProviderId.CODEX, "GET", ProviderEndpoints.Codex.USAGE_URL))
        add(Upstream(ProviderId.CODEX, "GET", ProviderEndpoints.Codex.RESET_CREDITS_URL))
        add(Upstream(ProviderId.XAI, "GET", ProviderEndpoints.Xai.BILLING_CREDITS_URL))
        add(Upstream(ProviderId.XAI, "GET", ProviderEndpoints.Xai.BILLING_URL))
        add(Upstream(ProviderId.XAI, "GET", ProviderEndpoints.Xai.ME_URL))
        ProviderEndpoints.Antigravity.QUOTA_URLS.forEach { add(Upstream(ProviderId.ANTIGRAVITY, "POST", it)) }
        add(Upstream(ProviderId.ANTIGRAVITY, "GET", ProviderEndpoints.Antigravity.USERINFO_ENDPOINT))
    }

    private val requiredFields = setOf("auth_index", "method", "url", "header")
    private val fields = requiredFields + "data"

    /** The one check before a send. [body] is the JSON that would be sent, for a credential of [provider]. */
    fun allows(route: Route, provider: ProviderId?, body: JsonObject?): Boolean = when (route) {
        LIST -> body == null
        CALL -> provider != null && body != null && allowsCall(provider, body)
        else -> false
    }

    fun allowsCall(provider: ProviderId, body: JsonObject): Boolean {
        if (!fields.containsAll(body.keys) || !body.keys.containsAll(requiredFields)) return false
        if (string(body["auth_index"])?.trimmed().isNullOrEmpty()) return false
        val method = string(body["method"]) ?: return false
        if ("data" in body) {
            val data = string(body["data"]) ?: return false
            if (method == "GET" || TOKEN_PLACEHOLDER in data) return false
        }
        val url = string(body["url"]) ?: return false
        val header = body["header"] as? JsonObject ?: return false
        val (authorization, others) = header.entries.partition { it.key.equals("Authorization", ignoreCase = true) }
        // The server puts the token wherever the placeholder stands, not only in Authorization.
        val refused = others.any { (name, value) ->
            val text = string(value)
            name.equals("Host", ignoreCase = true) || text == null ||
                TOKEN_PLACEHOLDER in name || TOKEN_PLACEHOLDER in text
        }
        return !refused && string(authorization.singleOrNull()?.value) == AUTHORIZATION &&
            Upstream(provider, method, url) in upstream
    }

    private fun string(element: JsonElement?): String? = (element as? JsonPrimitive)?.takeIf { it.isString }?.content
}
