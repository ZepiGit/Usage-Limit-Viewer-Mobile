package com.usagelimits.feature

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertWidthIsAtLeast
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.unit.dp
import com.usagelimits.core.settings.OverviewLayout
import com.usagelimits.ui.theme.LocalMotionEnabled
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.test.onNodeWithText
import com.usagelimits.core.database.AccountUsage
import com.usagelimits.core.model.ConnectionStatus
import com.usagelimits.core.model.PercentDisplay
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.Severity
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.model.UsageSnapshot
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WindowCategory
import com.usagelimits.core.settings.AppSettings
import com.usagelimits.feature.overview.OverviewScreen
import com.usagelimits.ui.theme.UsageLimitsTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * The Overview list in its automatic order (ADR 0004), on the screen a person sees.
 *
 * The vector file proves the rule; this proves the screen uses it, follows a new reading and a
 * reset that falls due on its own clock, and lets the person switch to a stored order.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "w393dp-h2400dp-xhdpi")
class OverviewOrderingTest {

    @get:Rule
    val compose = createComposeRule()

    private val now = 1_789_000_000_000L

    @Test
    fun `exhausted outranks stale and error, which come last`() {
        val order = Severity.entries.sortedBy { it.urgency }
        assertEquals(Severity.EXHAUSTED, order.first())
        assertTrue(
            "stale and error must rank after every live severity",
            order.indexOf(Severity.STALE) > order.indexOf(Severity.HEALTHY) &&
                order.indexOf(Severity.ERROR) > order.indexOf(Severity.HEALTHY),
        )
        // The property the bug violated, stated directly.
        assertTrue(Severity.EXHAUSTED.urgency < Severity.STALE.urgency)
        assertTrue(Severity.EXHAUSTED.urgency < Severity.ERROR.urgency)
    }

    private fun account(id: String, createdAt: Long = now) = ProviderAccount(
        localId = id,
        provider = ProviderId.CODEX,
        externalAccountId = "ext-$id",
        email = "$id@example.invalid",
        displayName = id,
        plan = null,
        credentialReference = "codex_$id",
        createdAt = createdAt,
        lastSuccessfulSync = now,
    )

    private fun usage(id: String, vararg windows: UsageWindow, connection: ConnectionStatus = ConnectionStatus.CONNECTED,
        createdAt: Long = now) = AccountUsage(
        account(id, createdAt),
        UsageSnapshot(accountId = id, fetchedAt = now, status = SnapshotStatus.OK, windows = windows.toList(),
            connectionStatus = connection),
    )

    private fun window(id: String, left: Double, resetAt: Long = now + 3_600_000) = UsageWindow(
        id = id, label = id, category = WindowCategory.WEEKLY, usedPercent = 100.0 - left,
        periodSeconds = 604_800, resetAt = resetAt, exhausted = left <= 0.0,
    )

    private var state by mutableStateOf(UsageUiState())
    private var clock by mutableLongStateOf(now)

    private val saved = mutableListOf<List<String>>()
    private var automatic = 0
    private var synced = 0
    private var opened = 0

    private fun showOverview() {
        var filter by mutableStateOf(com.usagelimits.feature.overview.OverviewFilter.ALL)
        compose.setContent {
            UsageLimitsTheme {
                CompositionLocalProvider(LocalMotionEnabled provides false) {
                    OverviewScreen(state = state, nowMs = clock, onRefresh = {}, onAccountClick = { opened++ },
                        onAddAccount = {}, onPercentDisplayChange = {}, filter = filter, onFilterChange = { filter = it },
                        onReorder = { saved.add(it) },
                        onAutomaticOrder = { automatic++ }, onSyncCliProxy = { synced++ })
                }
            }
        }
        compose.waitForIdle()
    }

    /** Masked e-mails of the account cards, top to bottom. */
    private fun shownOrder(vararg ids: String): List<String> = ids.sortedBy { id ->
        compose.onNodeWithText("${id.first()}***@example.invalid", substring = true)
            .fetchSemanticsNode().boundsInRoot.top
    }

