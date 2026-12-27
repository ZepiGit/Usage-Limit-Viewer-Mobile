package com.usagelimits.feature.settings

import android.Manifest
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.compose.ui.test.assert
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.hasScrollToNodeAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollToNode
import androidx.lifecycle.Lifecycle
import androidx.test.core.app.ApplicationProvider
import androidx.work.WorkManager
import androidx.work.await
import com.usagelimits.UsageLimitsApp
import com.usagelimits.core.sync.resetTestWorkManager
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.test.StandardTestDispatcher
import org.junit.Before
import org.junit.After
import org.robolectric.shadows.ShadowLooper
import com.usagelimits.core.settings.AppSettings
import com.usagelimits.feature.UsageUiState
import com.usagelimits.ui.theme.UsageLimitsTheme
import com.usagelimits.feature.waitDrained
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(application = UsageLimitsApp::class, sdk = [34])
@OptIn(ExperimentalCoroutinesApi::class)
class NotificationPermissionSettingsTest {
    private val fixtureDispatcher = StandardTestDispatcher()
    private val fixtureJob = SupervisorJob()
    private val fixtureScope = CoroutineScope(fixtureJob + fixtureDispatcher)
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>(effectContext = fixtureDispatcher)
    private val app: UsageLimitsApp get() = ApplicationProvider.getApplicationContext()

    @Before fun prepare() {
        // The v2 rule queues composition work; setup must let that same scheduler run while suspended.
        val preparation = fixtureScope.async {
            app.startupJob?.join()
            WorkManager.getInstance(app).cancelAllWork().await()
            app.container.settingsStore.setStatusIconsEnabled(false)
            app.container.settingsStore.setPinnedAccounts(emptyList())
            app.container.settingsStore.recordStatusIconEligibility(true)
        }
        try {
            compose.waitDrained { preparation.isCompleted }
            preparation.getCompleted()
        } finally {
            preparation.cancel()
            compose.waitDrained { preparation.isCompleted }
        }
    }

    @After fun drain() {
        try {
            lateinit var barrier: kotlinx.coroutines.Job
            compose.runOnUiThread { barrier = app.observeStatusIconEligibility() }
            compose.waitDrained { barrier.isCompleted }
            WorkManager.getInstance(app).cancelAllWork().result.get()
            ShadowLooper.idleMainLooper()
            resetTestWorkManager()
        } finally {
            fixtureJob.cancel()
            compose.waitDrained { fixtureJob.isCompleted }
        }
    }

    @Test
    fun `blocked notifications explain why alerts are silent without disabling preferences`() {
        shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        var below20: Boolean? = null
        render(onNotifyBelow20 = { below20 = it })
        scrollTo("No alerts will be shown until notifications are allowed. Your alert preferences are kept.")
        compose.onNodeWithText("Notifications not allowed").assertIsDisplayed()
        compose.onNodeWithText("No alerts will be shown until notifications are allowed. Your alert preferences are kept.")
            .assertIsDisplayed()
        compose.onNodeWithText("Allow notifications").assertIsEnabled()
        scrollTo("Below 20% left")
        compose.onNodeWithContentDescription("Below 20% left").assertIsEnabled().performClick()
        assertEquals(false, below20)
    }

