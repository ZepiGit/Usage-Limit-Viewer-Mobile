package com.usagelimits.feature

import android.content.Context
import androidx.annotation.StringRes
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.core.app.ApplicationProvider
import com.usagelimits.R
import com.usagelimits.core.cliproxy.CliProxyMessage
import com.usagelimits.core.database.AccountUsage
import com.usagelimits.core.model.ConnectionStatus
import com.usagelimits.core.model.PercentDisplay
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.model.UsageSnapshot
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WindowCategory
import com.usagelimits.core.settings.AppSettings
import com.usagelimits.core.settings.OverviewLayout
import com.usagelimits.feature.accounts.AccountDetailScreen
import com.usagelimits.feature.overview.OverviewScreen
import com.usagelimits.ui.theme.UsageLimitsTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** How an account that is read through CLIProxyAPI differs on Overview and in its detail. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "en-w393dp-h2400dp-xhdpi")
class SyncedAccountScreensTest {
    @get:Rule
    val compose = createComposeRule()

    private val now = 1_757_000_000_000L
    private val resources get() = ApplicationProvider.getApplicationContext<Context>().resources

    private fun usage(synced: Boolean = true, needsSignIn: Boolean = false) = AccountUsage(
        account = ProviderAccount(
            localId = "a", provider = ProviderId.CODEX, externalAccountId = "cliproxy:uuid-one",
            email = "ada@example.test", displayName = null, plan = "Plus", credentialReference = "cliproxy:none",
            createdAt = 0L, lastSuccessfulSync = now,
            attributes = if (synced) mapOf("source" to "cliproxy") else emptyMap(),
        ),
        snapshot = UsageSnapshot(
            accountId = "a", fetchedAt = now,
            status = if (needsSignIn) SnapshotStatus.FAILED else SnapshotStatus.OK,
            windows = listOf(UsageWindow("week", "Weekly", WindowCategory.WEEKLY, 40.0, 604_800, now + 3_600_000, false)),
            resetCreditCount = 1, applicableResetCreditCount = 1,
            errorMessage = if (needsSignIn) CliProxyMessage.SIGN_IN_REQUIRED.sentence else null,
            connectionStatus = if (needsSignIn) ConnectionStatus.RECONNECT_REQUIRED else ConnectionStatus.CONNECTED,
        ),
    )

    private fun detail(usage: AccountUsage, onOpenCliProxy: () -> Unit = {}, onRemove: () -> Unit = {}) {
        compose.setContent {
            UsageLimitsTheme {
                AccountDetailScreen(
                    usage = usage, nowMs = now, staleAfterMs = 3_600_000, percentDisplay = PercentDisplay.LEFT,
                    resetInFlight = false, supportsResetCredits = true, onRefresh = {}, onConsumeResetCredit = {},
                    onRemove = onRemove, notificationsEnabled = true, onNotificationsChange = {}, onOpenCliProxy = onOpenCliProxy,
                )
            }
        }
        compose.waitForIdle()
    }

    private fun overview(layout: OverviewLayout) {
        compose.setContent {
            UsageLimitsTheme {
                OverviewScreen(
                    state = UsageUiState(accounts = listOf(usage(needsSignIn = true)), settings = AppSettings(overviewLayout = layout)),
                    nowMs = now, onRefresh = {}, onAccountClick = {}, onAddAccount = {}, onPercentDisplayChange = {},
                )
            }
        }
        compose.waitForIdle()
    }

    private fun text(@StringRes id: Int, vararg args: Any) = resources.getString(id, *args)
    private fun shown(text: String, substring: Boolean = false) =
        compose.onAllNodesWithText(text, substring = substring, useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty()

    @Test
    fun `a synced account shows its credits but cannot spend one`() {
        detail(usage())
        assertTrue(shown("via CLIProxyAPI"))
        assertTrue("the count stays", shown("1 available"))
        assertTrue(shown("Sign in to this account directly in the app to use a credit."))
        assertFalse(shown("Reset limit"))
    }

    @Test
    fun `a direct account keeps its button and shows no trace of the server`() {
        detail(usage(synced = false))
        assertTrue(shown("Reset limit"))
        assertFalse(shown("CLIProxyAPI", substring = true))
    }

    @Test
    fun `a needed sign-in leads to the server settings instead of a reconnect`() = neededSignIn()

    @Test
    @Config(qualifiers = "de-w393dp-h2400dp-xhdpi")
    fun `a needed sign-in leads to the server settings in German`() {
        neededSignIn()
        assertTrue(shown("Melde dich in CLIProxyAPI erneut bei diesem Konto an."))
    }

    private fun neededSignIn() {
        var opened = 0
        detail(usage(needsSignIn = true), onOpenCliProxy = { opened++ })
        assertEquals("the hint is given once", 1,
            compose.onAllNodesWithText(text(R.string.stored_cliproxy_sign_in_required)).fetchSemanticsNodes().size)
        assertTrue(shown(text(R.string.status_sign_in_needed)))
        assertFalse(shown(text(R.string.account_reconnect)))
        assertFalse(shown(text(R.string.status_reconnect)))
        compose.onNodeWithText(text(R.string.cliproxy_open_settings)).assertIsDisplayed().performClick()
        assertEquals(1, opened)
    }

    @Test
    fun `removing says how the account comes back and that the server is not changed`() {
        var removed = 0
        detail(usage(), onRemove = { removed++ })
        assertFalse("no credential is stored for it", shown(text(R.string.account_remove_body)))
        val body = text(R.string.cliproxy_account_remove_body)
        compose.onNodeWithText("Remove account").performClick()
        assertEquals("above the button and in the dialog", 2, compose.onAllNodesWithText(body).fetchSemanticsNodes().size)
        assertEquals(0, removed)
        compose.onNodeWithText("Remove").performClick()
        assertEquals(1, removed)
    }

    @Test
    fun `the list says that a sign-in is needed and never that it expired`() {
        overview(OverviewLayout.LIST)
        assertTrue(shown("Sign in to this account again in CLIProxyAPI."))
        assertTrue(shown("Sign-in needed · showing last known data"))
        assertFalse(shown("expired", substring = true))
    }

    @Test
    @Config(qualifiers = "de-w393dp-h2400dp-xhdpi")
    fun `a dial shows and speaks the needed sign-in in German`() {
        overview(OverviewLayout.DIALS)
        for (part in listOf("Anmeldung nötig", "Melde dich in CLIProxyAPI erneut bei diesem Konto an.")) {
            compose.onNode(hasContentDescription(part, substring = true)).assertExists()
        }
        compose.onNode(hasContentDescription("abgelaufen", substring = true)).assertDoesNotExist()
    }
}
