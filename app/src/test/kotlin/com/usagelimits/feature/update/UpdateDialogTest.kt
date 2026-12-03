package com.usagelimits.feature.update

import android.app.Application
import android.content.Intent
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.lifecycle.Lifecycle
import com.usagelimits.core.settings.AppTheme
import com.usagelimits.core.update.AppUpdates
import com.usagelimits.core.update.AvailableRelease
import com.usagelimits.core.update.InstallStatus
import com.usagelimits.core.update.ReleaseVersion
import com.usagelimits.core.update.UpdateFailure
import com.usagelimits.core.update.UpdateInstaller
import com.usagelimits.core.update.UpdateSource
import com.usagelimits.core.update.UpdateState
import com.usagelimits.feature.waitDrained
import com.usagelimits.ui.theme.UsageLimitsTheme
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class, sdk = [34])
class UpdateDialogTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    @get:Rule val files = TemporaryFolder()

    private val state = mutableStateOf<UpdateState>(UpdateState.Offer(release))
    private val theme = mutableStateOf(AppTheme.PURE_BLACK)
    private val actions = mutableListOf<String>()
    private val fixtureJob = SupervisorJob()
    private val installed = mutableListOf<String>()

    @After fun drain() {
        fixtureJob.cancel()
        compose.waitDrained { fixtureJob.isCompleted }
    }

    @Test fun `the offer names both versions and the two buttons act independently`() {
        renderDialog()
        compose.onNodeWithText("Update available").assertIsDisplayed()
        compose.onNodeWithText("Usage Limits 0.5.3 is available. You have 0.5.2.").assertIsDisplayed()
        compose.onNodeWithText("Skip update").assertIsDisplayed().performClick()
        compose.runOnIdle { assertEquals(listOf("skip"), actions) }
        compose.onNodeWithText("Update").assertIsDisplayed().performClick()
        compose.runOnIdle { assertEquals(listOf("skip", "update"), actions) }
    }

    @Test
    @Config(qualifiers = "+de")
    fun `the offer is localized in German`() {
        renderDialog()
        compose.onNodeWithText("Update verfügbar").assertIsDisplayed()
        compose.onNodeWithText("Usage Limits 0.5.3 ist verfügbar. Installiert ist 0.5.2.").assertIsDisplayed()
        compose.onNodeWithText("Aktualisieren").assertIsDisplayed()
        compose.onNodeWithText("Update überspringen").assertIsDisplayed()
    }

    @Test fun `download shows a file and accessible progress and can be cancelled`() {
        state.value = UpdateState.Downloading(release, 42)
        renderDialog()
        compose.onNodeWithText("Downloading Usage Limits 0.5.3").assertIsDisplayed()
        assertProgress("42%")
        compose.onNodeWithText("Cancel").assertIsDisplayed().performClick()
        compose.runOnIdle { assertEquals(listOf("cancel"), actions) }
    }

    @Test
    @Config(qualifiers = "+de")
    fun `download uses the German percentage spacing`() {
        state.value = UpdateState.Downloading(release, 42)
        renderDialog()
        assertProgress("42 %")
    }

    @Test fun `a download without a size shows an indeterminate wait instead of a percentage`() {
        state.value = UpdateState.Downloading(release, null)
        renderDialog()
        compose.onNodeWithText(release.apkName, useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithText("0%", useUnmergedTree = true).assertDoesNotExist()
        compose.onNode(progress(ProgressBarRangeInfo.Indeterminate), useUnmergedTree = true).assertIsDisplayed()
    }

    @Test fun `failures give the appropriate message and offer close or retry`() {
        val reasons = listOf(
            UpdateFailure.DOWNLOAD to "The update could not be downloaded. Try again.",
            UpdateFailure.CHECKSUM to "The downloaded file does not match the checksum published with the release, so it was not installed.",
            UpdateFailure.INSTALL to "Android did not install the update.",
        )
        state.value = UpdateState.Failed(release, UpdateFailure.DOWNLOAD)
        renderDialog()
        compose.onNodeWithText("Update failed").assertIsDisplayed()
        for ((reason, message) in reasons) {
            compose.runOnIdle { state.value = UpdateState.Failed(release, reason) }
            compose.onNodeWithText(message).assertIsDisplayed()
        }
        compose.onNodeWithText("Retry").assertIsDisplayed().performClick()
        compose.runOnIdle { assertEquals(listOf("update"), actions) }
        compose.onNodeWithText("Close").assertIsDisplayed().performClick()
        compose.runOnIdle { assertEquals(listOf("update", "dismiss"), actions) }
    }

    @Test fun `the offer is visible in Light paper and Pure black`() {
        theme.value = AppTheme.LIGHT_PAPER
        renderDialog()
        compose.onNodeWithText("Update available").assertIsDisplayed()
        compose.runOnIdle { theme.value = AppTheme.PURE_BLACK }
        compose.onNodeWithText("Update available").assertIsDisplayed()
    }

    @Test fun `returning from unknown apps settings with permission starts the update`() {
        var allowed = false
        renderPrompt { allowed }
        compose.onNodeWithText("Update").performClick()
        compose.onNodeWithText("Allow the update").assertIsDisplayed()
        compose.onNodeWithText("Open settings").assertIsDisplayed().performClick()

        val settings = shadowOf(compose.activity).nextStartedActivity
        assertEquals(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, settings.action)
        assertEquals("package:${compose.activity.packageName}", settings.data.toString())
        compose.activityRule.scenario.moveToState(Lifecycle.State.STARTED)
        compose.runOnUiThread { allowed = true }
        compose.activityRule.scenario.moveToState(Lifecycle.State.RESUMED)

        compose.onNodeWithText("Installing the update").assertIsDisplayed()
        compose.runOnIdle { assertEquals(listOf("abc"), installed) }
    }

    @Test fun `Android's confirmation launches once and is cleared across resumes`() {
        val updates = renderPrompt { true }
        compose.onNodeWithText("Update").performClick()
        compose.onNodeWithText("Installing the update").assertIsDisplayed()
        val confirmation = Intent("com.usagelimits.test.CONFIRM_UPDATE")
        compose.runOnIdle { updates.installStatus(InstallStatus.NeedsConfirmation(confirmation)) }
        compose.waitForIdle()

        val activity = shadowOf(compose.activity)
        assertTrue(confirmation.filterEquals(activity.nextStartedActivity))
        assertNull(activity.nextStartedActivity)
        compose.runOnIdle { assertEquals(UpdateState.Installing(release), updates.state.value) }

        compose.activityRule.scenario.moveToState(Lifecycle.State.STARTED)
        compose.activityRule.scenario.moveToState(Lifecycle.State.RESUMED)
        compose.waitForIdle()
        assertNull(activity.nextStartedActivity)
    }

    @Test fun `Android's confirmation waits for the activity to resume`() {
        val updates = renderPrompt { true }
        compose.onNodeWithText("Update").performClick()
        compose.onNodeWithText("Installing the update").assertIsDisplayed()
        val confirmation = Intent("com.usagelimits.test.CONFIRM_UPDATE")
        val activity = shadowOf(compose.activity)

        compose.activityRule.scenario.moveToState(Lifecycle.State.STARTED)
        compose.runOnUiThread { updates.installStatus(InstallStatus.NeedsConfirmation(confirmation)) }
        compose.waitForIdle()
        assertNull(activity.nextStartedActivity)
        assertEquals(UpdateState.Installing(release, confirmation), updates.state.value)
        compose.activityRule.scenario.moveToState(Lifecycle.State.RESUMED)
        compose.waitForIdle()
        assertTrue(confirmation.filterEquals(activity.nextStartedActivity))
        assertNull(activity.nextStartedActivity)
    }

    private fun renderDialog() {
        compose.setContent {
            UsageLimitsTheme(appTheme = theme.value) {
                UpdateDialog(
                    state = state.value,
                    installedVersion = "0.5.2",
                    onUpdate = { actions += "update" },
                    onSkip = { actions += "skip" },
                    onDismiss = { actions += "dismiss" },
                    onCancel = { actions += "cancel" },
                    onOpenSettings = { actions += "settings" },
                )
            }
        }
    }

    private fun assertProgress(percentage: String) {
        compose.onNodeWithText(release.apkName, useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithText(percentage, useUnmergedTree = true).assertIsDisplayed()
        compose.onNode(progress(ProgressBarRangeInfo(0.42f, 0f..1f))).assertIsDisplayed()
    }

    private fun progress(info: ProgressBarRangeInfo) = SemanticsMatcher.expectValue(SemanticsProperties.ProgressBarRangeInfo, info)

    private fun renderPrompt(canInstall: () -> Boolean): AppUpdates {
        val updates = AppUpdates(
            enabled = true,
            installedVersion = "0.5.2",
            scope = CoroutineScope(fixtureJob + Dispatchers.Main.immediate),
            io = Dispatchers.Main.immediate,
            source = object : UpdateSource {
                override suspend fun latest() = release
                override suspend fun checksums(release: AvailableRelease) = "$APK_SHA256  ./${release.apkName}"
                override suspend fun download(release: AvailableRelease, target: File, onProgress: (Long, Long?) -> Unit): String {
                    target.writeText("abc")
                    onProgress(3, 3)
                    return APK_SHA256
                }
            },
            installer = UpdateInstaller { installed += it.readText() },
            readSkipped = { null },
            writeSkipped = {},
            canInstall = canInstall,
            updatesDir = files.newFolder(),
            now = { 0L },
        )
        compose.setContent {
            UsageLimitsTheme { UpdatePrompt(updates, "0.5.2") }
        }
        compose.runOnIdle { updates.check() }
        return updates
    }

    private companion object {
        const val APK_SHA256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        val release = AvailableRelease(
            ReleaseVersion(0, 5, 3),
            "UsageLimits-0.5.3.apk",
            "https://example.invalid/UsageLimits-0.5.3.apk",
            "https://example.invalid/SHA256SUMS",
        )
    }
}
