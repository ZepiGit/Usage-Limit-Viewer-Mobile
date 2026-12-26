package com.usagelimits.core.cliproxy

import android.app.Application
import com.usagelimits.core.model.ConnectionStatus
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SharedVectors
import com.usagelimits.core.model.UsageSnapshot
import com.usagelimits.core.network.ProviderEndpoints
import com.usagelimits.core.sync.RATE_LIMITED_PAUSE_MESSAGE
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.SocketPolicy
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * The `readings` of `cliproxy-responses.json`: what an account has stored after a pass in which the
 * server answered its usage request that way.
 */
@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class, sdk = [36])
class CliProxyReadingsVectorsTest {
    @get:Rule val folder = TemporaryFolder()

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
        val unconfirmed: Boolean = false,
        val projectMissing: Boolean = false,
    )

    private val file = SharedVectors.parse(
        SharedVectors.file("cliproxy-responses.json").readText(), JsonObject.serializer(),
    )
    private val cases = Json.decodeFromJsonElement(ListSerializer(ReadingCase.serializer()), file.getValue("readings"))
    private val sentences = file.getValue("messages").jsonObject.mapValues { it.value.jsonPrimitive.content }

    @Test fun `an account without a reading`() = everyCase { server.files = emptyList() }

    @Test fun `an account with a good reading`() = everyCase { server.files = listOf(server.entry("a")) }

    @Test fun `an account that needed a sign-in`() =
        everyCase { server.files = listOf(server.entry("a", needsSignIn = true)) }

    /** The time limit only fails a hung test. */
    private fun everyCase(before: CliProxyTestApp.() -> Unit) = runBlocking {
        assertTrue("no cases", cases.isNotEmpty())
        // These keys are optional, so a renamed one would go unnoticed.
        assertTrue("no unconfirmed account", cases.any { it.unconfirmed })
        assertTrue("no missing project", cases.any { it.projectMissing })
        CliProxyTestApp(folder.root).use { app ->
            app.server.identities["index-a"] = "uuid-one" to "org-one"
            withTimeout(60_000) {
                for (case in cases) {
                    app.server.usageAnswer = null
                    app.server.identityAnswer = null
                    app.server.type = if (case.projectMissing) "antigravity" else "claude"
                    app.server.project = "project-one".takeIf { case.projectMissing }
                    app.before()
                    assertEquals(case.name, CliProxyConnectResult.Answered(CliProxyOutcome.COMPLETE), app.connect())
                    app.check(case)
                    // The next case starts without a held server and without the account.
                    app.sync.removeServer()
                }
            }
        }
    }

    private suspend fun CliProxyTestApp.check(case: ReadingCase) {
        val before = repository.accountUsageOnce().singleOrNull()?.snapshot
        // A list that needs no sign-in any more takes the hint back before anything is read.
        val cleared = !case.needsSignIn && !case.unconfirmed && before?.connectionStatus == ConnectionStatus.RECONNECT_REQUIRED
        val earlier = if (cleared) before?.copy(connectionStatus = ConnectionStatus.UNKNOWN, errorMessage = null) else before
        val answer = case.outcome?.let { server.answer(it, case.innerStatus) }
        if (case.unconfirmed) {
            store.update {
                val known = CliProxyRememberedIdentity(
                    ProviderId.CLAUDE, "ada@example.test", null, "earlier", "ada@example.test", "uuid-one", "org-one", now,
                )
                it.copy(remembered = mapOf("a" to known))
            }
            server.identityAnswer = answer
        } else {
            server.usageAnswer = answer
        }
        if (case.projectMissing) {
            server.project = null
            for (row in repository.allAccounts()) repository.saveAccount(row.copy(attributes = row.attributes - "project_id"))
        }
        server.files = listOf(
            server.entry("a", needsSignIn = case.needsSignIn, writtenAt = "later".takeIf { case.unconfirmed }),
        )
        server.calls.clear()

        pass()

        val usage = ProviderEndpoints.Antigravity.QUOTA_URLS + ProviderEndpoints.Claude.USAGE_URL
        val sent = server.calls.count { it.second in usage }
        assertEquals("${case.name}: requests", if (case.send) 1 else 0, sent)
        if (case.needsSignIn) assertEquals("${case.name}: nothing at all is sent", 0, server.calls.size)
        val reading = repository.accountUsageOnce().single().snapshot
        if (!case.stored) {
            assertEquals("${case.name}: nothing is written", earlier, reading)
            return
        }
        checkNotNull(reading) { "${case.name}: nothing was stored" }
        assertEquals("${case.name}: time", now, reading.lastAttemptAt)
        val unchanged = earlier?.connectionStatus ?: ConnectionStatus.UNKNOWN
        if (case.connection == "asDirect") {
            val (message, connection) = asDirect(checkNotNull(case.innerStatus), unchanged)
            assertEquals("${case.name}: message", message, reading.errorMessage)
            assertEquals("${case.name}: connection", connection, reading.connectionStatus)
        } else {
            val message = case.message?.let(sentences::getValue) ?: asDirect(checkNotNull(case.innerStatus), unchanged).first
            assertEquals("${case.name}: message", message, reading.errorMessage)
            val expected = when (case.connection) {
                "reconnectRequired" -> ConnectionStatus.RECONNECT_REQUIRED
                "unchanged" -> unchanged
                else -> error("unknown connection ${case.connection}")
            }
            assertEquals("${case.name}: connection", expected, reading.connectionStatus)
        }
        if (case.innerStatus == 200) {
            assertEquals("${case.name}: windows", 1, reading.windows.size)
        } else {
            assertEquals("${case.name}: the earlier windows stay", earlier.windowsOrNone(), reading.windows)
        }
    }

    private fun UsageSnapshot?.windowsOrNone() = this?.windows.orEmpty()

    /** What a direct account stores after this status of its provider. */
    private fun asDirect(status: Int, unchanged: ConnectionStatus): Pair<String?, ConnectionStatus> = when (status) {
        200 -> null to ConnectionStatus.CONNECTED
        // A refused read shows that the sign-in was accepted.
        403 -> "Access denied for this account" to
            if (unchanged == ConnectionStatus.RECONNECT_REQUIRED) ConnectionStatus.UNKNOWN else unchanged
        429 -> RATE_LIMITED_PAUSE_MESSAGE to unchanged
        500 -> "Provider is having trouble (500)" to unchanged
        else -> error("no expectation for $status")
    }

    /** An answer to the call that is read as [outcome]. */
    private fun ScriptedServer.answer(outcome: String, innerStatus: Int?): MockResponse {
        fun refused(error: String) = MockResponse().setResponseCode(403).setBody("""{"error":"$error"}""")
        return when (outcome) {
            "delivered" -> delivered(checkNotNull(innerStatus), """{"five_hour":{"utilization":7}}""")
            "credentialUnavailable" -> MockResponse().setResponseCode(400)
            "relayFailed" -> MockResponse().setResponseCode(502)
            "invalidResponse" -> MockResponse().setBody("[]")
            "keyRejected" -> MockResponse().setResponseCode(401)
            "banned" -> refused("IP banned")
            "remoteDisabled" -> refused("remote management disabled")
            "blocked" -> refused("no")
            "notFound" -> MockResponse().setResponseCode(404)
            "redirected" -> MockResponse().setResponseCode(302).setHeader("Location", "/elsewhere")
            // A 5xx to a call means that the provider was not reached.
            "serverError" -> MockResponse().setResponseCode(418)
            "unreachable" -> MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST)
            else -> error("no answer for $outcome")
        }
    }
}
