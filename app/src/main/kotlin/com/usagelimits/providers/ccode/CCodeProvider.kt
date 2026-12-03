package com.usagelimits.providers.ccode

import com.usagelimits.core.auth.OAuthCredentials
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.ProviderRegion
import com.usagelimits.core.network.HttpClient
import com.usagelimits.core.network.JsonSupport
import com.usagelimits.core.network.ProviderEndpoints.CCode
import com.usagelimits.core.network.ProviderException
import com.usagelimits.providers.KeyLoginCapable
import com.usagelimits.providers.LoginChallenge
import com.usagelimits.providers.ProviderProfile
import com.usagelimits.providers.UsageProvider
import com.usagelimits.providers.UsageResult
import com.usagelimits.providers.keyIdentity
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.serialization.json.JsonObject

/**
 * CCode, reached with an API key the user pasted. No regions, no refresh grant; the responses
 * name no user, so the account is filed under a digest of the key. See docs/providers/ccode.md.
 *
 * The Free-plan fixture came from a client that identified itself as the CCode app with
 * `User-Agent: Bun/…`. We deliberately do not copy it. When the key is added, its plan name
 * is read from `GET /v1/key` if available. Usage refreshes only read `GET /v1/limits`.
 */
class CCodeProvider(private val http: HttpClient) : UsageProvider, KeyLoginCapable {

    override val providerId = ProviderId.CCODE

    override val keyOnly = true

    override suspend fun beginLogin(): LoginChallenge = keyLoginChallenge()

    override fun keyLoginChallenge(region: ProviderRegion?) = LoginChallenge.ApiKey(
        consoleUrl = CCode.CONSOLE_URL,
        hint = "Create a key in your CCode account (app.ccode.si/keys) and paste it here. It is stored on " +
            "this device only, in the same encrypted store as every other account. Outside the CCode app, " +
            "CCode accepts only keys on a paid plan (Starter or Pro), so a Free-plan key may be refused.",
    )

    override suspend fun completeLogin(challenge: LoginChallenge, userInput: String?): OAuthCredentials {
        val key = userInput?.trim()
        if (key.isNullOrEmpty()) throw ProviderException.LoginCancelled("No key was entered")
        val credentials = OAuthCredentials(accessToken = key, refreshToken = null, idToken = null, expiresAt = null)
        // Proved here, before an account row exists: a key that cannot read usage is not an account.
        fetchWindows(credentials)
        return credentials
    }

    /** A key has no refresh grant. */
    override suspend fun refresh(credentials: OAuthCredentials): OAuthCredentials = credentials

    override suspend fun fetchProfile(credentials: OAuthCredentials): ProviderProfile = ProviderProfile(
        externalAccountId = keyIdentity(credentials.accessToken),
        email = null,
        displayName = null,
        // A key that can read limits can still be added without its plan name.
        plan = try {
            CCodeUsageParser.plan(get(CCode.KEY_ENDPOINT, credentials))
        } catch (e: CancellationException) {
            throw e
        } catch (_: ProviderException) {
            currentCoroutineContext().ensureActive()
            null
        },
    )

    override suspend fun fetchUsage(account: ProviderAccount, credentials: OAuthCredentials): UsageResult =
        UsageResult(windows = CCodeUsageParser.parse(fetchWindows(credentials)))

    private suspend fun fetchWindows(credentials: OAuthCredentials): JsonObject {
        val payload = get(CCode.LIMITS_ENDPOINT, credentials)
        // Missing windows must not read as an empty plan and erase the last good reading.
        return JsonSupport.obj(payload, "windows")
            ?: throw ProviderException.MalformedPayload("limits has no windows")
    }

    private suspend fun get(url: String, credentials: OAuthCredentials): JsonObject {
        val response = http.request(
            url = url,
            headers = mapOf(
                "Authorization" to "Bearer ${credentials.accessToken}",
                "Accept" to "application/json",
            ),
        )
        return JsonSupport.parseObject(response.body)
    }
}