    @Test
    fun `the screen ranks the stored order and follows a new reading`() {
        // Stored order (the repository's) puts the roomiest account first; the screen does not.
        state = UsageUiState(listOf(
            usage("alpha", window("weekly", 80.0)),
            usage("bravo", window("weekly", 30.0)),
            usage("charlie", window("weekly", 55.0), connection = ConnectionStatus.RECONNECT_REQUIRED),
        ), AppSettings())
        showOverview()
        assertEquals(listOf("charlie", "bravo", "alpha"), shownOrder("alpha", "bravo", "charlie"))

        compose.runOnIdle {
            state = state.copy(accounts = state.accounts.map {
                if (it.account.localId == "alpha") usage("alpha", window("weekly", 10.0)) else it
            })
        }
        compose.waitForIdle()
        assertEquals("a tighter reading moves alpha ahead of bravo", listOf("charlie", "alpha", "bravo"),
            shownOrder("alpha", "bravo", "charlie"))
    }

    @Test
    fun `a reset falling due reorders the screen on its own clock, with no new reading`() {
        state = UsageUiState(listOf(
            usage("alpha", window("5h", 5.0, resetAt = now + 60_000), window("weekly", 70.0)),
            usage("bravo", window("weekly", 40.0)),
        ), AppSettings())
        showOverview()
        assertEquals(listOf("alpha", "bravo"), shownOrder("alpha", "bravo"))

        compose.runOnIdle { clock = now + 60_000 }
        compose.waitForIdle()
        assertEquals("alpha's tight window has reset; its open weekly window ranks it", listOf("bravo", "alpha"),
            shownOrder("alpha", "bravo"))
    }

    @Test
    fun `the display mode does not change the order`() {
        val accounts = listOf(usage("alpha", window("weekly", 60.0)), usage("bravo", window("weekly", 20.0)))
        for (mode in PercentDisplay.entries) {
            assertEquals(mode.name, listOf("bravo", "alpha"),
                UsageUiState(accounts, AppSettings(percentDisplay = mode)).overviewAccountsAt(now).map { it.account.localId })
        }
    }

    private fun start(layout: OverviewLayout = OverviewLayout.LIST, manual: Boolean = false) {
        state = UsageUiState(listOf(usage("alpha", window("week", 60.0)), usage("bravo", window("week", 20.0)),
            usage("charlie", window("week", 40.0))), AppSettings(overviewLayout = layout, accountsManuallyOrdered = manual))
        showOverview()
        compose.onNodeWithText("Automatic order").assertDoesNotExist()
        compose.onNodeWithText("Reorder").performClick()
        compose.onNodeWithText("Needs attention").assertDoesNotExist()
    }

    private fun handle(id: String) = compose.onNodeWithContentDescription("Move OpenAI Codex ${id.first()}***@example.invalid")

    private fun step(id: String, action: String) {
        val move = handle(id).fetchSemanticsNode().config[SemanticsActions.CustomActions].single { it.label == action }
        compose.runOnIdle { assertTrue(move.action()) }
    }

    @Test fun `arranging accounts with the same masked address keeps their dial numbers after a move`() {
        fun claude(id: String, createdAt: Long) = usage(id).copy(
            account = account(id, createdAt).copy(provider = ProviderId.CLAUDE),
        )
        state = UsageUiState(listOf(claude("ada", now), claude("amy", now - 1)), AppSettings(accountsManuallyOrdered = true))
        showOverview()
        compose.onNodeWithText("Reorder").performClick()
        fun numberedHandle(number: Int) = compose.onNodeWithContentDescription("Move Claude Account $number")
        fun checkOrder(first: Int, second: Int) {
            fun labelTop(number: Int) = compose.onNodeWithText("Account $number").assertIsDisplayed().fetchSemanticsNode().boundsInRoot.top
            fun handleTop(number: Int) = numberedHandle(number).assertIsDisplayed().fetchSemanticsNode().boundsInRoot.top
            assertTrue(labelTop(first) < labelTop(second))
            assertTrue(handleTop(first) < handleTop(second))
        }
        checkOrder(2, 1)
        val move = numberedHandle(1).fetchSemanticsNode().config[SemanticsActions.CustomActions].single { it.label == "Move up" }
        compose.runOnIdle { assertTrue(move.action()) }
        assertEquals(listOf("amy", "ada"), saved.single())
        checkOrder(1, 2)
    }

