package com.usagelimits.core.model

import com.usagelimits.core.network.LoginCancellationReason
import com.usagelimits.core.network.ProviderException
import com.usagelimits.core.notifications.NotificationEvaluator
import com.usagelimits.providers.credits.CreditError

/** Only decisions, never server text. A rejected regional credential is not proof of a wrong region. */
enum class SignInGuidance {
    SESSION, REGIONAL_SESSION, KEY, REGIONAL_KEY, ACCESS_DENIED, REGIONAL_DENIED, PAID_PLAN,
    APPROVAL_DENIED, SCOPE, DEVICE_EXPIRED, BROWSER_TIMEOUT, CREDIT_KEY, CREDIT_DENIED,
    ACCOUNT_SCOPE, BILLING_SCOPE, MISSING_KEY, PROJECT;

    companion object {
        fun login(provider: ProviderId, error: ProviderException, pastedKey: Boolean): SignInGuidance? = when (error) {
            is ProviderException.Unauthorized -> rejected(provider, pastedKey)
            is ProviderException.Forbidden -> denied(provider)
            is ProviderException.LoginCancelled -> when (error.reason) {
                LoginCancellationReason.CODE_EXPIRED -> DEVICE_EXPIRED
                LoginCancellationReason.BROWSER_TIMEOUT -> BROWSER_TIMEOUT
                LoginCancellationReason.DENIED -> APPROVAL_DENIED
                LoginCancellationReason.MISSING_SCOPE -> SCOPE
                LoginCancellationReason.OTHER -> null
            }
            is ProviderException.MalformedPayload -> if (provider == ProviderId.ANTIGRAVITY &&
                error.message?.startsWith("loadCodeAssist returned no GCP project id.") == true
            ) PROJECT else null
            else -> null
        }

        fun stored(provider: ProviderId, message: String): SignInGuidance? = when (message) {
            NotificationEvaluator.SIGN_IN_EXPIRED_MESSAGE, "This account needs signing in again.",
            "No credentials are stored for the account." -> rejected(provider, pastedKey = false)
            "Access denied for this account" -> denied(provider)
            "The sign-in code expired before it was approved." -> DEVICE_EXPIRED
            "The sign-in was not completed in time." -> BROWSER_TIMEOUT
            else -> null
        }

        private fun rejected(provider: ProviderId, pastedKey: Boolean): SignInGuidance = when {
            provider == ProviderId.KIMI && !pastedKey -> REGIONAL_SESSION
            ProviderRegion.options(provider).isNotEmpty() -> REGIONAL_KEY
            pastedKey || provider == ProviderId.OPENCODE || provider == ProviderId.OLLAMA || provider == ProviderId.CCODE -> KEY
            else -> SESSION
        }

        private fun denied(provider: ProviderId): SignInGuidance = when {
            provider == ProviderId.CCODE -> PAID_PLAN
            ProviderRegion.options(provider).isNotEmpty() -> REGIONAL_DENIED
            else -> ACCESS_DENIED
        }

        fun credit(provider: CreditProviderId, error: CreditError): SignInGuidance? = when (error) {
            is CreditError.Rejected -> rejectedCredit(provider, error.status)
            is CreditError.MissingScope -> ACCOUNT_SCOPE
            is CreditError.Unavailable -> if (error.message == NO_STORED_KEY) MISSING_KEY else null
            else -> null
        }

        fun stored(provider: CreditProviderId, message: String): SignInGuidance? = when (message) {
            rejected401 -> rejectedCredit(provider, 401)
            rejected403 -> rejectedCredit(provider, 403)
            missingScope -> ACCOUNT_SCOPE
            NO_STORED_KEY -> MISSING_KEY
            else -> null
        }

        private fun rejectedCredit(provider: CreditProviderId, status: Int): SignInGuidance? = when (status) {
            401 -> if (provider.hasRegion) REGIONAL_KEY else CREDIT_KEY
            403 -> when (provider) {
                CreditProviderId.DEEPINFRA -> ACCOUNT_SCOPE
                CreditProviderId.FAL -> BILLING_SCOPE
                CreditProviderId.MOONSHOT -> REGIONAL_DENIED
                else -> CREDIT_DENIED
            }
            else -> null
        }

        private const val NO_STORED_KEY = "No balance could be read (no key is stored for this account)."
        private val rejected401 = CreditError.Rejected(401).message
        private val rejected403 = CreditError.Rejected(403).message
        private val missingScope = CreditError.MissingScope().message
    }
}
