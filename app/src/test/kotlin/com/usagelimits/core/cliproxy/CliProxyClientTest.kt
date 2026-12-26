package com.usagelimits.core.cliproxy

import com.usagelimits.core.auth.OAuthCredentials
import com.usagelimits.core.cliproxy.CliProxyRefusedException.Reason
import com.usagelimits.core.model.ConnectionStatus
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.network.HttpClient
import com.usagelimits.core.network.ProviderEndpoints
import com.usagelimits.core.network.ProviderException
import com.usagelimits.core.sync.userMessage
import com.usagelimits.providers.UsageProvider
import com.usagelimits.providers.antigravity.AntigravityProvider
import com.usagelimits.providers.claude.ClaudeProvider
import com.usagelimits.providers.codex.CodexProvider
import com.usagelimits.providers.xai.XaiProvider
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject
import kotlinx.serialization.json.add
import okhttp3.Call
import okhttp3.ConnectionPool
import okhttp3.EventListener
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import okhttp3.mockwebserver.SocketPolicy
import okio.Buffer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.Closeable
import java.net.InetAddress
import java.net.Proxy
import java.util.concurrent.CopyOnWriteArrayList

/**
 * A server behind an https address. The client under test builds its real https request with its
 * real transport settings; only the socket is redirected to the plain local server, because the
 * project has no TLS test certificate library.
 */
internal class CliProxyTestServer : Closeable {
    val server = MockWebServer().apply { start(InetAddress.getByName("127.0.0.1"), 0) }

    /** Every call the client made, sent or not. */
    val calls = CopyOnWriteArrayList<Call>()

    /** Runs on the reading thread once the first part of an answer's body is there. */
    @Volatile
    var onBodyStart: () -> Unit = {}

    private val http = CliProxyClient.transport.newBuilder()
        .proxy(Proxy.NO_PROXY)
        .connectionPool(ConnectionPool())
        .eventListener(object : EventListener() {
            override fun responseBodyStart(call: Call) = onBodyStart()
        })
        .build()

    private val factory = Call.Factory { request ->
        check(request.url.isHttps && request.url.host == "proxy.example.test") { "unexpected address" }
        val local = request.url.newBuilder().scheme("http").host("127.0.0.1").port(server.port).build()
        http.newCall(request.newBuilder().url(local).build()).also { calls += it }
    }

    /** What the client reported, in order. */
    val reported = CopyOnWriteArrayList<CliProxyOutcome>()

    /** The outcome the app would have stored at once. The default gate looks at it. */
    private var stored: CliProxyOutcome? = null

    @Synchronized
    private fun record(outcome: CliProxyOutcome) {
        reported += outcome
        if (CliProxyProtocol.replacesStored(stored, minutesSince = 0, outcome)) stored = outcome
    }

    @Synchronized
    private fun mayAskAgain() = CliProxyProtocol.maySend(stored, minutesSince = 0, CliProxyTrigger.AUTOMATIC)

    fun client(
        key: suspend () -> String? = { KEY },
        maySend: suspend () -> Boolean = { mayAskAgain() },
        report: suspend (CliProxyOutcome) -> Unit = { record(it) },
        address: String = "https://proxy.example.test",
    ): CliProxyClient {
        val parsed = CliProxyAddress.parse(address) as CliProxyAddress.Parsed.Valid
        return CliProxyClient(parsed.address, key, maySend, report, factory)
    }

    override fun close() {
        server.shutdown()
        http.connectionPool.evictAll()
    }

    companion object {
        const val KEY = "synthetic-management-key"
    }
}

class CliProxyClientTest {

    private val key = CliProxyTestServer.KEY
    private val usageUrl = ProviderEndpoints.Claude.USAGE_URL
    private val authorization = mapOf("Authorization" to "Bearer \$TOKEN\$")

    private fun envelope(status: Int, body: String, retryAfter: String? = null): MockResponse =
        MockResponse().setBody(
            buildJsonObject {
                put("status_code", status)
                putJsonObject("header") { retryAfter?.let { putJsonArray("Retry-After") { add(it) } } }
                put("body", body)
            }.toString(),
        )

    /** The api-call body of a request, left readable for the test. */
    private fun RecordedRequest.payload(): JsonObject =
        Json.parseToJsonElement(body.snapshot().utf8()).jsonObject

    private fun Throwable?.refusal() = (this as? CliProxyRefusedException)?.reason

    private fun JsonObject.textOf(name: String): String = getValue(name).jsonPrimitive.content

    private suspend fun CliProxyClient.readUsage(authIndex: String = "index-one") =
        call(authIndex, ProviderId.CLAUDE, "GET", usageUrl, authorization, null)

    // The client

