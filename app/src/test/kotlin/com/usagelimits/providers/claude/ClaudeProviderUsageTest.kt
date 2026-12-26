package com.usagelimits.providers.claude

import com.usagelimits.core.auth.OAuthCredentials
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.providers.RecordedRequest
import com.usagelimits.providers.scriptedHttp
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.time.Instant

/**
 * The profile and quota reads `docs/providers/claude.md` describes: bearer authorization and
 * `anthropic-beta: oauth-2025-04-20` on both, and a read whose measurement cannot be used kept
 * as a partial update with its warning. Synthetic responses only.
 */
class ClaudeProviderUsageTest {
    private val now = Instant.parse("2026-09-09T12:00:00Z").toEpochMilli()
    private val account = ProviderAccount("local", ProviderId.CLAUDE, "synthetic", null, null, null, "synthetic", 0L, null)
    private val credentials = OAuthCredentials(accessToken = "token-synthetic", refreshToken = null, idToken = null, expiresAt = null)

    private fun assertReadHeaders(request: RecordedRequest) {
        assertEquals("Bearer token-synthetic", request.request.header("Authorization"))
        assertEquals("oauth-2025-04-20", request.request.header("anthropic-beta"))
    }

    @Test fun `an unusable measurement keeps the other windows as a partial update with its warning`() = runBlocking {
        val seen = mutableListOf<RecordedRequest>()
        val result = ClaudeProvider(
            scriptedHttp(200 to """{"five_hour":{"utilization":-1},"seven_day":{"utilization":63}}""", seen = seen),
            nowMs = { now },
        ).fetchUsage(account, credentials)

        assertEquals("https://api.anthropic.com/api/oauth/usage", seen.single().request.url.toString())
        assertReadHeaders(seen.single())
        assertEquals(SnapshotStatus.PARTIAL, result.status)
        assertEquals("Some quota values could not be read; available usage is shown.", result.errorMessage)
        val windows = result.windows.associateBy { it.id }
        // -1 % consumed is no measurement: the window stays, its figure unknown.
        assertNull(windows.getValue("five-hour").remainingPercent)
        assertEquals(37.0, windows.getValue("seven-day").remainingPercent!!, 0.0)
    }

    @Test fun `a readable usage response is a clean read`() = runBlocking {
        val result = ClaudeProvider(
            scriptedHttp(200 to """{"five_hour":{"utilization":0},"seven_day":{"utilization":63}}"""),
            nowMs = { now },
        ).fetchUsage(account, credentials)

        assertEquals(SnapshotStatus.OK, result.status)
        assertNull(result.errorMessage)
    }

    @Test fun `the profile names the account by uuid and reads the plan`() = runBlocking {
        val seen = mutableListOf<RecordedRequest>()
        val profile = ClaudeProvider(scriptedHttp(200 to """{"account":{"uuid":"uuid-synthetic",
            "email":"someone@example.com","display_name":"Synthetic","has_claude_pro":true},
            "organization":{"uuid":"org-synthetic"}}""", seen = seen))
            .fetchProfile(credentials)

        assertEquals("https://api.anthropic.com/api/oauth/profile", seen.single().request.url.toString())
        assertReadHeaders(seen.single())
        assertEquals("uuid-synthetic", profile.externalAccountId)
        assertEquals("someone@example.com", profile.email)
        assertEquals("Synthetic", profile.displayName)
        assertEquals("Pro", profile.plan)
        assertEquals(mapOf("workspace" to "org-synthetic"), profile.attributes)
    }

    @Test fun `a profile without a uuid is named by its email`() = runBlocking {
        val profile = ClaudeProvider(scriptedHttp(200 to """{"account":{"email":"someone@example.com"}}"""))
            .fetchProfile(credentials)

        assertEquals("someone@example.com", profile.externalAccountId)
    }
}
