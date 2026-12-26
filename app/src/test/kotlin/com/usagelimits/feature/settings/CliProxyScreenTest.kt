package com.usagelimits.feature.settings

import android.view.View
import android.view.WindowManager
import android.view.inputmethod.EditorInfo
import android.text.InputType
import androidx.activity.ComponentActivity
import androidx.annotation.StringRes
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.autofill.ContentDataType
import androidx.compose.ui.platform.ViewRootForTest
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.text.TextLayoutResult
import androidx.lifecycle.viewmodel.compose.viewModel
import com.usagelimits.R
import com.usagelimits.core.cliproxy.CLIPROXY_ACCOUNTS_NOT_STORED
import com.usagelimits.core.cliproxy.CliProxyAccountEntry
import com.usagelimits.core.cliproxy.CliProxyAccountEntry.Status
import com.usagelimits.core.cliproxy.CliProxyAddress
import com.usagelimits.core.cliproxy.CliProxyConnectResult
import com.usagelimits.core.cliproxy.CliProxyOutcome
import com.usagelimits.core.cliproxy.CliProxyService
import com.usagelimits.core.cliproxy.CliProxyState
import com.usagelimits.core.cliproxy.CliProxyUnsupportedType
import com.usagelimits.core.model.ProviderId
import com.usagelimits.feature.waitDrained
import com.usagelimits.ui.SecureWindow
import com.usagelimits.ui.theme.UsageLimitsTheme
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import java.time.ZoneId

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "en-w393dp-h2400dp-xhdpi")
class CliProxyScreenTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val now = 1_757_000_000_000L
    private val service = FakeService()
    private var visible by mutableStateOf(true)

    private class FakeService : CliProxyService {
        override val state = MutableStateFlow(CliProxyState())
        var connectResult: CliProxyConnectResult = CliProxyConnectResult.KeyMissing
        var testResult: CliProxyConnectResult? = null
        var restoreResult: CliProxyConnectResult? = CliProxyConnectResult.Answered(CliProxyOutcome.COMPLETE)
        var storageWorks = true

        /** Nothing may be sent, so a restored account does not come back yet. */
        var held = false

        /** Holds an action until the test opens it. */
        var gate = CompletableDeferred(Unit)
        val connects = mutableListOf<Pair<String, String>>()
        var removals = 0

        override suspend fun connect(address: String, key: String): CliProxyConnectResult {
            connects += address to key
            gate.await()
            if (connectResult == CliProxyConnectResult.Answered(CliProxyOutcome.COMPLETE)) {
                state.value = CliProxyState(address = SERVER, outcome = CliProxyOutcome.COMPLETE)
            }
            return connectResult
        }

        override suspend fun test(): CliProxyConnectResult? {
            gate.await()
            return testResult
        }

        override suspend fun removeServer() {
            removals++
            if (storageWorks) state.value = CliProxyState()
        }

        override suspend fun restoreAccount(id: String): CliProxyConnectResult? {
            if (!storageWorks) return null
            if (held) {
                state.value = state.value.copy(accounts = state.value.accounts.filterNot { it.id == id })
                return restoreResult
            }
            state.value = state.value.copy(accounts = state.value.accounts.map {
                if (it.id == id) it.copy(status = Status.SYNCED) else it
            })
            return restoreResult
        }
    }

    private companion object {
        const val SERVER = "https://proxy.example.test"
        const val KEY = "synthetic-key"
        const val SECURE = WindowManager.LayoutParams.FLAG_SECURE
    }

    private val connected = CliProxyState(
        address = SERVER, outcome = CliProxyOutcome.COMPLETE, checkedAt = now,
        accounts = listOf(
            CliProxyAccountEntry("one", ProviderId.CLAUDE, "a***@example.test", Status.SYNCED),
            CliProxyAccountEntry("two", ProviderId.CODEX, "b***@example.test", Status.NEEDS_SIGN_IN),
            CliProxyAccountEntry("three", ProviderId.ANTIGRAVITY, "c***@example.test", Status.DIRECT),
            CliProxyAccountEntry("four", ProviderId.XAI, null, Status.HIDDEN),
            CliProxyAccountEntry("five", ProviderId.CLAUDE, "e***@example.test", Status.REMOVED),
        ),
        unsupported = listOf(CliProxyUnsupportedType("copilot", 2), CliProxyUnsupportedType("claude (API key)", 1)),
    )

    @Composable
    private fun Page() {
        UsageLimitsTheme {
            if (visible) {
                CliProxyScreen(viewModel(factory = CliProxyViewModel.Factory(service)), now, zone = ZoneId.of("Etc/UTC"))
            }
        }
    }

    private fun show(state: CliProxyState = CliProxyState()) {
        service.state.value = state
        compose.setContent { Page() }
        await(if (state.address == null) R.string.cliproxy_intro else R.string.cliproxy_test)
    }

    private fun text(@StringRes id: Int, vararg args: Any) = compose.activity.getString(id, *args)
    private fun shown(text: String) = compose.onAllNodesWithText(text, useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty()
    private fun await(text: String) = compose.waitDrained { shown(text) }
    private fun await(@StringRes id: Int) = await(text(id))
    private fun click(@StringRes id: Int) { compose.onNodeWithText(text(id)).performClick() }
    private fun secure() = compose.runOnIdle { compose.activity.window.attributes.flags and SECURE != 0 }

    private fun keyLength() = compose.onNodeWithTag("cliproxy-key").fetchSemanticsNode()
        .config[SemanticsProperties.EditableText].length

    private fun typeKey() {
        compose.onNodeWithTag("cliproxy-key").performTextInput(KEY)
        assertEquals("the key was typed", KEY.length, keyLength())
    }

    @Test
    fun `the empty page explains the key and connects with what was typed`() {
        show()
        assertTrue(shown(text(R.string.cliproxy_intro)))
        assertFalse("no server, nothing to test", shown(text(R.string.cliproxy_test)))
        compose.onNodeWithTag("cliproxy-address").performTextInput(SERVER)
        typeKey()
        service.connectResult = CliProxyConnectResult.Answered(CliProxyOutcome.COMPLETE)
        click(R.string.cliproxy_connect)
        await(R.string.cliproxy_connected)
        assertEquals(listOf(SERVER to KEY), service.connects)
        assertTrue(shown(SERVER))
        assertEquals("the fields close", 0, compose.onAllNodesWithTag("cliproxy-key").fetchSemanticsNodes().size)
    }

    @Test
    fun `every failure has its own sentence and only a wrong address keeps the key`() {
        show()
        val failures = listOf(
            CliProxyConnectResult.InvalidAddress(CliProxyAddress.Error.EMPTY) to text(R.string.cliproxy_error_address_empty),
            CliProxyConnectResult.InvalidAddress(CliProxyAddress.Error.INVALID) to text(R.string.cliproxy_error_address_invalid),
            CliProxyConnectResult.InvalidAddress(CliProxyAddress.Error.INSECURE) to text(R.string.cliproxy_error_address_insecure),
            CliProxyConnectResult.InvalidAddress(CliProxyAddress.Error.CREDENTIALS) to text(R.string.cliproxy_error_address_credentials),
            CliProxyConnectResult.KeyMissing to text(R.string.cliproxy_error_key_missing),
            CliProxyConnectResult.KeyInvalid to "The key contains characters that are not allowed. Copy it again.",
            CliProxyConnectResult.StorageFailed to text(R.string.cliproxy_error_storage),
            CliProxyConnectResult.AccountsNotStored to CLIPROXY_ACCOUNTS_NOT_STORED,
        ) + CliProxyOutcome.entries.filter { it.stopsPass || it == CliProxyOutcome.INVALID_RESPONSE }
            .map { CliProxyConnectResult.Answered(it) to it.message!!.sentence }
        assertEquals("no two failures share a sentence", failures.size, failures.map { it.second }.toSet().size)
        for ((result, sentence) in failures) {
            service.connectResult = result
            compose.onNodeWithTag("cliproxy-key").performTextReplacement(KEY)
            click(R.string.cliproxy_connect)
            await(sentence)
            val kept = if (result is CliProxyConnectResult.InvalidAddress) KEY.length else 0
            assertEquals("only a wrong address keeps the key: $sentence", kept, keyLength())
            assertEquals("only a ban says that waiting helps",
                result == CliProxyConnectResult.Answered(CliProxyOutcome.BANNED), shown(text(R.string.cliproxy_ban_hint)))
        }
    }

    @Test
    fun `the connected page shows the server, every status and what is not supported`() {
        show(connected)
        for (expected in listOf(
            SERVER, "Connected", "Claude · a***@example.test", "Synced", "Sign in to this account again in CLIProxyAPI.",
            "Already connected in the app", "Grok", "Disabled or no longer on the server", "Removed in the app",
            "Not supported: copilot × 2, claude (API key)",
        )) assertTrue("'$expected' is shown", shown(expected))
        assertFalse("the key field opens only on request", secure())
        click(R.string.cliproxy_change)
        await(R.string.cliproxy_change_hint)
        assertEquals("the current address is filled in", SERVER,
            compose.onNodeWithTag("cliproxy-address").fetchSemanticsNode().config[SemanticsProperties.EditableText].text)
    }

    @Test
    fun `a rejected key and a ban say what happens next`() {
        show(connected.copy(outcome = CliProxyOutcome.KEY_REJECTED, held = true))
        assertTrue(shown(text(R.string.cliproxy_held)))
        compose.runOnIdle { service.state.value = connected.copy(outcome = CliProxyOutcome.BANNED, held = true) }
        await(R.string.cliproxy_ban_hint)
        assertFalse(shown(text(R.string.cliproxy_held)))
    }

    @Test
    fun `a test reports an unreadable key and an answer that was not stored`() {
        show(connected.copy(outcome = CliProxyOutcome.KEY_REJECTED, held = true))
        service.testResult = CliProxyConnectResult.Answered(CliProxyOutcome.UNREACHABLE)
        click(R.string.cliproxy_test)
        await("The CLIProxyAPI server could not be reached.")
        assertTrue("the stored outcome stays", shown("CLIProxyAPI rejected the management key. Check it in Settings."))
        service.testResult = null
        click(R.string.cliproxy_test)
        await(R.string.cliproxy_error_key_unreadable)
        compose.onNodeWithTag("cliproxy-key").assertIsEnabled()
    }

    @Test
    fun `a removed account can be restored and a failure is told`() {
        show(connected)
        val restore = text(R.string.cliproxy_restore_account, "Claude · e***@example.test")
        service.storageWorks = false
        compose.onNodeWithContentDescription(restore).performClick()
        await(R.string.cliproxy_error_restore)
        service.storageWorks = true
        compose.onNodeWithContentDescription(restore).performClick()
        compose.waitDrained { !shown(text(R.string.cliproxy_removed_accounts)) && !shown(text(R.string.cliproxy_working)) }
        assertFalse(shown(text(R.string.cliproxy_error_restore)))
        assertFalse("it is back already", shown(text(R.string.cliproxy_restore_later)))
        assertTrue(shown("Claude · e***@example.test"))
    }

    @Test
    fun `a restored account that cannot come back yet is explained`() {
        show(connected.copy(outcome = CliProxyOutcome.KEY_REJECTED, held = true))
        service.held = true
        compose.onNodeWithContentDescription(text(R.string.cliproxy_restore_account, "Claude · e***@example.test")).performClick()
        await("The account comes back with the next successful sync.")
    }

    @Test
    fun `accounts that could not be stored are told after a test and a restore`() {
        show(connected)
        service.testResult = CliProxyConnectResult.AccountsNotStored
        click(R.string.cliproxy_test)
        await(CLIPROXY_ACCOUNTS_NOT_STORED)
        service.testResult = CliProxyConnectResult.Answered(CliProxyOutcome.COMPLETE)
        click(R.string.cliproxy_test)
        compose.waitDrained { !shown(CLIPROXY_ACCOUNTS_NOT_STORED) }

        service.held = true
        service.restoreResult = CliProxyConnectResult.AccountsNotStored
        compose.onNodeWithContentDescription(text(R.string.cliproxy_restore_account, "Claude · e***@example.test")).performClick()
        await(CLIPROXY_ACCOUNTS_NOT_STORED)
    }

    @Test
    fun `accounts with the same name show the end of their id, also on the restore button`() {
        show(connected.copy(accounts = listOf(
            CliProxyAccountEntry("one", ProviderId.CLAUDE, "a***@example.test", Status.SYNCED, suffix = "…4f2a"),
            CliProxyAccountEntry("two", ProviderId.CLAUDE, "a***@example.test", Status.REMOVED, suffix = "…91bc"),
            CliProxyAccountEntry("three", ProviderId.XAI, null, Status.HIDDEN, suffix = "…7788"),
        )))
        assertTrue(shown("Claude · a***@example.test · …4f2a"))
        assertTrue(shown("Grok · …7788"))
        compose.onNodeWithContentDescription("Restore Claude · a***@example.test · …91bc").assertIsEnabled()
    }

    @Test
    fun `an unreadable key is shown instead of connected and opens the fields`() {
        show(connected)
        assertTrue(shown(text(R.string.cliproxy_connected)))
        compose.runOnIdle { service.state.value = connected.copy(keyUnavailable = true) }
        await(R.string.cliproxy_error_key_unreadable)
        await(R.string.cliproxy_change_hint)
        assertFalse(shown(text(R.string.cliproxy_connected)))
    }

    @Test
    fun `a test with an unreadable key says so once`() {
        show(connected.copy(keyUnavailable = true))
        await(R.string.cliproxy_change_hint)
        click(R.string.cliproxy_keep)
        compose.waitDrained { !shown(text(R.string.cliproxy_change_hint)) }
        service.testResult = null
        click(R.string.cliproxy_test)
        compose.waitDrained { shown(text(R.string.cliproxy_change_hint)) && !shown(text(R.string.cliproxy_working)) }
        val sentences = compose.onAllNodesWithText(text(R.string.cliproxy_error_key_unreadable), useUnmergedTree = true)
        assertEquals(1, sentences.fetchSemanticsNodes().size)
    }

    @Test
    fun `the stored server cannot be tested while another one is typed`() {
        show(connected)
        click(R.string.cliproxy_change)
        await(R.string.cliproxy_change_hint)
        compose.onNodeWithText(text(R.string.cliproxy_test)).assertIsNotEnabled()
        compose.onNodeWithText(text(R.string.cliproxy_connect)).assertIsEnabled()
        click(R.string.cliproxy_keep)
        compose.waitDrained { !shown(text(R.string.cliproxy_change_hint)) }
        compose.onNodeWithText(text(R.string.cliproxy_test)).assertIsEnabled()
    }

    @Test
    fun `the server is removed only after the confirmation`() {
        show(connected)
        click(R.string.cliproxy_remove)
        await(R.string.cliproxy_remove_body)
        click(R.string.action_cancel)
        compose.waitDrained { !shown(text(R.string.cliproxy_remove_body)) }
        assertEquals(0, service.removals)

        service.storageWorks = false
        click(R.string.cliproxy_remove)
        click(R.string.account_remove_confirm)
        await(R.string.cliproxy_error_remove)
        service.storageWorks = true
        click(R.string.cliproxy_remove)
        click(R.string.account_remove_confirm)
        await(R.string.cliproxy_intro)
        assertEquals(2, service.removals)
    }

    @Test
    fun `an action survives recreation and blocks the buttons meanwhile`() {
        service.state.value = connected
        val restoration = StateRestorationTester(compose)
        restoration.setContent { Page() }
        await(R.string.cliproxy_test)
        service.gate = CompletableDeferred()
        service.testResult = CliProxyConnectResult.Answered(CliProxyOutcome.COMPLETE)
        click(R.string.cliproxy_test)
        await(R.string.cliproxy_working)
        restoration.emulateSavedInstanceStateRestore()
        await(R.string.cliproxy_working)
        for (button in listOf(R.string.cliproxy_test, R.string.cliproxy_change, R.string.cliproxy_remove, R.string.cliproxy_restore)) {
            compose.onNodeWithText(text(button), useUnmergedTree = false).assertIsNotEnabled()
        }
        service.gate.complete(Unit)
        compose.waitDrained { !shown(text(R.string.cliproxy_working)) }
        compose.onNodeWithText(text(R.string.cliproxy_test)).assertIsEnabled()
    }

    @Test
    fun `the key does not survive recreation`() {
        val restoration = StateRestorationTester(compose)
        restoration.setContent { Page() }
        await(R.string.cliproxy_intro)
        compose.onNodeWithTag("cliproxy-address").performTextReplacement(SERVER)
        typeKey()
        restoration.emulateSavedInstanceStateRestore()
        await(R.string.cliproxy_intro)
        assertEquals(0, keyLength())
        assertEquals("the address is kept", SERVER,
            compose.onNodeWithTag("cliproxy-address").fetchSemanticsNode().config[SemanticsProperties.EditableText].text)
    }

    @Test
    fun `leaving the page drops the key and releases the secure window`() {
        show()
        assertTrue(secure())
        typeKey()
        compose.runOnIdle { visible = false }
        assertFalse(secure())
        compose.runOnIdle { visible = true }
        await(R.string.cliproxy_intro)
        assertEquals(0, keyLength())
        assertTrue(secure())
    }

    @Test
    fun `the window stays secure until the last screen that needs it is gone`() {
        var first by mutableStateOf(true)
        var second by mutableStateOf(true)
        compose.setContent {
            if (first) SecureWindow()
            if (second) SecureWindow()
        }
        assertTrue(secure())
        compose.runOnIdle { first = false }
        assertTrue("the other screen still needs it", secure())
        compose.runOnIdle { second = false }
        assertFalse(secure())
    }

    /** The Compose view that holds the key field. */
    private fun composeView() = (compose.onNodeWithTag("cliproxy-key").fetchSemanticsNode().root as ViewRootForTest).view

    @Test
    fun `the page is closed to autofill only while the fields are open`() {
        val root = compose.activity.window.decorView
        // Not the default, so that a fixed value put back at the end is noticed.
        compose.runOnUiThread { root.importantForAutofill = View.IMPORTANT_FOR_AUTOFILL_YES }
        show()
        val config = compose.onNodeWithTag("cliproxy-key").fetchSemanticsNode().config
        assertEquals(ContentDataType.None, config[SemanticsProperties.ContentDataType])
        assertTrue("the field is a password", SemanticsProperties.Password in config)
        val view = composeView()
        assertFalse("the system must leave the page out", compose.runOnIdle { view.isImportantForAutofill })

        compose.runOnIdle { visible = false }
        assertTrue("other pages can be filled again", compose.runOnIdle { view.isImportantForAutofill })
        assertEquals("the earlier value is back", View.IMPORTANT_FOR_AUTOFILL_YES, root.importantForAutofill)
    }

    @Test
    fun `the keyboard neither suggests nor learns the key`() =
        keyboardLearnsNothing("cliproxy-key", InputType.TYPE_TEXT_VARIATION_PASSWORD)

    @Test
    fun `the keyboard neither suggests nor learns the address`() =
        keyboardLearnsNothing("cliproxy-address", InputType.TYPE_TEXT_VARIATION_URI)

    private fun keyboardLearnsNothing(field: String, variation: Int) {
        show()
        compose.onNodeWithTag(field).performClick()
        val view = composeView()
        val info = EditorInfo()
        compose.waitDrained { view.onCreateInputConnection(info) != null }
        assertEquals(EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING, info.imeOptions and EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING)
        assertEquals(InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS, info.inputType and InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS)
        assertEquals("the flags do not change the kind of field", variation,
            info.inputType and InputType.TYPE_MASK_VARIATION)
    }

    @Test
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    @Config(qualifiers = "de-w320dp-h4800dp-xhdpi", fontScale = 1.6f)
    fun `large German text is not cut`() {
        show(connected.copy(outcome = CliProxyOutcome.BANNED, held = true))
        click(R.string.cliproxy_change)
        await(R.string.cliproxy_change_hint)
        val texts = compose.onAllNodes(SemanticsMatcher.keyIsDefined(SemanticsActions.GetTextLayoutResult), useUnmergedTree = true)
        val count = texts.fetchSemanticsNodes().size
        assertTrue("the page has text", count > 10)
        for (index in 0 until count) {
            val layouts = mutableListOf<TextLayoutResult>()
            texts[index].performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(layouts) }
            val layout = layouts.single()
            val words = layout.layoutInput.text.text
            assertEquals("the large text is used: $words", 1.6f, layout.layoutInput.density.fontScale, 0f)
            assertFalse("cut vertically: $words", layout.didOverflowHeight)
            assertFalse("ellipsized: $words", (0 until layout.lineCount).any(layout::isLineEllipsized))
        }
    }
}
