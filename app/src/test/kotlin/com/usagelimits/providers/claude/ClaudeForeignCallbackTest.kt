package com.usagelimits.providers.claude

import com.usagelimits.core.network.JsonSupport
import com.usagelimits.core.network.ProviderEndpoints.Claude
import com.usagelimits.providers.LoginChallenge
import com.usagelimits.providers.RecordedRequest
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
 * Every local app can reach Claude's fixed loopback port while a sign-in waits there. A
 * callback without the pending state must be turned away without ending the sign-in, and the
 * browser's real redirect must still complete it.
 *
 * Robolectric only because PKCE encodes with `android.util.Base64`. All fixtures are synthetic.
 */
@RunWith(RobolectricTestRunner::class)
class ClaudeForeignCallbackTest {

    private val tokenJson = """{"access_token":"a","refresh_token":"r","expires_in":3600}"""

    @Test
    fun `a callback carrying another state does not end the sign-in`() = assertRealRedirectSignsIn(
        foreign = listOf("code=stranger&state=not-ours", "code=stranger%23not-ours", "code=stranger"),
        real = { state -> "code=real-code&state=$state" },
    )

    @Test
    fun `a denial without the pending state does not end the sign-in`() = assertRealRedirectSignsIn(
        foreign = listOf("error=access_denied&state=not-ours", "error=access_denied"),
        real = { state -> "code=real-code&state=$state" },
    )

    @Test
    fun `a state carried only inside the code completes the sign-in`() = assertRealRedirectSignsIn(
        foreign = listOf("code=stranger%23not-ours"),
        real = { state -> "code=real-code%23$state" },
    )

    /**
     * Starts a sign-in, then sends the [foreign] callbacks and the redirect [real] builds from
     * the pending state, in that order. Each foreign callback must get a 400, and the sign-in
     * must complete by exchanging the real code with the pending state.
     */
    private fun assertRealRedirectSignsIn(
        foreign: List<String>,
        real: (state: String) -> String,
    ) = runBlocking {
        val seen = mutableListOf<RecordedRequest>()
        val provider = ClaudeProvider(scriptedHttp(200 to tokenJson, seen = seen))
        val challenge = provider.beginLogin() as LoginChallenge.Redirect
        val state = queryParameters(challenge.authorizationUrl).getValue("state")

        val completing = async(Dispatchers.IO) { runCatching { provider.completeLogin(challenge, null) } }
        // Each send returns once the listener has answered it, so they arrive in this order.
        val answers = withContext(Dispatchers.IO) {
            (foreign + real(state)).map { query ->
                sendLoopback(Claude.REDIRECT_PORT, "GET /callback?$query HTTP/1.1")
            }
        }
        // Checked before awaiting: a listener that turned the real redirect away would keep
        // waiting, and a failure here cancels the sign-in, which closes the listener.
        assertEquals("strangers get a 400, the real redirect a 200", foreign.map { 400 } + 200, answers)

        val credentials = completing.await().getOrThrow()
        assertEquals("a", credentials.accessToken)
        val exchange = JsonSupport.parseObject(seen.single().body)
        assertEquals("only the real code is exchanged", "real-code", JsonSupport.string(exchange, "code"))
        assertEquals(state, JsonSupport.string(exchange, "state"))
        assertTrue("the port is released", loopbackPortIsFree(Claude.REDIRECT_PORT))
    }
}