    @Test(timeout = 30_000)
    fun `a rejected key is sent once and nothing follows it`() = runBlocking<Unit> {
        CliProxyTestServer().use { proxy ->
            repeat(3) { proxy.server.enqueue(MockResponse().setResponseCode(401)) }
            val client = proxy.client()

            assertEquals(CliProxyOutcome.KEY_REJECTED, client.listAccounts().outcome)
            assertEquals(1, proxy.server.requestCount)

            for (next in listOf(
                runCatching { client.readUsage() }.exceptionOrNull(),
                runCatching { client.listAccounts() }.exceptionOrNull(),
            )) {
                assertEquals("held, got $next", Reason.HELD, next.refusal())
            }
            assertEquals(listOf(CliProxyOutcome.KEY_REJECTED), proxy.reported)
            assertEquals(1, proxy.server.requestCount)
        }
    }

    @Test(timeout = 30_000)
    fun `a redirect is not followed`() = runBlocking<Unit> {
        for (status in listOf(302, 307)) {
            CliProxyTestServer().use { proxy ->
                MockWebServer().use { other ->
                    other.start(InetAddress.getByName("127.0.0.1"), 0)
                    other.enqueue(MockResponse().setBody("""{"files":[]}"""))
                    proxy.server.enqueue(
                        MockResponse().setResponseCode(status).setHeader("Location", other.url("/elsewhere")),
                    )
                    assertEquals("$status", CliProxyOutcome.REDIRECTED, proxy.client().listAccounts().outcome)
                    assertEquals("$status: the other host", 0, other.requestCount)
                }
            }
        }
    }

    @Test(timeout = 30_000)
    fun `the key is only in the outer authorization header`() = runBlocking<Unit> {
        CliProxyTestServer().use { proxy ->
            proxy.server.enqueue(MockResponse().setBody("""{"files":[]}"""))
            proxy.server.enqueue(envelope(200, "{}"))
            val client = proxy.client()
            client.listAccounts()
            client.readUsage()

            for (path in listOf("/v8/management/credentials", "/v8/management/requests/api-call")) {
                val sent = proxy.server.takeRequest()
                assertEquals(path, sent.path)
                assertEquals(path, listOf("Bearer $key"), sent.headers.values("Authorization"))
                val others = sent.headers.newBuilder().removeAll("Authorization").build()
                assertFalse("$path: other headers", others.any { (_, value) -> key in value })
                assertFalse("$path: body", key in sent.body.readUtf8())
            }
        }
    }

    @Test(timeout = 30_000)
    fun `a request outside the allowlist opens no connection`() = runBlocking<Unit> {
        CliProxyTestServer().use { proxy ->
            val failure = runCatching {
                proxy.client().call(
                    "index-one", ProviderId.CLAUDE, "POST", ProviderEndpoints.Claude.TOKEN_URL, authorization, "{}",
                )
            }.exceptionOrNull()
            assertEquals("refused, got $failure", Reason.NOT_ALLOWED, failure.refusal())
            assertEquals(0, proxy.calls.size)
            assertEquals(0, proxy.server.requestCount)
        }
    }

    @Test(timeout = 30_000)
    fun `a closed gate or an unusable key sends nothing and is not an outcome`() = runBlocking<Unit> {
        CliProxyTestServer().use { proxy ->
            val clients = listOf(
                Reason.HELD to proxy.client(maySend = { false }),
                Reason.KEY_UNAVAILABLE to proxy.client(key = { null }),
                Reason.KEY_UNAVAILABLE to proxy.client(key = { " " }),
                // No header can carry these two.
                Reason.KEY_UNAVAILABLE to proxy.client(key = { "$key\nX-Other: 1" }),
                Reason.KEY_UNAVAILABLE to proxy.client(key = { "$key-ä" }),
                Reason.KEY_UNAVAILABLE to proxy.client(key = { error("unreadable $key") }),
            )
            for ((reason, client) in clients) {
                for (failure in listOf(
                    runCatching { client.listAccounts() }.exceptionOrNull(),
                    runCatching { client.readUsage() }.exceptionOrNull(),
                )) {
                    assertEquals("got $failure", reason, failure.refusal())
                    assertNull("the cause could show the key", failure?.cause)
                    assertFalse("shows the key", key in failure.toString())
                }
            }
            assertEquals(0, proxy.calls.size)
            assertEquals(emptyList<CliProxyOutcome>(), proxy.reported)
        }
    }

