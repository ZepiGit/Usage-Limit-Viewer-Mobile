package com.usagelimits.core.cliproxy

import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SharedVectors
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import okhttp3.mockwebserver.MockResponse
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * What may be sent and how answers are read, proven against the vector files the Swift suite reads
 * too. The request rules are checked on what [CliProxyClient] really sends.
 */
class CliProxyProtocolVectorsTest {

    @Serializable
    private data class ResponseFile(
        val description: String,
        val textRule: String,
        val statusRule: String,
        val listRule: String,
        val entryRule: String,
        val reconcileRule: String,
        val callRule: String,
        val readingsRule: String,
        val gateRule: String,
        val messagesRule: String,
        val schema: String,
        val list: List<ListCase>,
        val call: List<CallCase>,
        val readings: List<ReadingCase>,
        val gate: List<GateCase>,
        val recording: List<RecordingCase>,
        val messages: Map<String, String>,
    )

    /** [credentials] stay JSON, so a key this test does not know makes the comparison fail. */
    @Serializable
    private data class ListCase(
        val name: String,
        val status: Int?,
        val body: String,
        val outcome: String,
        val credentials: List<JsonObject>?,
    )

    @Serializable
    private data class CallCase(
        val name: String,
        val status: Int?,
        val body: String,
        val outcome: String,
        val delivered: Delivered?,
    )

    @Serializable
    private data class Delivered(val status: Int, val retryAfter: String?, val body: String)

    @Serializable
    private data class ReadingCase(
        val name: String,
        val needsSignIn: Boolean,
        val outcome: String?,
        val innerStatus: Int?,
        val send: Boolean,
        val message: String?,
        val connection: String,
        val stored: Boolean,
    )

    @Serializable
    private data class GateCase(
        val name: String,
        val last: String?,
        val minutesSince: Long,
        val trigger: String,
        val send: Boolean,
    )

    @Serializable
    private data class RecordingCase(
        val name: String,
        val stored: String?,
        val minutesSince: Long,
        val received: String,
        val kept: String,
    )

    @Serializable
    private data class RequestFile(
        val description: String,
        val managementRule: String,
        val upstreamRule: String,
        val bodyRule: String,
        val schema: String,
        val management: List<Route>,
        val deniedManagement: List<DeniedRoute>,
        val allowed: List<Upstream>,
        val denied: List<DeniedUpstream>,
        val deniedBodies: List<DeniedBody>,
    )

    @Serializable
    private data class Route(val method: String, val route: String)

    @Serializable
    private data class DeniedRoute(val name: String, val method: String, val route: String)

    @Serializable
    private data class Upstream(val provider: String, val method: String, val url: String)

    @Serializable
    private data class DeniedUpstream(
        val name: String,
        val provider: String,
        val method: String,
        val url: String,
        val authorization: String,
    )

    @Serializable
    private data class DeniedBody(val name: String, val provider: String = "claude", val body: JsonObject)

    private val responses =
        SharedVectors.parse(SharedVectors.file("cliproxy-responses.json").readText(), ResponseFile.serializer())
    private val requests =
        SharedVectors.parse(SharedVectors.file("cliproxy-requests.json").readText(), RequestFile.serializer())

    /** `KEY_REJECTED` is `keyRejected` in the file. */
    private fun Enum<*>.vectorName(): String =
        name.lowercase().split('_').let { words -> words.first() + words.drop(1).joinToString("") { it.replaceFirstChar(Char::uppercase) } }

    private fun outcome(name: String) = CliProxyOutcome.entries.single { it.vectorName() == name }

    private fun provider(name: String) = requireNotNull(ProviderId.fromId(name)) { "unknown provider $name" }

    private fun CliProxyListEntry.toVector(): JsonObject = when (this) {
        is CliProxyListEntry.Supported -> buildJsonObject {
            put("id", id)
            put("authIndex", authIndex)
            put("provider", provider.id)
            put("email", email)
            put("workspace", workspace)
            put("project", project)
            put("plan", plan)
            put("enabled", enabled)
            put("needsSignIn", needsSignIn)
        }
        is CliProxyListEntry.Unsupported -> buildJsonObject {
            put("id", id)
            put("unsupported", type)
            put("enabled", enabled)
        }
    }

