package com.usagelimits.providers

import com.usagelimits.core.model.SharedVectors
import com.usagelimits.core.network.JsonSupport
import com.usagelimits.providers.antigravity.AntigravityProvider
import com.usagelimits.providers.claude.ClaudeProvider
import com.usagelimits.providers.codex.CodexProvider
import com.usagelimits.providers.devin.DevinProvider
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.net.URI

/**
 * Which loopback callback answers a pending browser sign-in, read from the table iOS's
 * `CallbackStateVectorsTests` reads too. Each case runs the provider's real sign-in: the
 * callback goes to its listener, and the test reads whether the listener accepted it and which
 * code reached the token endpoint.
 *
 * Robolectric only because PKCE encodes with `android.util.Base64`. All fixtures are synthetic.
 */
@RunWith(RobolectricTestRunner::class)
class CallbackStateVectorsTest {

    @Serializable
    private data class VectorFile(val description: String, val cases: List<Vector>)

    @Serializable
    private data class Vector(val name: String, val provider: String, val query: String, val code: String?)

    /** A token response every one of the four providers can read. */
    private val tokenJson =
        """{"access_token":"a","refresh_token":"r","id_token":"i","expires_in":3600,"token":"t"}"""

    @Test
    fun `each provider's listener answers the shared callback table`() {
        val vectors = SharedVectors.parse(
            SharedVectors.file("callback-state.json").readText(),
            VectorFile.serializer(),
        ).cases
        assertTrue(vectors.isNotEmpty())
        for (vector in vectors) runBlocking { check(vector) }
    }

    private suspend fun check(vector: Vector) = coroutineScope {
        val seen = mutableListOf<RecordedRequest>()
        val http = scriptedHttp(200 to tokenJson, seen = seen)
        val provider: UsageProvider = when (vector.provider) {
            "claude" -> ClaudeProvider(http)
            "codex" -> CodexProvider(http)
            "antigravity" -> AntigravityProvider(http)
            "devin" -> DevinProvider(http)
            else -> throw AssertionError("${vector.name}: unknown provider ${vector.provider}")
        }
        val challenge = provider.beginLogin() as LoginChallenge.Redirect
        val state = queryParameters(challenge.authorizationUrl).getValue("state")
        val redirect = URI(challenge.redirectUri)

        val completing = async(Dispatchers.IO) { runCatching { provider.completeLogin(challenge, null) } }
        val answer = withContext(Dispatchers.IO) {
            sendLoopback(redirect.port, "GET ${redirect.path}?${vector.query.replace("{state}", state)} HTTP/1.1")
        }
        if (vector.code == null) {
            // Not an answer: the listener turned it away and is still waiting, so the test ends
            // the sign-in, which closes the listener.
            completing.cancelAndJoin()
            assertEquals(vector.name, 400, answer)
            assertTrue(vector.name, seen.isEmpty())
        } else {
            assertEquals(vector.name, 200, answer)
            completing.await().getOrThrow()
            assertEquals(vector.name, vector.code, exchangedCode(seen.single().body))
        }
    }

    /** Claude and Devin post JSON to their token endpoints, Codex and Antigravity a form. */
    private fun exchangedCode(body: String): String? =
        if (body.startsWith("{")) {
            JsonSupport.string(JsonSupport.parseObject(body), "code")
        } else {
            formFields(body)["code"]
        }
}