    private fun arrangeKeys(first: String, second: String) {
        fun key(id: String, label: String) = usage(id).copy(
            account = account(id).copy(provider = ProviderId.ZAI, email = null, displayName = label),
        )
        state = UsageUiState(listOf(key("alpha", first), key("bravo", second)))
        showOverview()
        compose.onNodeWithText("Reorder").performClick()
    }

    @Test fun `arranging API keys keeps distinct List labels on the rows and handles`() {
        arrangeKeys("Personal", "Work")
        for (label in listOf("Personal", "Work")) {
            compose.onNodeWithText(label).assertIsDisplayed()
            compose.onNodeWithContentDescription("Move Z.ai GLM $label").assertIsDisplayed()
        }
    }

    @Test fun `arranging API keys with the same label uses dial numbers on the rows and handles`() {
        arrangeKeys("Work", "Work")
        for (number in 1..2) {
            compose.onNodeWithText("Account $number").assertIsDisplayed()
            compose.onNodeWithContentDescription("Move Z.ai GLM Account $number").assertIsDisplayed()
        }
    }

    @Test fun `arranging a provider-only account shows and speaks its name once`() {
        val synced = usage("synced").copy(account = account("synced").copy(
            provider = ProviderId.CLAUDE, email = null, displayName = "Claude", attributes = mapOf("source" to "cliproxy"),
        ))
        state = UsageUiState(listOf(synced, usage("ada")))
        showOverview()
        compose.onNodeWithText("Reorder").performClick()
        compose.onNodeWithContentDescription("Move Claude").assertIsDisplayed()
        compose.onNodeWithText("Claude").assertIsDisplayed()
        handle("ada").assertIsDisplayed()
    }

    @Test fun `the first drag starts ranked and saves the changed order on release before Done`() {
        start()
        assertEquals(listOf("bravo", "charlie", "alpha"), shownOrder("alpha", "bravo", "charlie"))
        val handle = handle("bravo").assertIsDisplayed().assertWidthIsAtLeast(48.dp)
        val distance = handle("charlie").fetchSemanticsNode().boundsInRoot.center.y -
            handle.fetchSemanticsNode().boundsInRoot.center.y
        handle.performTouchInput { down(center); moveBy(Offset(0f, distance / 3)) }
        compose.waitForIdle()
        handle.performTouchInput { repeat(6) { moveBy(Offset(0f, distance / 8)) } }
        compose.waitForIdle()
        assertTrue("crossing is not a drop", saved.isEmpty())
        handle.performTouchInput { up() }
        compose.waitForIdle()
        val moved = listOf("charlie", "bravo", "alpha")
        assertEquals(listOf(moved), saved)
        assertEquals(moved, shownOrder("alpha", "bravo", "charlie"))
        compose.onNodeWithText("Done").performClick()
        assertEquals("the old ranking must not flash before the write arrives", moved, shownOrder("alpha", "bravo", "charlie"))
        assertEquals(1, saved.size)
    }

    @Test fun `Dials uses the same accessible list and Done without moving does not save`() {
        start(OverviewLayout.DIALS)
        handle("bravo").assertIsDisplayed().assertWidthIsAtLeast(48.dp)
        compose.onNodeWithText("b***@example.invalid").performTouchInput { down(center); up() }
        compose.onNodeWithText("Done").performClick()
        handle("bravo").assertDoesNotExist()
        assertTrue(saved.isEmpty())
        assertEquals(0, opened)
    }

    @Test fun `screen reader moves both ways and a failed latest drop restores the stored order`() {
        start(manual = true)
        step("bravo", "Move up")
        step("alpha", "Move down")
        assertEquals(listOf(listOf("bravo", "alpha", "charlie"), listOf("bravo", "charlie", "alpha")), saved)
        assertEquals(saved.last(), shownOrder("alpha", "bravo", "charlie"))
        compose.runOnIdle { state = state.copy(orderFailure = 1, message = "Could not save account order. Try again.") }
        assertEquals(listOf("alpha", "bravo", "charlie"), shownOrder("alpha", "bravo", "charlie"))
    }

    @Test fun `automatic order clears the draft immediately and leaves the stored list alone`() {
        start(manual = true)
        step("bravo", "Move up")
        compose.onNodeWithText("Automatic order").performClick()
        assertEquals(1, automatic)
        assertEquals(listOf("bravo", "charlie", "alpha"), shownOrder("alpha", "bravo", "charlie"))
        assertEquals(1, saved.size)
    }