    @Test(timeout = 30_000)
    fun `the key is read before the gate is asked and an outcome is reported before it returns`() = runBlocking<Unit> {
        CliProxyTestServer().use { proxy ->
            val steps = CopyOnWriteArrayList<String>()
            val client = proxy.client(
                key = { CliProxyTestServer.KEY.also { steps += "key" } },
                maySend = { steps += "gate"; true },
                report = { steps += "report $it" },
            )
            proxy.server.enqueue(MockResponse().setBody("""{"files":[]}"""))
            proxy.server.enqueue(envelope(200, "{}"))
            proxy.server.enqueue(MockResponse().setResponseCode(502))
            proxy.server.enqueue(MockResponse().setResponseCode(401))
            client.listAccounts()
            steps += "list returned"
            repeat(3) {
                client.readUsage()
                steps += "call returned"
            }
            assertEquals(
                listOf(
                    "key", "gate", "report COMPLETE", "list returned",
                    // An outcome about one account is not reported.
                    "key", "gate", "call returned",
                    "key", "gate", "call returned",
                    "key", "gate", "report KEY_REJECTED", "call returned",
                ),
                steps,
            )
        }
    }

    /** Holds the answers of three calls while a fourth waits for a free slot. */
    private class HeldAnswers(answers: Map<String, MockResponse>) : Dispatcher() {
        private val answers = answers.mapValues { it.value to CompletableDeferred<Unit>() }
        val arrived = Channel<String>(Channel.UNLIMITED)

        override fun dispatch(request: RecordedRequest): MockResponse {
            val index = Json.parseToJsonElement(request.body.snapshot().utf8())
                .jsonObject.getValue("auth_index").jsonPrimitive.content
            arrived.trySend(index)
            val (answer, released) = answers.getValue(index)
            runBlocking { released.await() }
            return answer
        }

        fun release(index: String) = answers.getValue(index).second.complete(Unit)
        fun releaseAll() = answers.values.forEach { it.second.complete(Unit) }
    }

    @Test(timeout = 30_000)
    fun `a waiting call is not sent after another one was rejected`() = runBlocking<Unit> {
        CliProxyTestServer().use { proxy ->
            val held = HeldAnswers(
                mapOf(
                    "a" to MockResponse().setResponseCode(401), "b" to MockResponse().setResponseCode(404),
                    "c" to envelope(200, "{}"), "d" to envelope(200, "{}"),
                ),
            )
            proxy.server.dispatcher = held
            try {
                held.release("d")
                val client = proxy.client()
                val sent = listOf("a", "b", "c").map { async { client.readUsage(it) } }
                repeat(3) { held.arrived.receive() }
                // Runs up to the wait for a slot before the next line.
                val waiting = async(start = CoroutineStart.UNDISPATCHED) { runCatching { client.readUsage("d") } }

                held.release("a")
                val failure = waiting.await().exceptionOrNull()
                assertEquals("the waiting call is held, got $failure", Reason.HELD, failure.refusal())
                assertEquals("requests", 3, proxy.server.requestCount)

                held.releaseAll()
                assertEquals(
                    "answers already on their way still count",
                    listOf(CliProxyOutcome.KEY_REJECTED, CliProxyOutcome.NOT_FOUND, CliProxyOutcome.DELIVERED),
                    sent.map { it.await().outcome },
                )
                val later = runCatching { client.readUsage("d") }.exceptionOrNull()
                assertEquals("a late failure does not lift the hold, got $later", Reason.HELD, later.refusal())
                assertEquals("requests", 3, proxy.server.requestCount)
            } finally {
                held.releaseAll()
            }
        }
    }

    @Test(timeout = 30_000)
    fun `the gate is asked again for a call that was waiting`() = runBlocking<Unit> {
        CliProxyTestServer().use { proxy ->
            val held = HeldAnswers(listOf("a", "b", "c", "d").associateWith { envelope(200, "{}") })
            proxy.server.dispatcher = held
            try {
                held.release("d")
                val open = java.util.concurrent.atomic.AtomicBoolean(true)
                val client = proxy.client(maySend = { open.get() })
                val sent = listOf("a", "b", "c").map { async { client.readUsage(it) } }
                repeat(3) { held.arrived.receive() }
                val waiting = async(start = CoroutineStart.UNDISPATCHED) { runCatching { client.readUsage("d") } }

                open.set(false)
                held.release("a")
                val failure = waiting.await().exceptionOrNull()
                assertEquals("the waiting call is held, got $failure", Reason.HELD, failure.refusal())
                assertEquals("requests", 3, proxy.server.requestCount)

                held.releaseAll()
                sent.forEach { it.await() }
            } finally {
                held.releaseAll()
            }
        }
    }

    @Test(timeout = 30_000)
    fun `cancelling ends the call and is not an outcome`() = runBlocking<Unit> {
        CliProxyTestServer().use { proxy ->
            val held = HeldAnswers(mapOf("a" to envelope(200, "{}")))
            proxy.server.dispatcher = held
            var ended: Result<CliProxyReply>? = null
            val reading = launch { ended = runCatching { proxy.client().readUsage("a") } }
            try {
                held.arrived.receive()
                reading.cancel()
                assertTrue("the call is cancelled before the server answers", proxy.calls.single().isCanceled())
            } finally {
                held.releaseAll()
                reading.cancelAndJoin()
            }
            val failure = ended?.exceptionOrNull()
            assertTrue("cancellation is rethrown, got $ended", failure is CancellationException)
            assertEquals("no answer had arrived", emptyList<CliProxyOutcome>(), proxy.reported)
        }
    }

