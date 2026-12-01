package com.usagelimits.providers.antigravity

import com.usagelimits.core.network.ProviderEndpoints.Antigravity
import com.usagelimits.providers.LoginChallenge
import com.usagelimits.providers.RecordedRequest
import com.usagelimits.providers.formFields
import com.usagelimits.providers.loopbackPortIsFree
import com.usagelimits.providers.queryParameters
import com.usagelimits.providers.scriptedHttp
import com.usagelimits.providers.sendLoopback
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/**
 * Every local app can reach Antigravity's fixed loopback port while a sign-in waits there. A
 * callback without the pending state must be turned away without ending the sign-in, and the
 * browser's real redirect must still complete it.
 *
 * Robolectric only because PKCE encodes with `android.util.Base64`. All fixtures are synthetic.
 */
@RunWith(RobolectricTestRunner::class)
class AntigravityForeignCallbackTest {

    private val tokenJson = """{"access_token":"a","refresh_token":"r","expires_in":3600}"""

    @Test
    fun `a callback carrying another state does not end the sign-in`() = assertRealRedirectSignsIn(
        foreign = listOf("code=stranger&state=not-ours", "code=stranger"),
    )

    @Test
    fun `a denial without the pending state does not end the sign-in`() = assertRealRedirectSignsIn(
        foreign = listOf("error=access_denied&state=not-ours", "error=access_denied"),
    )

    /**
     * Starts a sign-in, then sends the [foreign] callbacks and the real redirect, in that
     * order. Each foreign callback must get a 400, and the sign-in must complete by exchanging
     * the real code.
     */
    private fun assertRealRedirectSignsIn(foreign: List<String>) = runBlocking {
        val seen = mutableListOf<RecordedRequest>()
        val provider = AntigravityProvider(scriptedHttp(200 to tokenJson, seen = seen))
        val challenge = provider.beginLogin() as LoginChallenge.Redirect
        val state = queryParameters(challenge.authorizationUrl).getValue("state")

        val completing = async(Dispatchers.IO) { runCatching { provider.completeLogin(challenge, null) } }
        // Each send returns once the listener has answered it, so they arrive in this order.
        val answers = withContext(Dispatchers.IO) {
            (foreign + "code=real-code&state=$state").map { query ->
                sendLoopback(Antigravity.REDIRECT_PORT, "GET /oauth-callback?$query HTTP/1.1")
            }
        }
        // Checked before awaiting: a listener that turned the real redirect away would keep
        // waiting, and a failure here cancels the sign-in, which closes the listener.
        assertEquals("strangers get a 400, the real redirect a 200", foreign.map { 400 } + 200, answers)

        val credentials = completing.await().getOrThrow()
        assertEquals("a", credentials.accessToken)
        assertEquals("only the real code is exchanged", "real-code", formFields(seen.single().body)["code"])
        assertTrue("the port is released", loopbackPortIsFree(Antigravity.REDIRECT_PORT))
    }
}