    @Test
    fun `every section holds cases`() {
        val sections = mapOf(
            "list" to responses.list, "call" to responses.call, "readings" to responses.readings,
            "gate" to responses.gate, "recording" to responses.recording, "management" to requests.management,
            "deniedManagement" to requests.deniedManagement, "allowed" to requests.allowed,
            "denied" to requests.denied, "deniedBodies" to requests.deniedBodies,
        )
        for ((name, cases) in sections) assertTrue("$name is empty", cases.isNotEmpty())
    }

    @Test
    fun `every shared list answer is read as expected`() {
        for (case in responses.list) {
            val list = CliProxyProtocol.readList(case.status, case.body)
            assertEquals("${case.name}: outcome", case.outcome, list.outcome.vectorName())
            assertEquals("${case.name}: credentials", case.credentials, list.entries?.map { it.toVector() })
        }
    }

    @Test
    fun `every shared call answer is read as expected`() {
        for (case in responses.call) {
            val reply = CliProxyProtocol.readCall(case.status, case.body)
            assertEquals("${case.name}: outcome", case.outcome, reply.outcome.vectorName())
            assertEquals(
                "${case.name}: delivered",
                case.delivered,
                reply.delivered?.let { Delivered(it.status, it.retryAfter, it.body) },
            )
        }
    }

    @Test
    fun `every shared outcome stores what is expected`() {
        for (case in responses.readings) {
            val reading = CliProxyProtocol.reading(case.needsSignIn, case.outcome?.let(::outcome), case.innerStatus)
            assertEquals("${case.name}: send", case.send, reading.send)
            assertEquals("${case.name}: message", case.message, reading.message?.vectorName())
            assertEquals("${case.name}: connection", case.connection, reading.connection.vectorName())
            assertEquals("${case.name}: stored", case.stored, reading.stored)
        }
    }

    @Test
    fun `the gate answers every shared case as expected`() {
        for (case in responses.gate) {
            val trigger = CliProxyTrigger.entries.single { it.vectorName() == case.trigger }
            assertEquals(case.name, case.send, CliProxyProtocol.maySend(case.last?.let(::outcome), case.minutesSince, trigger))
        }
    }

    @Test
    fun `a received outcome replaces the stored one as expected`() {
        for (case in responses.recording) {
            val replaces = CliProxyProtocol.replacesStored(
                case.stored?.let(::outcome), case.minutesSince, outcome(case.received),
            )
            assertEquals(case.name, case.kept, if (replaces) "received" else "stored")
        }
    }

    @Test
    fun `minutes are rounded down on both sides of now`() {
        assertEquals(29L, CliProxyProtocol.minutesSince(atMs = 0L, nowMs = 1_799_999L))
        assertEquals(30L, CliProxyProtocol.minutesSince(atMs = 0L, nowMs = 1_800_000L))
        assertEquals(-1L, CliProxyProtocol.minutesSince(atMs = 1L, nowMs = 0L))
    }

    @Test
    fun `the sentences are exactly the shared ones`() {
        assertEquals(responses.messages, CliProxyMessage.entries.associate { it.vectorName() to it.sentence })
        // The alert code reads the word as a lost sign-in.
        for (message in CliProxyMessage.entries) {
            assertFalse(message.name, message.sentence.contains("expired", ignoreCase = true))
        }
    }

    @Test
    fun `a bare word is not JSON`() {
        assertEquals(CliProxyOutcome.INVALID_RESPONSE, CliProxyProtocol.readList(200, """{"files":[],"x":nope}""").outcome)
        assertEquals(
            CliProxyOutcome.INVALID_RESPONSE,
            CliProxyProtocol.readCall(200, """{"status_code":200,"body":"{}","x":[nope]}""").outcome,
        )
    }

    @Test
    fun `the allowlist holds exactly the shared requests`() {
        assertEquals(
            requests.management.map { CliProxyAllowlist.Route(it.method, it.route) }.toSet(),
            setOf(CliProxyAllowlist.LIST, CliProxyAllowlist.CALL),
        )
        assertEquals(
            requests.allowed.map { CliProxyAllowlist.Upstream(provider(it.provider), it.method, it.url) }.toSet(),
            CliProxyAllowlist.upstream,
        )
    }