    @Test(timeout = 30_000)
    fun `a received rejection is recorded although the caller is cancelled`() = runBlocking<Unit> {
        CliProxyTestServer().use { proxy ->
            repeat(2) { proxy.server.enqueue(MockResponse().setResponseCode(401)) }
            val requests = listOf<suspend (CliProxyClient) -> Any>({ it.listAccounts() }, { it.readUsage() })
            for (request in requests) {
                val reporting = CompletableDeferred<Unit>()
                val released = CompletableDeferred<Unit>()
                val recorded = CopyOnWriteArrayList<CliProxyOutcome>()
                val client = proxy.client(
                    maySend = { true },
                    report = {
                        reporting.complete(Unit)
                        released.await()
                        recorded += it
                    },
                )
                var ended: Result<Any>? = null
                val reading = launch { ended = runCatching { request(client) } }
                reporting.await()
                reading.cancel()
                released.complete(Unit)
                reading.join()

                assertEquals(listOf(CliProxyOutcome.KEY_REJECTED), recorded)
                assertTrue("cancellation is rethrown, got $ended", ended?.exceptionOrNull() is CancellationException)
            }
        }
    }

    @Test(timeout = 30_000)
    fun `a refusal whose text is still arriving is recorded although the caller is cancelled`() = runBlocking<Unit> {
        CliProxyTestServer().use { proxy ->
            // Far more than one read, so that a cancelled call could not finish the text.
            val text = "{" + " ".repeat(1024 * 1024) + "\"error\":\"IP banned\"}"
            proxy.server.enqueue(MockResponse().setResponseCode(403).setBody(text))
            var ended: Result<CliProxyList>? = null
            val reading = launch { ended = runCatching { proxy.client().listAccounts() } }
            proxy.onBodyStart = { reading.cancel() }
            reading.join()

            assertEquals(listOf(CliProxyOutcome.BANNED), proxy.reported)
            assertTrue("cancellation is rethrown, got $ended", ended?.exceptionOrNull() is CancellationException)
        }
    }

    @Test(timeout = 30_000)
    fun `an address OkHttp cannot use is unreachable`() = runBlocking<Unit> {
        CliProxyTestServer().use { proxy ->
            // The address rules accept the name, but it is no valid punycode.
            val client = proxy.client(address = "https://xn--9.example.test")
            assertEquals(CliProxyOutcome.UNREACHABLE, client.listAccounts().outcome)
            assertEquals(CliProxyOutcome.UNREACHABLE, client.readUsage().outcome)
            assertEquals(List(2) { CliProxyOutcome.UNREACHABLE }, proxy.reported)
            assertEquals(0, proxy.calls.size)
        }
    }

