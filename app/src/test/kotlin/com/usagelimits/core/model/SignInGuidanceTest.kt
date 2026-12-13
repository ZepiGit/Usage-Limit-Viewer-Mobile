package com.usagelimits.core.model

import com.usagelimits.core.network.LoginCancellationReason
import com.usagelimits.core.network.ProviderException
import com.usagelimits.providers.credits.CreditError
import kotlinx.serialization.Serializable
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SignInGuidanceTest {
    @Serializable private data class File(val description: String, val vectors: List<Vector>)
    @Serializable private data class Vector(val provider: String, val flow: String, val failure: String, val expected: String?)

    @Test fun `typed and stored failures select the shared recovery action`() {
        val file = SharedVectors.file("sign-in-guidance.json")
        val cases = SharedVectors.parse(file.readText(), File.serializer()).vectors
        assertTrue(cases.isNotEmpty())
        for (case in cases) {
            val result = when (case.flow) {
                "browser" -> SignInGuidance.login(
                    requireNotNull(ProviderId.fromId(case.provider)),
                    ProviderException.LoginCancelled.refused(case.failure),
                    pastedKey = false,
                )
                "usage", "key" -> SignInGuidance.login(
                    requireNotNull(ProviderId.fromId(case.provider)),
                    when (case.failure) {
                        "401" -> ProviderException.Unauthorized("secret")
                        "403" -> ProviderException.Forbidden("secret")
                        "denied" -> ProviderException.LoginCancelled.refused("access_denied")
                        "missing_project" -> ProviderException.MalformedPayload("loadCodeAssist returned no GCP project id.")
                        "expired_token" -> ProviderException.LoginCancelled.deviceExpired()
                        else -> error("Unknown usage failure: $case")
                    },
                    pastedKey = case.flow == "key",
                )
                "credit" -> SignInGuidance.credit(
                    requireNotNull(CreditProviderId.fromId(case.provider)),
                    when (case.failure) {
                        "401", "403" -> CreditError.Rejected(case.failure.toInt())
                        "scope" -> CreditError.MissingScope()
                        "team" -> if (case.provider == "xai") CreditError.TeamIdRequired() else CreditError.TeamDenied()
                        else -> error("Unknown credit failure: $case")
                    },
                )
                "storedUsage" -> SignInGuidance.stored(requireNotNull(ProviderId.fromId(case.provider)), case.failure)
                "storedCredit" -> SignInGuidance.stored(requireNotNull(CreditProviderId.fromId(case.provider)), case.failure)
                else -> error("Unknown flow: $case")
            }
            val expected = case.expected?.let { token ->
                SignInGuidance.entries.single { it.name.replace("_", "").equals(token, ignoreCase = true) }
            }
            assertEquals(case.toString(), expected, result)
        }
    }

    @Test fun `only a typed cancellation can expire the code`() {
        val untrusted = ProviderException.LoginCancelled("Device login expired before it was approved")
        assertNull(SignInGuidance.login(ProviderId.KIMI, untrusted, pastedKey = false))
        val browser = ProviderException.LoginCancelled(reason = LoginCancellationReason.BROWSER_TIMEOUT)
        assertEquals(SignInGuidance.BROWSER_TIMEOUT, SignInGuidance.login(ProviderId.CODEX, browser, pastedKey = false))
    }
}