    @Test
    fun `no denied management route passes, whatever it carries`() {
        val body = buildJsonObject {
            put("auth_index", "00000000000000a1")
            put("method", "GET")
            put("url", "https://api.anthropic.com/api/oauth/usage")
            put("header", buildJsonObject { put("Authorization", CliProxyAllowlist.AUTHORIZATION) })
        }
        assertTrue(CliProxyAllowlist.allows(CliProxyAllowlist.CALL, ProviderId.CLAUDE, body))
        for (case in requests.deniedManagement) {
            val route = CliProxyAllowlist.Route(case.method, case.route)
            assertFalse("${case.name}: without a body", CliProxyAllowlist.allows(route, null, null))
            assertFalse("${case.name}: with a body", CliProxyAllowlist.allows(route, ProviderId.CLAUDE, body))
        }
    }

    @Test(timeout = 30_000)
    fun `every allowed upstream request is sent as it is listed`() = runBlocking<Unit> {
        CliProxyTestServer().use { proxy ->
            val client = proxy.client()
            for (case in requests.allowed) {
                proxy.server.enqueue(MockResponse().setBody("""{"status_code":200,"body":"{}"}"""))
                val reply = client.call(
                    "00000000000000a1", provider(case.provider), case.method, case.url,
                    mapOf("Authorization" to "Bearer \$TOKEN\$"), body = null,
                )
                assertEquals(case.url, CliProxyOutcome.DELIVERED, reply.outcome)
                val sent = proxy.server.takeRequest()
                assertEquals(case.url, "POST /v8/management/requests/api-call", "${sent.method} ${sent.path}")
                val body = Json.parseToJsonElement(sent.body.readUtf8()).jsonObject
                assertEquals(case.url, setOf("auth_index", "method", "url", "header"), body.keys)
                assertEquals(case.url, case.method, body.getValue("method").jsonPrimitive.content)
                assertEquals(case.url, case.url, body.getValue("url").jsonPrimitive.content)
            }
        }
    }

    @Test(timeout = 30_000)
    fun `no denied upstream request opens a connection`() = runBlocking<Unit> {
        CliProxyTestServer().use { proxy ->
            val client = proxy.client()
            for (case in requests.denied) {
                val failure = runCatching {
                    client.call(
                        "00000000000000a1", provider(case.provider), case.method, case.url,
                        mapOf("Authorization" to case.authorization), body = null,
                    )
                }.exceptionOrNull()
                assertEquals(
                    "${case.name}: refused, got $failure",
                    CliProxyRefusedException.Reason.NOT_ALLOWED, (failure as? CliProxyRefusedException)?.reason,
                )
                assertEquals("${case.name}: calls", 0, proxy.calls.size)
            }
        }
    }

    @Test(timeout = 30_000)
    fun `no denied body can leave the client`() = runBlocking<Unit> {
        // What the parameters of a call can express. The client never writes any other field.
        val required = setOf("auth_index", "method", "url", "header")
        val expressible = requests.deniedBodies.filter {
            it.body.keys.containsAll(required) && (required + "data").containsAll(it.body.keys)
        }
        assertTrue("no body can be tried through the client", expressible.isNotEmpty())
        CliProxyTestServer().use { proxy ->
            val client = proxy.client()
            for (case in requests.deniedBodies) {
                val provider = provider(case.provider)
                assertFalse(
                    "${case.name}: the check before the send",
                    CliProxyAllowlist.allows(CliProxyAllowlist.CALL, provider, case.body),
                )
                if (case !in expressible) continue

                proxy.server.enqueue(MockResponse().setBody("""{"status_code":200,"body":"{}"}"""))
                val failure = runCatching {
                    client.call(
                        authIndex = case.body.getValue("auth_index").jsonPrimitive.content,
                        provider = provider,
                        method = case.body.getValue("method").jsonPrimitive.content,
                        url = case.body.getValue("url").jsonPrimitive.content,
                        headers = case.body.getValue("header").jsonObject.mapValues { it.value.jsonPrimitive.content },
                        body = case.body["data"]?.jsonPrimitive?.content,
                    )
                }.exceptionOrNull()
                assertEquals(
                    "${case.name}: refused, got $failure",
                    CliProxyRefusedException.Reason.NOT_ALLOWED, (failure as? CliProxyRefusedException)?.reason,
                )
                assertEquals("${case.name}: calls", 0, proxy.calls.size)
            }
        }
    }
}
