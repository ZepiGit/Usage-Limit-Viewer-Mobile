package com.usagelimits.feature.overview

import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.hasScrollToNodeAction
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performScrollToKey
import androidx.compose.ui.test.junit4.v2.createComposeRule
import com.usagelimits.core.database.AccountUsage
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.model.UsageSnapshot
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WindowCategory
import com.usagelimits.core.settings.AppSettings
import com.usagelimits.core.settings.SyncDiagnostics
import com.usagelimits.feature.UsageUiState
import com.usagelimits.ui.theme.LocalMotionEnabled
import com.usagelimits.ui.theme.UsageLimitsTheme
import java.time.ZoneOffset
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "en-rGB-w393dp-h900dp")
class OverviewWorkTest {
    @get:Rule val compose = createComposeRule()

    private val start = 1_757_000_000_000L
    private val now = mutableLongStateOf(start)
    private val state = mutableStateOf(UsageUiState(
        settings = AppSettings(accountsManuallyOrdered = true),
        accounts = List(21) { i ->
            val id = "account-$i"
            AccountUsage(
                ProviderAccount(id, ProviderId.CODEX, id, null, id, null, id, start, start),
                UsageSnapshot(id, start, SnapshotStatus.OK, List(3) { j ->
                    UsageWindow("w$j", "Limit $j", WindowCategory.WEEKLY, 40.0 - j, 604_800,
                        start + if (i == 0 && j == 2) 60_000L else 3_600_000L, false, group = "Pool $j")
                }),
            )
        },
    ))
    private val counts = IntArray(OverviewWork.entries.size)
    private val count: (OverviewWork) -> Unit = { counts[it.ordinal]++ }
    private operator fun get(work: OverviewWork) = counts[work.ordinal]

    private fun show() {
        compose.setContent {
            UsageLimitsTheme {
                CompositionLocalProvider(LocalMotionEnabled provides false, LocalOverviewWork provides count) {
                    OverviewScreen(state.value, now.longValue, {}, {}, {}, {}, zone = ZoneOffset.UTC)
                }
            }
        }
        compose.waitForIdle()
        assertEquals(63, this[OverviewWork.WINDOW])
        assertEquals(21, this[OverviewWork.GROUP])
        assertEquals(1, this[OverviewWork.GRID_FIT])
        // All three pools use the weekly label in two weights, six figures and two reset stamps.
        assertEquals(10, this[OverviewWork.WIDTH])
        assertTrue(this[OverviewWork.ROW] in 1 until 21)
        counts.fill(0)
    }

    @Config(qualifiers = "de-w320dp-h800dp")
    @Test fun scrollingGroupedAccountsDoesNotMeasureColumnsOrRegroupEnteringRows() {
        show()
        val scroll = compose.onNode(hasScrollToNodeAction())
        for (index in listOf(10, 20, 0)) {
            scroll.performScrollToKey("usage-account-$index")
            compose.onNodeWithText("account-$index", useUnmergedTree = true).assertExists()
        }
        assertTrue("new rows actually entered", this[OverviewWork.ROW] >= 3)
        assertEquals(0, this[OverviewWork.WINDOW])
        assertEquals(0, this[OverviewWork.GROUP])
        assertEquals(0, this[OverviewWork.GRID_FIT])
        assertEquals(0, this[OverviewWork.WIDTH])
    }

    @Test fun transientChangesAndAnOrdinaryTickLeaveTheGridAlone() {
        show()
        fun change(update: () -> Unit) {
            compose.runOnIdle(update)
            compose.waitForIdle()
            assertEquals(0, this[OverviewWork.WINDOW])
            assertEquals(0, this[OverviewWork.WIDTH])
            assertEquals(0, this[OverviewWork.ROW])
        }
        change { state.value = state.value.copy(isRefreshing = true) }
        change { state.value = state.value.copy(message = "Update") }
        change { state.value = state.value.copy(diagnostics = SyncDiagnostics(lastSyncAttemptAt = start)) }
        change { state.value = state.value.copy(pendingPins = mapOf("account-0" to true)) }
        change { state.value = state.value.copy(isRefreshing = false) }
        change { now.longValue += 30_000L }

        compose.runOnIdle { now.longValue += 30_000L }
        compose.onNodeWithText("Reset due", useUnmergedTree = true).assertExists()
        assertEquals(3, this[OverviewWork.WINDOW])
        assertEquals(1, this[OverviewWork.WIDTH])
        compose.runOnIdle { now.longValue = start }
        compose.onNodeWithText("Reset due", useUnmergedTree = true).assertDoesNotExist()
        assertEquals(6, this[OverviewWork.WINDOW])
        assertEquals(1, this[OverviewWork.WIDTH])
    }

    @Test fun oneChangedReadingReusesTheOtherTwentyEvenAfterTheDatabaseRecreatesThem() {
        show()
        compose.runOnIdle {
            state.value = state.value.copy(accounts = state.value.accounts.mapIndexed { index, usage ->
                val snapshot = checkNotNull(usage.snapshot)
                usage.copy(snapshot = snapshot.copy(windows = snapshot.windows.mapIndexed { j, w ->
                    if (index == 0 && j == 0) w.copy(usedPercent = 47.0) else w.copy()
                }))
            })
        }
        compose.onNodeWithText("53%", useUnmergedTree = true).assertExists()
        assertEquals(3, this[OverviewWork.WINDOW])
        assertEquals(2, this[OverviewWork.WIDTH])
        assertEquals(1, this[OverviewWork.ROW])
    }
}