    @Test(timeout = 30_000)
    fun `no failure is answered with a second request`() = runBlocking<Unit> {
        val failures = mapOf(
            "502" to MockResponse().setResponseCode(502),
            "408" to MockResponse().setResponseCode(408),
            "503 that asks for an immediate retry" to MockResponse().setResponseCode(503).setHeader("Retry-After", "0"),
            "a dropped connection" to MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST),
        )
        val expected = mapOf(
            "502" to (CliProxyOutcome.SERVER_ERROR to CliProxyOutcome.RELAY_FAILED),
            "408" to (CliProxyOutcome.SERVER_ERROR to CliProxyOutcome.SERVER_ERROR),
            "503 that asks for an immediate retry" to (CliProxyOutcome.SERVER_ERROR to CliProxyOutcome.RELAY_FAILED),
            "a dropped connection" to (CliProxyOutcome.UNREACHABLE to CliProxyOutcome.UNREACHABLE),
        )
        for ((name, failure) in failures) {
            CliProxyTestServer().use { proxy ->
                proxy.server.enqueue(failure)
                proxy.server.enqueue(MockResponse().setBody("""{"files":[]}"""))
                assertEquals("$name: list", expected.getValue(name).first, proxy.client().listAccounts().outcome)
                assertEquals("$name: list requests", 1, proxy.server.requestCount)
            }
            CliProxyTestServer().use { proxy ->
                proxy.server.enqueue(failure)
                proxy.server.enqueue(envelope(200, "{}"))
                assertEquals("$name: call", expected.getValue(name).second, proxy.client().readUsage().outcome)
                assertEquals("$name: call requests", 1, proxy.server.requestCount)
            }
        }
    }

    @Test(timeout = 30_000)
    fun `an oversized answer is not read`() = runBlocking<Unit> {
        CliProxyTestServer().use { proxy ->
            // Valid JSON without the limit: only the padding makes it too large.
            proxy.server.enqueue(MockResponse().setBody("""{"files":[]}""" + " ".repeat(8 * 1024 * 1024)))
            assertEquals(CliProxyOutcome.INVALID_RESPONSE, proxy.client().listAccounts().outcome)
        }
    }

    @Test(timeout = 30_000)
    fun `neither exceptions nor formatted values show the key or an answer`() = runBlocking<Unit> {
        val answer = "synthetic-answer-text"
        CliProxyTestServer().use { proxy ->
            val shown = mutableListOf<Any?>()

            suspend fun failureOf(response: MockResponse, block: suspend (CliProxyClient) -> Unit) {
                val client = proxy.client(maySend = { true })
                proxy.server.enqueue(response)
                val failure = runCatching { block(client) }.exceptionOrNull()
                assertTrue("a failure was expected", failure != null)
                generateSequence(failure) { it.cause }.forEach { shown += it }
                shown += client
            }

            suspend fun read(client: CliProxyClient) {
                CliProxyReader(client, "index-one", ProviderId.CLAUDE).fetchUsage(account(ProviderId.CLAUDE))
            }
            failureOf(MockResponse().setResponseCode(401).setBody(answer)) { read(it) }
            failureOf(MockResponse().setResponseCode(403).setBody("""{"error":"IP banned $answer"}""")) { read(it) }
            failureOf(MockResponse().setResponseCode(400).setBody(answer)) { read(it) }
            failureOf(MockResponse().setBody(answer)) { read(it) }
            failureOf(envelope(500, answer)) { read(it) }
            failureOf(envelope(429, answer, retryAfter = "1")) { read(it) }

            val client = proxy.client(maySend = { true })
            proxy.server.enqueue(envelope(200, answer))
            shown += client.readUsage()
            proxy.server.enqueue(
                MockResponse().setBody(
                    """{"files":[{"id":"$answer","auth_index":"$answer","type":"claude","email":"$answer","disabled":false},
                        {"id":"b","type":"$answer","disabled":false}]}""",
                ),
            )
            shown += client.listAccounts()

            for (value in shown) {
                assertFalse("shows the key", key in value.toString())
                assertFalse("shows an answer: ${value?.javaClass?.simpleName}", answer in value.toString())
            }
        }
    }

    // The bridge

    private fun account(provider: ProviderId) = ProviderAccount(
        "local", provider, "cliproxy:uuid-one", null, null, null, "cliproxy:none", 0L, null,
        attributes = mapOf(
            AntigravityProvider.ATTR_PROJECT_ID to "project-one",
            CodexProvider.ATTR_ACCOUNT_ID to "workspace-one",
        ),
    )

    private fun provider(id: ProviderId, http: HttpClient): UsageProvider = when (id) {
        ProviderId.CLAUDE -> ClaudeProvider(http, nowMs = { 1L })
        ProviderId.CODEX -> CodexProvider(http, nowMs = { 1L })
        ProviderId.XAI -> XaiProvider(http, nowMs = { 1L })
        ProviderId.ANTIGRAVITY -> AntigravityProvider(http, nowMs = { 1L })
        else -> error("not synced: $id")
    }

    private val synced = listOf(ProviderId.CLAUDE, ProviderId.CODEX, ProviderId.XAI, ProviderId.ANTIGRAVITY)

    /** What each provider endpoint answers, with the sandbox host refusing as it does for real. */
    private fun providerAnswer(url: String): Pair<Int, String> = when (url) {
        ProviderEndpoints.Claude.USAGE_URL ->
            200 to """{"five_hour":{"utilization":21.0,"resets_at":"2026-01-01T00:00:00Z"},"seven_day":{"utilization":40}}"""
        ProviderEndpoints.Codex.USAGE_URL ->
            200 to """{"rate_limit":{"primary_window":{"limit_window_seconds":18000,"used_percent":40}}}"""
        ProviderEndpoints.Codex.RESET_CREDITS_URL -> 200 to """{"credits":[],"available_count":2}"""
        ProviderEndpoints.Xai.BILLING_CREDITS_URL -> 200 to """{"creditUsagePercent":20,"usagePeriodType":"weekly"}"""
        ProviderEndpoints.Xai.BILLING_URL -> 200 to "{}"
        ProviderEndpoints.Antigravity.QUOTA_URLS[1] -> 403 to "{}"
        in ProviderEndpoints.Antigravity.QUOTA_URLS ->
            200 to """{"groups":[{"displayName":"Gemini Models","buckets":[
                {"bucketId":"gemini-5h","window":"5h","remainingFraction":0.5}]}]}"""
        else -> error("unexpected request $url")
    }

    private data class Upstream(val method: String, val url: String, val headers: Map<String, String>, val body: String?)

    @Test(timeout = 30_000)
    fun `every provider reads the same usage through the server as directly`() = runBlocking<Unit> {
        for (id in synced) {
            val direct = mutableListOf<Upstream>()
            val directHttp = HttpClient(
                OkHttpClient.Builder().addInterceptor { chain ->
                    val request = chain.request()
                    val body = request.body?.let { Buffer().also(it::writeTo).readUtf8() }
                    direct += Upstream(request.method, request.url.toString(), request.headers.toMap() - "Authorization", body)
                    val (status, answer) = providerAnswer(request.url.toString())
                    Response.Builder().request(request).protocol(Protocol.HTTP_1_1).code(status).message("synthetic")
                        .body(answer.toResponseBody(HttpClient.JSON_MEDIA_TYPE)).build()
                }.build(),
            )
            val expected = provider(id, directHttp)
                .fetchUsage(account(id), OAuthCredentials("synthetic-token", null, null, null))

            CliProxyTestServer().use { proxy ->
                val relayed = CopyOnWriteArrayList<JsonObject>()
                proxy.server.dispatcher = object : Dispatcher() {
                    override fun dispatch(request: RecordedRequest): MockResponse {
                        val payload = request.payload().also { relayed += it }
                        val (status, answer) = providerAnswer(payload.textOf("url"))
                        return envelope(status, answer)
                    }
                }
                val result = CliProxyReader(proxy.client(), "index-one", id, nowMs = { 1L }).fetchUsage(account(id))

                assertTrue("$id: windows", result.windows.isNotEmpty())
                assertEquals("$id: windows", expected.windows, result.windows)
                assertEquals("$id: result", expected, result)
                assertEquals(
                    "$id: requests",
                    direct,
                    relayed.map { sent ->
                        val headers = sent.getValue("header").jsonObject.mapValues { it.value.jsonPrimitive.content }
                        assertEquals("$id: authorization", "Bearer \$TOKEN\$", headers["Authorization"])
                        assertEquals("$id: credential", "index-one", sent.textOf("auth_index"))
                        Upstream(
                            sent.textOf("method"), sent.textOf("url"), headers - "Authorization",
                            sent["data"]?.jsonPrimitive?.content,
                        )
                    },
                )
            }
        }
    }

    @Test(timeout = 30_000)
    fun `whatever a provider passes, the placeholder is sent and Host is not`() = runBlocking<Unit> {
        CliProxyTestServer().use { proxy ->
            proxy.server.enqueue(envelope(200, "{}"))
            CliProxyHttp(proxy.client(), "index-one", ProviderId.CLAUDE).request(
                usageUrl,
                headers = mapOf("authorization" to "Bearer synthetic-token", "hOsT" to "api.anthropic.com", "Accept" to "x"),
            )
            assertEquals(
                buildJsonObject {
                    put("Authorization", "Bearer \$TOKEN\$")
                    put("Accept", "x")
                },
                proxy.server.takeRequest().payload().getValue("header"),
            )
        }
    }

    @Test(timeout = 30_000)
    fun `a provider failure other than a refused sign-in is the same as for a direct account, after one request`() = runBlocking<Unit> {
        suspend fun failure(answer: MockResponse): Throwable? = CliProxyTestServer().use { proxy ->
            repeat(3) { proxy.server.enqueue(answer) }
            val http = CliProxyHttp(proxy.client(), "index-one", ProviderId.CLAUDE)
            runCatching { http.request(usageUrl, retries = 2) }.exceptionOrNull()
                .also { assertEquals("requests", 1, proxy.server.requestCount) }
        }
        assertTrue(failure(envelope(403, "{}")) is ProviderException.Forbidden)
        assertEquals(120_000L, (failure(envelope(429, "", "120")) as ProviderException.RateLimited).retryAfterMs)
        assertNull((failure(envelope(429, "")) as ProviderException.RateLimited).retryAfterMs)
        assertEquals(503, (failure(envelope(503, "")) as ProviderException.ServerError).statusCode)
        assertEquals(404, (failure(envelope(404, "")) as ProviderException.Unexpected).statusCode)

        val own = mapOf(
            CliProxyMessage.CREDENTIAL_UNAVAILABLE to MockResponse().setResponseCode(400),
            CliProxyMessage.RELAY_FAILED to MockResponse().setResponseCode(502),
            CliProxyMessage.INVALID_RESPONSE to MockResponse().setBody("<html></html>"),
            CliProxyMessage.PROVIDER_REFUSED to envelope(401, "{}"),
        )
        for ((message, answer) in own) {
            val raised = failure(answer)
            assertTrue("$message, got $raised", raised is ProviderException.CliProxyFailed)
            assertEquals(message.sentence, (raised as ProviderException).userMessage())
        }
    }

    @Test(timeout = 30_000)
    fun `an outcome about the server ends the read of every provider at once`() = runBlocking<Unit> {
        for (id in synced) {
            CliProxyTestServer().use { proxy ->
                repeat(3) { proxy.server.enqueue(MockResponse().setResponseCode(403).setBody("""{"error":"IP banned"}""")) }
                val failure = runCatching {
                    // An open gate, so that only the exception can stop the other requests.
                    CliProxyReader(proxy.client(maySend = { true }), "index-one", id).fetchUsage(account(id))
                }.exceptionOrNull()
                assertEquals("$id, got $failure", CliProxyOutcome.BANNED, (failure as? CliProxyStoppedException)?.outcome)
                assertEquals("$id: requests", 1, proxy.server.requestCount)
            }
        }
    }

    /** Reads usage while the server answers the i-th request with the i-th answer. */
    private suspend fun usageWith(id: ProviderId, vararg answers: MockResponse) = CliProxyTestServer().use { proxy ->
        answers.forEach { proxy.server.enqueue(it) }
        runCatching { CliProxyReader(proxy.client(), "index-one", id, nowMs = { 1L }).fetchUsage(account(id)) }
            .also { assertEquals("$id: requests", answers.size, proxy.server.requestCount) }
    }

    private val relayFailed get() = MockResponse().setResponseCode(502)

    @Test(timeout = 30_000)
    fun `a failed relay beside a delivered reading keeps the windows and says so`() = runBlocking<Unit> {
        val quota = providerAnswer(ProviderEndpoints.Antigravity.QUOTA_URLS[0]).second
        val credits = providerAnswer(ProviderEndpoints.Xai.BILLING_CREDITS_URL).second
        val readings = listOf(
            usageWith(ProviderId.ANTIGRAVITY, relayFailed, envelope(403, "{}"), envelope(200, quota)),
            usageWith(ProviderId.XAI, envelope(200, credits), relayFailed),
        ).map { it.getOrThrow() }
        for (reading in readings) {
            assertTrue("windows", reading.windows.isNotEmpty())
            assertEquals(SnapshotStatus.PARTIAL, reading.status)
            assertEquals(CliProxyMessage.RELAY_FAILED.sentence, reading.errorMessage)
        }
    }

    @Test(timeout = 30_000)
    fun `without any reading a failed relay outranks a refusal`() = runBlocking<Unit> {
        val failures = listOf(
            usageWith(ProviderId.ANTIGRAVITY, envelope(403, "{}"), envelope(403, "{}"), relayFailed),
            usageWith(ProviderId.XAI, envelope(403, "{}"), relayFailed),
        ).map { it.exceptionOrNull() }
        for (failure in failures) {
            assertEquals(
                "got $failure",
                CliProxyMessage.RELAY_FAILED.sentence, (failure as? ProviderException.CliProxyFailed)?.sentence,
            )
        }
    }

    @Test(timeout = 30_000)
    fun `a sign-in the provider refuses everywhere is not a lost sign-in of the app`() = runBlocking<Unit> {
        val refused = envelope(401, "{}")
        val failures = listOf(
            usageWith(ProviderId.CLAUDE, refused),
            usageWith(ProviderId.CODEX, refused),
            usageWith(ProviderId.XAI, refused, refused),
            usageWith(ProviderId.ANTIGRAVITY, refused, refused, refused),
        ).map { it.exceptionOrNull() }
        for (failure in failures) {
            assertEquals(
                "got $failure",
                CliProxyMessage.PROVIDER_REFUSED.sentence, (failure as? ProviderException.CliProxyFailed)?.sentence,
            )
        }
    }

    @Test(timeout = 30_000)
    fun `one refused xAI view keeps the other and says so`() = runBlocking<Unit> {
        val credits = providerAnswer(ProviderEndpoints.Xai.BILLING_CREDITS_URL).second
        val reading = usageWith(ProviderId.XAI, envelope(200, credits), envelope(401, "{}")).getOrThrow()
        assertTrue("windows", reading.windows.isNotEmpty())
        assertEquals(SnapshotStatus.PARTIAL, reading.status)
        assertEquals(CliProxyMessage.PROVIDER_REFUSED.sentence, reading.errorMessage)
        assertEquals(ConnectionStatus.CONNECTED, reading.connectionStatus)
    }

    @Test(timeout = 30_000)
    fun `a failed optional Codex request keeps the windows and says why`() = runBlocking<Unit> {
        val limits = "\"rate_limit\":{\"primary_window\":{\"limit_window_seconds\":18000,\"used_percent\":40}}"
        // With and without a copy of the credits in the usage answer.
        val usages = mapOf(null to "{$limits}", 2 to "{$limits,\"rate_limit_reset_credits\":{\"available_count\":2}}")
        for ((credits, usage) in usages) {
            for ((message, answer) in mapOf(
                CliProxyMessage.RELAY_FAILED to relayFailed,
                CliProxyMessage.PROVIDER_REFUSED to envelope(401, "{}"),
            )) {
                val reading = usageWith(ProviderId.CODEX, envelope(200, usage), answer).getOrThrow()
                assertTrue("windows", reading.windows.isNotEmpty())
                assertEquals(SnapshotStatus.PARTIAL, reading.status)
                assertEquals(message.sentence, reading.errorMessage)
                assertEquals(credits, reading.resetCreditCount)
            }
        }
    }

    @Test(timeout = 30_000)
    fun `a key rejected on the optional Codex request is not a partial reading`() = runBlocking<Unit> {
        CliProxyTestServer().use { proxy ->
            proxy.server.enqueue(envelope(200, providerAnswer(ProviderEndpoints.Codex.USAGE_URL).second))
            proxy.server.enqueue(MockResponse().setResponseCode(401))
            val failure = runCatching {
                CliProxyReader(proxy.client(), "index-one", ProviderId.CODEX).fetchUsage(account(ProviderId.CODEX))
            }.exceptionOrNull()
            assertEquals(CliProxyOutcome.KEY_REJECTED, (failure as? CliProxyStoppedException)?.outcome)
            assertEquals(2, proxy.server.requestCount)
        }
    }

    @Test(timeout = 30_000)
    fun `a proxied provider can neither renew a token nor spend a reset credit`() = runBlocking<Unit> {
        CliProxyTestServer().use { proxy ->
            val client = proxy.client()
            val credentials = OAuthCredentials("\$TOKEN\$", "synthetic-refresh", null, null)
            for (id in synced) {
                val failure = runCatching {
                    provider(id, CliProxyHttp(client, "index-one", id)).refresh(credentials)
                }.exceptionOrNull()
                assertEquals("$id: refused, got $failure", Reason.NOT_ALLOWED, failure.refusal())
            }
            val spend = runCatching {
                provider(ProviderId.CODEX, CliProxyHttp(client, "index-one", ProviderId.CODEX))
                    .consumeResetCredit(account(ProviderId.CODEX), credentials)
            }.exceptionOrNull()
            assertEquals("spending is refused, got $spend", Reason.NOT_ALLOWED, spend.refusal())
            assertEquals(0, proxy.calls.size)
        }
    }

    @Test(timeout = 30_000)
    fun `each identity request gives the id a direct sign-in stores`() = runBlocking<Unit> {
        data class Case(val provider: ProviderId, val url: String, val answer: String, val expected: CliProxyIdentityReading)

        val cases = listOf(
            Case(
                ProviderId.CLAUDE, ProviderEndpoints.Claude.PROFILE_URL,
                """{"account":{"uuid":"uuid-one","email":"ada@example.test"},
                    "organization":{"uuid":"org-one","rate_limit_tier":"default_claude_max_5x"}}""",
                CliProxyIdentityReading("ada@example.test", "uuid-one", "org-one", "Max 5×"),
            ),
            Case(
                ProviderId.CODEX, ProviderEndpoints.Codex.USAGE_URL,
                """{"user_id":"user-one","account_id":"workspace-one","email":"ada@example.test"}""",
                CliProxyIdentityReading("ada@example.test", null, "workspace-one", null),
            ),
            Case(
                ProviderId.ANTIGRAVITY, ProviderEndpoints.Antigravity.USERINFO_ENDPOINT,
                """{"id":"id-one","email":"ada@example.test"}""",
                CliProxyIdentityReading("ada@example.test", "id-one", null, null),
            ),
            Case(
                ProviderId.XAI, ProviderEndpoints.Xai.ME_URL,
                """{"user_id":"sub-one","id":"another-id"}""",
                CliProxyIdentityReading(null, "sub-one", null, null),
            ),
        )
        for (case in cases) {
            CliProxyTestServer().use { proxy ->
                proxy.server.enqueue(envelope(200, case.answer))
                val identity = CliProxyReader(proxy.client(), "index-one", case.provider).fetchIdentity()
                assertTrue("${case.provider}: identity", case.expected == identity)
                assertEquals("${case.provider}: requests", 1, proxy.server.requestCount)
                assertEquals("${case.provider}: url", case.url, proxy.server.takeRequest().payload().textOf("url"))
            }
        }
    }

    @Test(timeout = 30_000)
    fun `an identity value that is not text is missing`() = runBlocking<Unit> {
        val answers = mapOf(
            ProviderId.CLAUDE to """{"account":{"uuid":1,"email":true},"organization":{"uuid":2}}""",
            ProviderId.CODEX to """{"account_id":1,"email":2}""",
            ProviderId.ANTIGRAVITY to """{"id":1,"email":false}""",
            ProviderId.XAI to """{"user_id":1}""",
        )
        for ((id, answer) in answers) {
            CliProxyTestServer().use { proxy ->
                proxy.server.enqueue(envelope(200, answer))
                val identity = CliProxyReader(proxy.client(), "index-one", id).fetchIdentity()
                assertTrue("$id: $identity", identity == CliProxyIdentityReading(null, null, null, null))
            }
        }
    }
}