    @Test fun `a sync during a drag cannot lose a new account or bring back a removed one`() {
        start()
        val handle = handle("bravo")
        val distance = handle("charlie").fetchSemanticsNode().boundsInRoot.center.y -
            handle.fetchSemanticsNode().boundsInRoot.center.y
        handle.performTouchInput { down(center); moveBy(Offset(0f, distance / 3)) }
        compose.waitForIdle()
        handle.performTouchInput { repeat(6) { moveBy(Offset(0f, distance / 8)) } }
        compose.runOnIdle {
            state = state.copy(accounts = state.accounts.drop(1) + usage("delta", window("week", 1.0)))
        }
        handle.performTouchInput { up() }
        compose.waitForIdle()
        assertEquals(listOf("charlie", "bravo", "delta"), saved.single())
        handle("alpha").assertDoesNotExist()
        assertEquals(saved.single(), shownOrder("bravo", "charlie", "delta"))
        compose.runOnIdle { state = state.copy(accounts = state.accounts.take(1)) }
        compose.onNodeWithText("Done").assertDoesNotExist()
        compose.onNodeWithText("Reorder").assertDoesNotExist()
    }

    @Test fun `a hidden account returning during a pending move fills its stored slot`() {
        start(manual = true)
        step("bravo", "Move up")
        compose.runOnIdle {
            state = state.copy(accounts = listOf(state.accounts[0], usage("delta"), state.accounts[1], state.accounts[2]))
        }
        val expected = listOf("bravo", "delta", "alpha", "charlie")
        assertEquals(expected, shownOrder("alpha", "bravo", "charlie", "delta"))
        compose.onNodeWithText("Done").performClick()
        assertEquals(expected, shownOrder("alpha", "bravo", "charlie", "delta"))
    }

    @Test fun `a manual list ignores automatic changes and filters without reranking`() {
        val reconnect = ConnectionStatus.RECONNECT_REQUIRED
        state = UsageUiState(listOf(usage("alpha", window("week", 60.0, now + 60_000)),
            usage("bravo", window("week", 45.0)), usage("charlie", window("week", 40.0))),
            AppSettings(accountsManuallyOrdered = true))
        showOverview()
        compose.runOnIdle {
            clock = now + 60_000
            state = state.copy(accounts = listOf(state.accounts.first(),
                usage("bravo", window("week", 45.0), connection = reconnect),
                usage("charlie", window("week", 0.0), connection = reconnect)))
        }
        assertEquals(listOf("alpha", "bravo", "charlie"), shownOrder("alpha", "bravo", "charlie"))
        compose.onNodeWithText("Needs attention").performClick()
        compose.onNodeWithText("a***@example.invalid", substring = true).assertDoesNotExist()
        assertEquals(listOf("bravo", "charlie"), shownOrder("bravo", "charlie"))
        compose.onNodeWithText("Reorder").performClick()
        assertEquals(listOf("alpha", "bravo", "charlie"), shownOrder("alpha", "bravo", "charlie"))
        compose.onNodeWithText("Done").performClick()
        assertEquals(listOf("alpha", "bravo", "charlie"), shownOrder("alpha", "bravo", "charlie"))
    }

    @Test fun `sync is offered in List Dials and empty Overview but never while loading`() {
        state = UsageUiState(loaded = false)
        showOverview()
        compose.onNodeWithText("Sync CLIProxyAPI").assertDoesNotExist()
        for (next in listOf(UsageUiState(), UsageUiState(listOf(usage("alpha"))),
            UsageUiState(listOf(usage("alpha")), AppSettings(overviewLayout = OverviewLayout.DIALS)))) {
            compose.runOnIdle { state = next }
            compose.onNodeWithText("Sync CLIProxyAPI").assertIsDisplayed().performClick()
        }
        assertEquals(3, synced)
    }

    @Test
    fun `a never-successful failure cannot advance screen freshness`() {
        val failed = usage("A").let {
            it.copy(snapshot = it.snapshot!!.copy(status = SnapshotStatus.FAILED), account = it.account.copy(lastSuccessfulSync = null))
        }
        assertNull(UsageUiState(accounts = listOf(failed)).lastUpdated)
    }
}
