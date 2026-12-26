package com.usagelimits.core.network

internal const val RATE_LIMITED_REQUEST_MESSAGE = "Rate limited. Try again later."

enum class LoginCancellationReason { DENIED, CODE_EXPIRED, BROWSER_TIMEOUT, MISSING_SCOPE, OTHER }

/** Failures the sync layer and UI can react to differently. */
sealed class ProviderException(message: String, cause: Throwable? = null) : Exception(message, cause) {

    /** Token rejected. The account needs re-authentication. */
    class Unauthorized(message: String = "Authentication expired") : ProviderException(message)

    /** Authenticated but not permitted — revoked access, or a plan without this quota. */
    class Forbidden(message: String = "Access denied") : ProviderException(message)

    /** Provider asked us to back off. [retryAfterMs] mirrors Retry-After when present. */
    class RateLimited(val retryAfterMs: Long?, message: String = "Rate limited") :
        ProviderException(message)

    /** Provider-side failure; retrying later is reasonable. */
    class ServerError(val statusCode: Int, message: String) : ProviderException(message)

    /** No usable network. */
    class Offline(
        message: String = "No network connection",
        cause: Throwable? = null,
        /** True only when the transport failed before an HTTP exchange could start. */
        val requestNotSent: Boolean = false,
    ) :
        ProviderException(message, cause)

    /**
     * The response parsed but did not contain what we expect — most likely the upstream
     * endpoint changed shape. Surfaced distinctly so it can be reported rather than
     * mistaken for an outage.
     */
    class MalformedPayload(message: String, cause: Throwable? = null) :
        ProviderException(message, cause)

    class LoginCancelled(
        message: String = "Login cancelled",
        val reason: LoginCancellationReason = LoginCancellationReason.OTHER,
    ) : ProviderException(message) {
        companion object {
            fun deviceExpired() = LoginCancelled(
                "Device login expired before it was approved", LoginCancellationReason.CODE_EXPIRED,
            )

            fun refused(code: String) = LoginCancelled(
                "Sign-in refused",
                when (code) {
                    "access_denied" -> LoginCancellationReason.DENIED
                    "invalid_scope", "insufficient_scope" -> LoginCancellationReason.MISSING_SCOPE
                    else -> LoginCancellationReason.OTHER
                },
            )
        }
    }

    /** Another app holds the fixed loopback [port] a browser sign-in returns to. */
    class LoopbackPortInUse(val port: Int, cause: Throwable? = null) :
        ProviderException("Cannot listen on port $port for the login redirect", cause)

    /**
     * The loopback listener could not be opened, and not because another app holds a fixed
     * port: no socket could be had, or the OS was to choose the port.
     */
    class LoopbackUnavailable(cause: Throwable? = null) :
        ProviderException("Cannot open a listener for the login redirect", cause)

    /**
     * A CLIProxyAPI server could not get this account's answer from the provider, or the provider
     * refused the server's sign-in. [sentence] is one of the app's own and is stored as it is.
     */
    class CliProxyFailed(val sentence: String) : ProviderException(sentence)

    /** A sign-in would need the external id of another account, and nothing tells the two apart. */
    class AmbiguousAccount : ProviderException("no free account id for this sign-in")

    /** [statusCode] is set when the surprise was an HTTP status no other case covers (a 404, say). */
    class Unexpected(message: String, cause: Throwable? = null, val statusCode: Int? = null) :
        ProviderException(message, cause)
}
