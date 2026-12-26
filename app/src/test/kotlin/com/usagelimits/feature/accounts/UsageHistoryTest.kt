package com.usagelimits.feature.accounts

import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.model.UsageSample
import com.usagelimits.core.model.UsageSnapshot
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WindowCategory
import com.usagelimits.ui.theme.UsageLimitsTheme
import java.time.LocalDate
import java.time.ZoneId
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "en-rGB-w393dp-h1200dp")
class UsageHistoryTest {
    @get:Rule val compose = createComposeRule()

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun expiredForecastDoesNotReplaceTheChartWhileNewTotalsAreCalculated() {
        val step = 10 * 60_000L
        val noon = LocalDate.of(2026, 12, 1).atTime(12, 0).atZone(ZoneId.systemDefault()).toInstant().toEpochMilli()
        val now = mutableLongStateOf(noon)
        val reset = noon + 12 * step
        val window = UsageWindow("w", "Quota", WindowCategory.OTHER, 80.0, null, reset, false)
        val snapshot = UsageSnapshot("a", noon, SnapshotStatus.OK, listOf(window))
        val samples = listOf(40.0, 60.0, 80.0, 95.0).mapIndexed { i, used ->
            UsageSample("w", noon + (i - 2) * step, reset, used)
        }
        val worker = StandardTestDispatcher()
        compose.setContent {
            UsageLimitsTheme { HistoryChart(snapshot, now.longValue, false, { samples }, worker) }
        }
        fun today(points: Int) = compose.onNodeWithContentDescription("Quota · Today, percentage points: $points")
        compose.runOnIdle { worker.scheduler.runCurrent() }
        today(40).assertIsDisplayed()
        compose.onNodeWithText("At your recent pace, you may reach this limit in 10m.").assertIsDisplayed()

        compose.runOnIdle { now.longValue += step }
        today(40).assertIsDisplayed()
        compose.onNodeWithText("No reliable forecast before the next reset.").assertIsDisplayed()
        compose.runOnIdle { worker.scheduler.runCurrent() }
        today(55).assertIsDisplayed()
        today(40).assertDoesNotExist()
    }
}