    @Test
    fun `reminders stay editable behind their disclosure when Android blocks notifications`() {
        shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        var approaching: Boolean? = null
        render(AppSettings(notifyOnResetApproaching = false), onNotifyResetApproaching = { approaching = it })
        val reminders = "Reset and sign-in reminders"
        scrollTo(reminders)
        val disclosure = compose.onNodeWithText(reminders)
        val collapsed = SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "Collapsed")
        disclosure.assertIsDisplayed().assert(hasClickAction())
            .assert(SemanticsMatcher.keyIsDefined(SemanticsProperties.Heading))
            .assert(collapsed).performClick()
        disclosure.assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "Expanded"))
        scrollTo("Reset approaching")
        compose.onNodeWithContentDescription("Reset approaching").assertIsEnabled().performClick()
        assertEquals(true, approaching)
        scrollTo(reminders)
        disclosure.performClick().assert(collapsed)
        compose.onNodeWithContentDescription("Reset approaching").assertDoesNotExist()
    }

    @Test
    fun `overview thresholds and backup disclose their own settings`() {
        render()
        scrollTo("Overview")
        val overview = compose.onNodeWithText("Overview")
        overview.performClick()
        overview.assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "Collapsed"))
        compose.onNodeWithText("Layout").assertDoesNotExist()
        overview.performClick()
        scrollTo("Layout")
        compose.onNodeWithText("Layout").assertIsDisplayed()

        scrollTo("Thresholds")
        compose.onNodeWithText("Thresholds").performClick()
        val note = "Status is derived from the percentage still available."
        scrollTo(note)
        compose.onNodeWithText(note).assertIsDisplayed()

        scrollTo("Backup and restore")
        compose.onNodeWithText("Backup and restore").performClick()
        for (action in listOf("Create backup", "Open backup")) {
            scrollTo(action)
            compose.onNodeWithText(action).assertIsDisplayed().assert(hasClickAction())
        }
    }

    @Test
    fun `alert rules expose quiet hours and both kinds of provider rules`() {
        render()
        scrollTo("Quiet hours and alert rules")
        compose.onNodeWithText("Quiet hours and alert rules").performClick()
        scrollTo("Quiet hours")
        compose.onNodeWithContentDescription("Quiet hours").assertIsEnabled()
        scrollTo("Provider rules")
        val providers = compose.onNodeWithText("Provider rules")
        providers.assert(SemanticsMatcher.keyIsDefined(SemanticsProperties.Heading))
            .assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "Collapsed"))
            .performClick()
        providers.assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, "Expanded"))
        for (heading in listOf("Usage providers", "Credit providers")) {
            scrollTo(heading)
            compose.onNodeWithText(heading).assertIsDisplayed()
        }
    }

    @Test
    fun `diagnostics reread battery optimisation when returning from Android settings`() {
        val power = shadowOf(compose.activity.getSystemService(android.os.PowerManager::class.java))
        power.setIgnoringBatteryOptimizations(app.packageName, false)
        render()
        scrollTo("Diagnostics")
        compose.onNodeWithText("Diagnostics").performClick()
        scrollTo("Battery optimisation")
        val battery = compose.onNode(hasText("Battery optimisation"))
        battery.assertIsDisplayed().assert(hasText("On (refresh may be deferred)"))
        compose.activityRule.scenario.moveToState(Lifecycle.State.STARTED)
        power.setIgnoringBatteryOptimizations(app.packageName, true)
        compose.activityRule.scenario.moveToState(Lifecycle.State.RESUMED)
        battery.assertIsDisplayed().assert(hasText("Off"))
    }

    @Test
    fun `returning from system settings rereads both grants and revocations`() {
        shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        render(AppSettings(notificationPermissionHandled = true))
        scrollTo("Notifications not allowed")
        scrollTo("Open notification settings")
        compose.onNodeWithText("Open notification settings").assertIsEnabled().performClick()
        val intent = shadowOf(compose.activity).nextStartedActivity
        assertEquals(Settings.ACTION_APP_NOTIFICATION_SETTINGS, intent.action)
        assertEquals(app.packageName, intent.getStringExtra(Settings.EXTRA_APP_PACKAGE))
        compose.activityRule.scenario.moveToState(Lifecycle.State.STARTED)
        shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        compose.activityRule.scenario.moveToState(Lifecycle.State.RESUMED)
        compose.onNodeWithText("Notifications allowed").assertIsDisplayed().assert(
            SemanticsMatcher.expectValue(
                SemanticsProperties.LiveRegion,
                androidx.compose.ui.semantics.LiveRegionMode.Polite,
            ),
        )
        compose.onNodeWithText("Open notification settings").assertDoesNotExist()
        compose.activityRule.scenario.moveToState(Lifecycle.State.STARTED)
        shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        compose.activityRule.scenario.moveToState(Lifecycle.State.RESUMED)
        compose.onNodeWithText("Notifications not allowed").assertIsDisplayed()
    }

    @Test
    fun `an earlier denial can be allowed through the system dialog from Settings`() {
        shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        shadowOf(app.packageManager).setShouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS, true)
        var permissionAsked = false
        render(AppSettings(notificationPermissionHandled = true), onNotificationPermissionHandled = { permissionAsked = true })
        scrollTo("Allow notifications")
        compose.onNodeWithText("Allow notifications").performClick()
        org.junit.Assert.assertTrue(permissionAsked)
        compose.waitDrained { shadowOf(compose.activity).lastRequestedPermission != null }
        val request = shadowOf(compose.activity).lastRequestedPermission
        compose.onNodeWithText("Allow notifications").assertIsNotEnabled()
        org.junit.Assert.assertArrayEquals(arrayOf(Manifest.permission.POST_NOTIFICATIONS), request.requestedPermissions)
        compose.runOnIdle {
            shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
            compose.activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions,
                intArrayOf(android.content.pm.PackageManager.PERMISSION_GRANTED))
        }
        compose.onNodeWithText("Notifications allowed").assertIsDisplayed()
        compose.onNodeWithText("Allow notifications").assertDoesNotExist()
    }

    @Test
    fun `a second denial replaces the dialog action with app notification settings`() {
        shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        shadowOf(app.packageManager).setShouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS, true)
        render(AppSettings(notificationPermissionHandled = true))
        scrollTo("Allow notifications")
        compose.onNodeWithText("Allow notifications").performClick()
        compose.waitDrained { shadowOf(compose.activity).lastRequestedPermission != null }
        val request = shadowOf(compose.activity).lastRequestedPermission
        compose.runOnIdle {
            shadowOf(app.packageManager).setShouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS, false)
            compose.activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions,
                intArrayOf(android.content.pm.PackageManager.PERMISSION_DENIED))
        }
        compose.onNodeWithText("Notifications not allowed").assertIsDisplayed()
        compose.onNodeWithText("Allow notifications").assertDoesNotExist()
        compose.onNodeWithText("Open notification settings").assertIsEnabled().performClick()
        val intent = shadowOf(compose.activity).nextStartedActivity
        assertEquals(Settings.ACTION_APP_NOTIFICATION_SETTINGS, intent.action)
        assertEquals(app.packageName, intent.getStringExtra(Settings.EXTRA_APP_PACKAGE))
    }

    @Test
    fun `a first request made from Settings does not offer an unavailable dialog again`() {
        shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        render()
        scrollTo("Allow notifications")
        compose.onNodeWithText("Allow notifications").performClick()
        compose.waitDrained { shadowOf(compose.activity).lastRequestedPermission != null }
        val request = shadowOf(compose.activity).lastRequestedPermission
        compose.runOnIdle {
            shadowOf(app.packageManager).setShouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS, false)
            compose.activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions,
                intArrayOf(android.content.pm.PackageManager.PERMISSION_DENIED))
        }
        compose.onNodeWithText("Open notification settings").assertIsEnabled()
        compose.onNodeWithText("Allow notifications").assertDoesNotExist()
    }

    @Test
    fun `missing notification settings falls back to this app's details page`() {
        shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val details = android.content.Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            android.net.Uri.fromParts("package", app.packageName, null))
        val resolution = android.content.pm.ResolveInfo().apply {
            activityInfo = android.content.pm.ActivityInfo().apply {
                packageName = "android.settings"
                name = "AppDetails"
            }
        }
        shadowOf(app.packageManager).addResolveInfoForIntent(details, resolution)
        shadowOf(app).checkActivities(true)
        render(AppSettings(notificationPermissionHandled = true))
        scrollTo("Open notification settings")
        compose.onNodeWithText("Open notification settings").performClick()
        val opened = shadowOf(compose.activity).nextStartedActivity
        assertEquals(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, opened.action)
        assertEquals("package:${app.packageName}", opened.data.toString())
    }

    @Test
    @Config(sdk = [32])
    fun `Android before 13 has no permission to deny, so notifications left on read as allowed`() {
        shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        render()
        scrollTo("Notifications allowed")
        compose.onNodeWithText("Notifications allowed").assertIsDisplayed()
        compose.onNodeWithText("Notifications not allowed").assertDoesNotExist()
        compose.onNodeWithText("Allow notifications").assertDoesNotExist()
        org.junit.Assert.assertNull(shadowOf(compose.activity).lastRequestedPermission)
    }

    @Test
    @Config(sdk = [30])
    fun `Android before 13 with notifications switched off says so and leads to the app's notification settings, never a dialog`() {
        shadowOf(app.getSystemService(android.app.NotificationManager::class.java)).setNotificationsEnabled(false)
        render()
        scrollTo("Notifications not allowed")
        compose.onNodeWithText("Notifications not allowed").assertIsDisplayed()
        compose.onNodeWithText("Allow notifications").assertDoesNotExist()
        scrollTo("Open notification settings")
        compose.onNodeWithText("Open notification settings").assertIsEnabled().performClick()
        val intent = shadowOf(compose.activity).nextStartedActivity
        assertEquals(Settings.ACTION_APP_NOTIFICATION_SETTINGS, intent.action)
        assertEquals(app.packageName, intent.getStringExtra(Settings.EXTRA_APP_PACKAGE))
        org.junit.Assert.assertNull(shadowOf(compose.activity).lastRequestedPermission)

        compose.activityRule.scenario.moveToState(Lifecycle.State.STARTED)
        shadowOf(app.getSystemService(android.app.NotificationManager::class.java)).setNotificationsEnabled(true)
        compose.activityRule.scenario.moveToState(Lifecycle.State.RESUMED)
        compose.onNodeWithText("Notifications allowed").assertIsDisplayed()
    }

    @Test
    fun `a granted permission with notifications switched off leads to the app's notification settings, not the dialog`() {
        shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        shadowOf(app.getSystemService(android.app.NotificationManager::class.java)).setNotificationsEnabled(false)
        render()
        scrollTo("Notifications not allowed")
        compose.onNodeWithText("Allow notifications").assertDoesNotExist()
        scrollTo("Open notification settings")
        compose.onNodeWithText("Open notification settings").performClick()
        assertEquals(Settings.ACTION_APP_NOTIFICATION_SETTINGS, shadowOf(compose.activity).nextStartedActivity.action)
        org.junit.Assert.assertNull(shadowOf(compose.activity).lastRequestedPermission)
    }

    @Test
    @Config(qualifiers = "de")
    fun `German Settings explains denied notifications and offers a way to allow them`() {
        shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        render()
        scrollTo("Es werden keine Hinweise angezeigt, bis Benachrichtigungen erlaubt sind. Deine Auswahl unten bleibt gespeichert.")
        compose.onNodeWithText("Benachrichtigungen nicht erlaubt").assertIsDisplayed()
        compose.onNodeWithText("Es werden keine Hinweise angezeigt, bis Benachrichtigungen erlaubt sind. Deine Auswahl unten bleibt gespeichert.")
            .assertIsDisplayed()
        compose.onNodeWithText("Benachrichtigungen erlauben").assertIsEnabled()
    }

    private fun render(
        settings: AppSettings = AppSettings(),
        onNotifyBelow20: (Boolean) -> Unit = {},
        onNotifyResetApproaching: (Boolean) -> Unit = {},
        onNotificationPermissionHandled: () -> Unit = {},
    ) {
        compose.setContent {
            UsageLimitsTheme {
                SettingsScreen(
                    state = UsageUiState(settings = settings),
                    onSyncIntervalChange = {},
                    onNotificationPermissionHandled = onNotificationPermissionHandled, onAppThemeChange = {},
                    onNotifyBelow20 = onNotifyBelow20,
                    onNotifyBelow10 = {},
                    onNotifyExhausted = {},
                    onNotifyResetCredit = {},
                    onNotifyAuthExpired = {},
                    onNotifyResetApproaching = onNotifyResetApproaching,
                    onNotifyCreditExpiring = {},
                    onShowTier = {},
                    onOverviewLayoutChange = {},
                    onPercentDisplayChange = {},
                )
            }
        }
    }

    private fun scrollTo(text: String) {
        compose.onNode(hasScrollToNodeAction()).performScrollToNode(hasText(text))
    }
}
