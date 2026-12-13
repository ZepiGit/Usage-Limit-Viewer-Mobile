package com.usagelimits.providers

import com.usagelimits.core.network.HttpClient
import com.usagelimits.core.network.LoginCancellationReason
import com.usagelimits.core.network.ProviderException
import com.usagelimits.providers.codex.CodexProvider
import com.usagelimits.providers.kimi.KimiProvider
import com.usagelimits.providers.meta.MetaProvider
import com.usagelimits.providers.xai.XaiProvider
import kotlinx.coroutines.test.runTest
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test

/** Entirely synthetic replies; no provider connection is made. */
class DevicePollProtocolTest {
    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test fun `HTTP errors end both device grants and slow down persists`() = runTest {
        for (kimi in listOf(true, false)) {
            for (error in listOf("access_denied", "expired_token", "invalid_client", "slow_down")) {
                val replies = if (error == "slow_down") listOf(
                    400 to """{"error":"slow_down"}""",
                    400 to """{"error":"authorization_pending"}""",
                    200 to """{"access_token":"synthetic-access"}""",
                ) else listOf(
                    400 to """{"error":"$error"}""",
                    200 to """{"access_token":"synthetic-unexpected"}""",
                )
                var requests = 0
                val http = HttpClient(OkHttpClient.Builder().addInterceptor { chain ->
                    val (code, body) = replies[requests++]
                    Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1)
                        .code(code).message("synthetic").body(body.toResponseBody(HttpClient.JSON_MEDIA_TYPE)).build()
                }.build())
                val provider: UsageProvider = if (kimi) KimiProvider(http, nowMs = { 0 }, version = "test")
                    else XaiProvider(http, nowMs = { 0 })
                val challenge = LoginChallenge.DeviceCode(
                    userCode = if (kimi) "TEST|synthetic-device" else "TEST|synthetic-device|https://auth.x.ai/token",
                    verificationUri = "https://example.invalid", verificationUriComplete = null,
                    expiresAt = 60_000, pollIntervalMs = 5_000,
                )
                val start = testScheduler.currentTime
                val result = runCatching { provider.completeLogin(challenge) }
                if (error == "slow_down") {
                    assertEquals("synthetic-access", result.getOrThrow().accessToken)
                    assertEquals("both waits use the increased interval", 20_000L, testScheduler.currentTime - start)
                    assertEquals(3, requests)
                } else {
                    assertTrue("$kimi / $error must fail", result.isFailure)
                    // Only the RFC 8628 user-decision codes (access_denied, expired_token) end
                    // a grant as a cancellation. An unknown terminal code — invalid_client
                    // among them — reaches the poll loop's else-branch and surfaces as
                    // Unexpected (KimiProvider.kt:156, XaiProvider.kt:218), which still stops
                    // the grant after one request rather than polling to expiry.
                    if (error == "invalid_client") {
                        assertTrue(
                            "invalid_client is a protocol fault, not a user refusal",
                            result.exceptionOrNull() is ProviderException.Unexpected,
                        )
                    } else {
                        val expected = if (error == "expired_token") LoginCancellationReason.CODE_EXPIRED
                            else LoginCancellationReason.DENIED
                        assertEquals(expected, (result.exceptionOrNull() as? ProviderException.LoginCancelled)?.reason)
                    }
                    assertEquals(1, requests)
                }
            }
        }
    }

    private class Reply(val code: Int, val body: String, val retryAfter: String? = null)

    /** Answers from [replies] in order, the last one repeating, and counts the requests. */
    private class Scripted(replies: List<Reply>) {
        var requests = 0
        val http = HttpClient(OkHttpClient.Builder().addInterceptor { chain ->
            val reply = replies.getOrElse(requests++) { replies.last() }
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1)
                .code(reply.code).message("synthetic")
                .apply { reply.retryAfter?.let { header("Retry-After", it) } }
                .body(reply.body.toResponseBody(HttpClient.JSON_MEDIA_TYPE)).build()
        }.build())
    }

    /**
     * The three Android polls a 429 used to end. Kimi and xAI run RFC 8628; Codex runs its own,
     * where "not yet" is a 403 and an approval still needs one code exchange.
     */
    private enum class Poll(val userCode: String, val requestsToApprove: Int) {
        KIMI("TEST|synthetic-device", 3),
        XAI("TEST|synthetic-device|https://auth.x.ai/token", 3),
        CODEX("TEST|synthetic-device-auth", 4),
    }

    private fun throttledProvider(poll: Poll, http: HttpClient, nowMs: () -> Long): UsageProvider = when (poll) {
        Poll.KIMI -> KimiProvider(http, nowMs = nowMs, version = "test")
        Poll.XAI -> XaiProvider(http, nowMs = nowMs)
        Poll.CODEX -> CodexProvider(http, nowMs = nowMs)
    }

    private fun throttledChallenge(poll: Poll) = LoginChallenge.DeviceCode(
        userCode = poll.userCode,
        verificationUri = "https://example.invalid", verificationUriComplete = null,
        expiresAt = 60_000, pollIntervalMs = 5_000,
    )

    private fun approvedAfterThrottle(poll: Poll, retryAfter: String?) = listOf(
        Reply(429, "", retryAfter),
        if (poll == Poll.CODEX) Reply(403, "not yet") else Reply(400, """{"error":"authorization_pending"}"""),
        if (poll == Poll.CODEX) {
            Reply(200, """{"authorization_code":"synthetic-code","code_verifier":"synthetic-verifier"}""")
        } else {
            Reply(200, """{"access_token":"synthetic-access"}""")
        },
        // Codex exchanges the approved code; Kimi and xAI never ask.
        Reply(200, """{"access_token":"synthetic-access"}"""),
    )

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test fun `HTTP 429 slows the device poll down and the sign-in completes`() = runTest {
        for (poll in Poll.entries) {
            // Without a hint the 429 adds five seconds to this wait and the next; a 30-second
            // Retry-After is waited out in full and leaves the interval at five.
            for ((retryAfter, waited) in listOf(null to 20_000L, "30" to 35_000L)) {
                val script = Scripted(approvedAfterThrottle(poll, retryAfter))
                val start = testScheduler.currentTime
                val provider = throttledProvider(poll, script.http) { testScheduler.currentTime - start }

                val credentials = provider.completeLogin(throttledChallenge(poll))

                assertEquals("synthetic-access", credentials.accessToken)
                assertEquals("$poll / $retryAfter", waited, testScheduler.currentTime - start)
                assertEquals(poll.requestsToApprove, script.requests)
            }
        }
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test fun `a device poll that keeps drawing HTTP 429 ends when the code expires`() = runTest {
        for (poll in Poll.entries) {
            // Without a hint: polls at 0, 10, 25 and 45 s; the last wait would be 25 s but stops at
            // the expiry, so the code is reported expired at 60 s, not 70. An hour-long
            // Retry-After waits only the minute the code has left.
            for ((retryAfter, polls, ended) in listOf(Triple(null, 4, 60_000L), Triple("3600", 1, 60_000L))) {
                val script = Scripted(listOf(Reply(429, "", retryAfter)))
                val start = testScheduler.currentTime
                val provider = throttledProvider(poll, script.http) { testScheduler.currentTime - start }

                val result = runCatching { provider.completeLogin(throttledChallenge(poll)) }

                assertTrue(
                    "$poll / $retryAfter: ${result.exceptionOrNull()}",
                    result.exceptionOrNull() is ProviderException.LoginCancelled,
                )
                assertEquals("$poll / $retryAfter", ended, testScheduler.currentTime - start)
                assertEquals(polls, script.requests)
            }
        }
    }

    /** Every Android device poll, Meta included, with the challenge code it reads. */
    private fun expiringProvider(name: String, http: HttpClient, nowMs: () -> Long): Pair<UsageProvider, String> =
        when (name) {
            "kimi" -> KimiProvider(http, nowMs = nowMs, version = "test") to "TEST|synthetic-device"
            "xai" -> XaiProvider(http, nowMs = nowMs) to "TEST|synthetic-device|https://auth.x.ai/token"
            "meta" -> MetaProvider(http, nowMs = nowMs) to "TEST|synthetic-device"
            else -> CodexProvider(http, nowMs = nowMs) to "TEST|synthetic-device-auth"
        }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test fun `no wait of a device poll runs past the code's expiry`() = runTest {
        // A 58-second code polled every 5 s is polled at 0, 5, … 55 s, and the last wait stops at
        // 58 s instead of running to 60: the user is told the code expired at its expiry.
        // slow_down polls at 0, 10, 25 and 45 s, and its last wait of 25 s stops at 13.
        val pending = Reply(400, """{"error":"authorization_pending"}""")
        val slowDown = Reply(400, """{"error":"slow_down"}""")
        val unavailable = Reply(503, "")
        val notYet = Reply(403, "not yet")
        val cases = listOf(
            Triple("kimi", pending, 12), Triple("xai", pending, 12), Triple("meta", pending, 12),
            Triple("codex", notYet, 12),
            Triple("kimi", slowDown, 4), Triple("xai", slowDown, 4), Triple("meta", slowDown, 4),
            Triple("kimi", unavailable, 12), Triple("xai", unavailable, 12), Triple("meta", unavailable, 12),
            Triple("codex", unavailable, 12),
        )
        for ((name, reply, polls) in cases) {
            val label = "$name / ${reply.code} ${reply.body}"
            val script = Scripted(listOf(reply))
            val start = testScheduler.currentTime
            val (provider, userCode) = expiringProvider(name, script.http) { testScheduler.currentTime - start }
            val challenge = LoginChallenge.DeviceCode(
                userCode = userCode, verificationUri = "https://example.invalid", verificationUriComplete = null,
                expiresAt = 58_000, pollIntervalMs = 5_000,
            )

            val result = runCatching { provider.completeLogin(challenge) }

            assertEquals(label, LoginCancellationReason.CODE_EXPIRED,
                (result.exceptionOrNull() as? ProviderException.LoginCancelled)?.reason)
            assertEquals(label, 58_000L, testScheduler.currentTime - start)
            assertEquals(label, polls, script.requests)
        }
    }
}
