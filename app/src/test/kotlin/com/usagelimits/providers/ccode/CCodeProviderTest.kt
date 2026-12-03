package com.usagelimits.providers.ccode

import com.usagelimits.core.auth.OAuthCredentials
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.UsageScope
import com.usagelimits.core.model.WindowCategory
import com.usagelimits.providers.LoginChallenge
import com.usagelimits.providers.RecordedRequest
import com.usagelimits.providers.keyIdentity
import com.usagelimits.providers.scriptedHttp
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * CCode's key is proved against the limits route with only the bearer key, the plan is read
 * from the key route, and the three windows carry the app's horizon labels.
 *
 * The payload mapping itself is pinned in `shared/test-vectors/provider-payload-mapping.json`
 * (`ProviderPayloadMappingVectorsTest`); these tests cover what the vectors do not: the
 * request shape and the stored window metadata.
 */
class CCodeProviderTest {

    private val limits = """{"plan":"topup","windows":{
        "five_hour": {"used": 3.5, "limit": 14, "remaining": 10.5, "percent": 25, "resets_at": "2026-12-03T16:00:00Z"},
        "weekly":    {"used": 35,  "limit": 35, "remaining": 0,   "percent": 50, "resets_at": "2026-12-07T00:00:00Z"},
        "monthly":   {"used": 7,   "limit": 70, "remaining": 63,  "percent": 10, "resets_at": "2026-12-30T00:00:00Z"}}}"""

    private val key = """{"id":"key-id","prefix":"sk-lg-synthetic","plan":"pro"}"""

    /** The usage account's key; the fixtures are synthetic and nothing leaves the process. */
    private val ccodeCredentials = OAuthCredentials("ccode-test", null, null, null)

    private fun ccodeAccount() = ProviderAccount(
        localId = "ccode-test",
        provider = ProviderId.CCODE,
        externalAccountId = "key-ccode-test",
        email = null,
        displayName = null,
        plan = null,
        credentialReference = "ccode-test",
        createdAt = 0L,
        lastSuccessfulSync = null,
    )

    @Test
    fun `the key is proved against the limits route with only the bearer key, and the plan is read from the key route`() = runBlocking {
        val seen = mutableListOf<RecordedRequest>()
        val subject = CCodeProvider(scriptedHttp(200 to limits, 200 to key, seen = seen))

        val challenge = subject.beginLogin() as LoginChallenge.ApiKey
        assertEquals("https://app.ccode.si/keys", challenge.consoleUrl)
        assertNull(challenge.region)

        val credentials = subject.completeLogin(challenge, " sk-lg-synthetic ")
        assertEquals("https://api.ccode.si/v1/limits", seen.single().request.url.toString())

        val profile = subject.fetchProfile(credentials)

        assertEquals(
            listOf("https://api.ccode.si/v1/limits", "https://api.ccode.si/v1/key"),
            seen.map { it.request.url.toString() },
        )
        for (recorded in seen) {
            val request = recorded.request
            assertEquals("GET", request.method)
            assertEquals("Bearer sk-lg-synthetic", request.header("Authorization"))
            assertEquals("application/json", request.header("Accept"))
            assertNull(request.header("x-api-key"))
            // The interceptor sees what the provider set, before OkHttp adds its normal headers.
            assertNull(request.header("User-Agent"))
        }
        assertEquals("sk-lg-synthetic", credentials.accessToken)
        assertTrue(credentials.providerData.isEmpty())

        assertEquals(keyIdentity("sk-lg-synthetic"), profile.externalAccountId)
        assertNull(profile.email)
        assertNull(profile.displayName)
        assertEquals("Pro", profile.plan)
    }

    @Test
    fun `a refused plan read still allows adding the key and reading its limits`() = runBlocking {
        val seen = mutableListOf<RecordedRequest>()
        val subject = CCodeProvider(scriptedHttp(200 to limits, 403 to "{}", 200 to limits, seen = seen))
        val credentials = subject.completeLogin(subject.beginLogin(), "ccode-test")

        val profile = subject.fetchProfile(credentials)
        assertEquals("https://api.ccode.si/v1/key", seen.last().request.url.toString())
        assertEquals(keyIdentity("ccode-test"), profile.externalAccountId)
        assertNull(profile.plan)

        val windows = subject.fetchUsage(ccodeAccount(), credentials).windows
        assertEquals(listOf(25.0, 100.0, 10.0), windows.map { it.usedPercent })
    }

    @Test
    fun `the three windows carry the app's horizon labels, durations and exhaustion`() = runBlocking {
        val seen = mutableListOf<RecordedRequest>()
        val subject = CCodeProvider(scriptedHttp(200 to limits, seen = seen))

        val windows = subject.fetchUsage(ccodeAccount(), ccodeCredentials).windows

        assertEquals("https://api.ccode.si/v1/limits", seen.single().request.url.toString())
        assertEquals(listOf("5h limit", "Weekly", "Monthly"), windows.map { it.label })
        assertEquals(
            listOf(WindowCategory.FIVE_HOUR, WindowCategory.WEEKLY, WindowCategory.MONTHLY),
            windows.map { it.category },
        )
        assertEquals(listOf(18_000L, 604_800L, 2_592_000L), windows.map { it.periodSeconds })
        assertEquals(listOf(false, true, false), windows.map { it.exhausted })
        assertEquals(listOf(UsageScope.GLOBAL, UsageScope.GLOBAL, UsageScope.GLOBAL), windows.map { it.scope })
    }
}
