package com.usagelimits.feature.resets

import androidx.activity.ComponentActivity
import android.provider.Settings
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.test.platform.app.InstrumentationRegistry
import com.usagelimits.core.database.AccountUsage
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.model.UsageSnapshot
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WindowCategory
import com.usagelimits.core.settings.AppSettings
import com.usagelimits.feature.UsageUiState
import com.usagelimits.ui.theme.UsageLimitsTheme
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.time.Instant
import java.time.ZoneId

/**
 * The Resets tab follows a zone change while it stays on screen.
 *
 * The zone is passed in, as the shell passes its clock's zone, and changed without recreating the
 * screen or touching the JVM's default zone. The instant stays the same, so only the zone can
 * move the clock time and the day heading.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ResetsZoneChangeTest {

    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    // 20:00 in UTC on 10 January; the reset is 5h 30m later, 01:30 on 11 January in UTC and
    // 10:30 on 11 January in Tokyo (UTC+9), where it is already 05:00 on the 11th.
    private val now = Instant.parse("2025-01-10T20:00:00Z").toEpochMilli()
    private val resetAt = Instant.parse("2025-01-11T01:30:00Z").toEpochMilli()

    private val state = UsageUiState(
        accounts = listOf(
            AccountUsage(
                account = ProviderAccount(
                    localId = "a",
                    provider = ProviderId.CODEX,
                    externalAccountId = "ext-a",
                    email = "someone@example.com",
                    displayName = null,
                    plan = "Plus",
                    credentialReference = "ref-a",
                    createdAt = 0L,
                    lastSuccessfulSync = now,
                ),
                snapshot = UsageSnapshot(
                    accountId = "a",
                    fetchedAt = now,
                    status = SnapshotStatus.OK,
                    windows = listOf(UsageWindow("5h", "5h limit", WindowCategory.FIVE_HOUR, 40.0, 18_000, resetAt, exhausted = false)),
                ),
            ),
        ),
        settings = AppSettings(),
    )

    private fun shown(text: String): Boolean = compose.onAllNodesWithText(text).fetchSemanticsNodes().isNotEmpty()

    private fun clockSetting(value: String) {
        val resolver = InstrumentationRegistry.getInstrumentation().targetContext.contentResolver
        Settings.System.putString(resolver, Settings.System.TIME_12_24, value)
    }

    @Test
    fun `a 12-hour phone clock shows the reset time with a day period`() {
        clockSetting("12")
        compose.setContent { UsageLimitsTheme { ResetsScreen(state = state, nowMs = now, zone = ZoneId.of("UTC")) } }
        compose.waitForIdle()
        assertEquals("no zero-padded 24-hour time", false, shown("01:30"))
        val twelveHour = compose.onAllNodesWithText("1:30", substring = true).fetchSemanticsNodes().isNotEmpty()
        assertEquals("1:30 with AM", true, twelveHour)
    }

    @Test
    fun `a zone change moves the reset time and its day while the screen stays`() {
        clockSetting("24")
        var zone by mutableStateOf(ZoneId.of("UTC"))
        compose.setContent { UsageLimitsTheme { ResetsScreen(state = state, nowMs = now, zone = zone) } }
        compose.waitForIdle()
        assertEquals("01:30 in UTC", true, shown("01:30"))
        assertEquals("tomorrow in UTC", true, shown("Tomorrow"))

        zone = ZoneId.of("Asia/Tokyo")
        compose.waitForIdle()

        assertEquals("the row shows Tokyo's 10:30", true, shown("10:30"))
        assertEquals("UTC's 01:30 is gone", false, shown("01:30"))
        assertEquals("in Tokyo the reset is today", true, shown("Today"))
        assertEquals("no heading keeps UTC's tomorrow", false, shown("Tomorrow"))
    }
}
