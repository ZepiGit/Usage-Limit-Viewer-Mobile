package com.usagelimits.providers.codex

import com.usagelimits.core.auth.OAuthCredentials
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.network.JsonSupport
import com.usagelimits.core.network.ProviderException
import com.usagelimits.providers.RecordedRequest
import com.usagelimits.providers.scriptedHttp
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.UUID

/**
 * Spending a reset credit, as `docs/providers/codex.md` describes it: a POST to the `/consume`
 * route that carries the account header and the two credit-only headers, and that is never
 * repeated automatically, since a repeat can spend a second credit. Synthetic responses only.
 */
class CodexResetCreditConsumeTest {
    private val account = ProviderAccount(
        "local", ProviderId.CODEX, "synthetic", null, null, null, "synthetic", 0L, null,
        attributes = mapOf(CodexProvider.ATTR_ACCOUNT_ID to "acct-synthetic"),
    )
    private val credentials = OAuthCredentials(accessToken = "token-synthetic", refreshToken = null, idToken = null, expiresAt = null)

    @Test fun `a consume request names the account and carries the credit headers`() = runBlocking {
        val seen = mutableListOf<RecordedRequest>()
        CodexProvider(scriptedHttp(200 to "{}", seen = seen)).consumeResetCredit(account, credentials)

        val sent = seen.single()
        assertEquals("POST", sent.request.method)
        assertEquals("https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume", sent.request.url.toString())
        assertEquals("Bearer token-synthetic", sent.request.header("Authorization"))
        assertEquals("acct-synthetic", sent.request.header("Chatgpt-Account-Id"))
        assertEquals("codex-1", sent.request.header("OpenAI-Beta"))
        assertEquals("Codex Desktop", sent.request.header("Originator"))
        val body = JsonSupport.parseObject(sent.body)
        assertEquals(setOf("redeem_request_id"), body.keys)
        // Throws when the id is not a UUID.
        UUID.fromString(JsonSupport.string(body, "redeem_request_id")!!)
        Unit
    }

    @Test fun `a throttled or failing consume is sent once and not repeated`() = runTest {
        // runTest, so a retry back-off would pass on virtual time rather than hide behind a wait.
        for ((code, expected) in listOf(
            429 to ProviderException.RateLimited::class.java,
            503 to ProviderException.ServerError::class.java,
        )) {
            val seen = mutableListOf<RecordedRequest>()
            val error = runCatching {
                CodexProvider(scriptedHttp(code to "{}", seen = seen)).consumeResetCredit(account, credentials)
            }.exceptionOrNull()

            assertTrue("HTTP $code surfaces as ${expected.simpleName}, got $error", expected.isInstance(error))
            assertEquals("consume requests after HTTP $code", 1, seen.size)
        }
    }
}
