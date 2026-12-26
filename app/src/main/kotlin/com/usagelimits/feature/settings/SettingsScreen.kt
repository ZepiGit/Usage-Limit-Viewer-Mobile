package com.usagelimits.feature.settings

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import androidx.annotation.StringRes
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.usagelimits.R
import com.usagelimits.core.database.overviewOrder
import com.usagelimits.core.model.PercentDisplay
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.Severity
import com.usagelimits.core.model.claudeCodeMoodAt
import com.usagelimits.core.notifications.AlertPolicy
import com.usagelimits.core.settings.AppTheme
import com.usagelimits.core.settings.FigureFont
import com.usagelimits.core.settings.OverviewCreditLayout
import com.usagelimits.core.settings.OverviewLayout
import com.usagelimits.core.settings.OverviewShowFirst
import com.usagelimits.core.settings.TextFont
import com.usagelimits.core.sync.BackgroundRestrictions
import com.usagelimits.core.time.Countdown
import com.usagelimits.feature.UsageUiState
import com.usagelimits.ui.AppIcons
import com.usagelimits.ui.components.Dot
import com.usagelimits.ui.components.OutlineButton
import com.usagelimits.ui.components.RuleDivider
import com.usagelimits.ui.components.ScreenTitle
import com.usagelimits.ui.components.SectionHeader
import com.usagelimits.ui.components.Segment
import com.usagelimits.ui.components.TextAction
import com.usagelimits.ui.components.ToggleRow
import com.usagelimits.ui.components.UsageCard
import com.usagelimits.ui.components.dotTopPadding
import com.usagelimits.ui.text.percentFigureText
import com.usagelimits.ui.text.rememberCountdownTexts
import com.usagelimits.ui.theme.SeverityPalette
import com.usagelimits.ui.theme.UsageColors

private val INTERVAL_CHOICES = listOf(5, 15, 30, 60, 180)

@Composable
fun SettingsScreen(
    state: UsageUiState,
    onSyncIntervalChange: (Int) -> Unit,
    onNotifyBelow20: (Boolean) -> Unit,
    onNotifyBelow10: (Boolean) -> Unit,
    onNotifyExhausted: (Boolean) -> Unit,
    onNotifyResetCredit: (Boolean) -> Unit,
    onNotifyAuthExpired: (Boolean) -> Unit,
    onNotifyResetApproaching: (Boolean) -> Unit,
    onNotifyCreditExpiring: (Boolean) -> Unit,
    onShowTier: (Boolean) -> Unit,
    onOverviewLayoutChange: (OverviewLayout) -> Unit,
    onPercentDisplayChange: (PercentDisplay) -> Unit,
    onNotificationPermissionHandled: () -> Unit,
    onAppThemeChange: (AppTheme) -> Unit,
    modifier: Modifier = Modifier,
    onProviderIconChange: (com.usagelimits.core.model.ProviderId, String) -> Unit = { _, _ -> },
    onStatusIconsChange: (Boolean) -> Unit = {},
    onPinnedChange: (accountId: String, pinned: Boolean) -> Unit = { _, _ -> },
    onOverviewCreditLayoutChange: (OverviewCreditLayout) -> Unit = {},
    onOverviewShowFirstChange: (OverviewShowFirst) -> Unit = {},
    onOverviewShowCreditsChange: (Boolean) -> Unit = {},
    onManageCredits: (() -> Unit)? = null,
    onTextFontChange: (TextFont) -> Unit = {},
    onFigureFontChange: (FigureFont) -> Unit = {},
    onAnimateClaudeCodeIconChange: (Boolean) -> Unit = {},
    /** The instant Overview orders by; the Claude provider row follows Overview's first Claude account. */
    nowMs: Long = System.currentTimeMillis(),
    onAlertPolicyChange: ((AlertPolicy) -> AlertPolicy) -> Unit = {},
    onShowCreditPinsOnLockScreenChange: (Boolean) -> Unit = {},
    onCliProxy: (() -> Unit)? = null,
) {
    var appearanceExpanded by rememberSaveable { mutableStateOf(true) }
    var overviewExpanded by rememberSaveable { mutableStateOf(true) }
    var thresholdsExpanded by rememberSaveable { mutableStateOf(false) }
    var diagnosticsExpanded by rememberSaveable { mutableStateOf(false) }
    var remindersExpanded by rememberSaveable { mutableStateOf(false) }
    var policyExpanded by rememberSaveable { mutableStateOf(false) }
    var backupExpanded by rememberSaveable { mutableStateOf(false) }
    val settings = state.settings
    val context = LocalContext.current
    // One permission flow for the screen: the notification card and the status icon section ask,
    // read and announce it the same way; the application observes eligibility for publication.
    val permission = rememberNotificationPermission(
        alreadyAsked = settings.notificationPermissionHandled,
        onAsked = onNotificationPermissionHandled,
    )

    LazyColumn(
        modifier = modifier
            .fillMaxSize()
            .background(UsageColors.Ground),
        contentPadding = androidx.compose.foundation.layout.PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        item { ScreenTitle(stringResource(R.string.settings_title), Modifier.semantics(mergeDescendants = true) { heading() }) }

        item(key = "appearance-heading") {
            SettingsDisclosure(R.string.settings_section_appearance, appearanceExpanded) { appearanceExpanded = !appearanceExpanded }
        }
        if (appearanceExpanded) {
            item(key = "appearance") { AppearanceSettings(settings, onTextFontChange, onFigureFontChange, onAppThemeChange) }
            item(key = "provider-icons") {
                // The first Claude account in unfiltered Overview order speaks for Claude's row; none is Idle.
                val claude = state.accounts.overviewOrder(settings.accountsManuallyOrdered, nowMs).firstOrNull { it.account.provider == ProviderId.CLAUDE }
                ProviderIconSettings(settings.providerIcons, claude?.snapshot.claudeCodeMoodAt(nowMs),
                    settings.animateClaudeCodeIcon, onAnimateClaudeCodeIconChange,
                    claudeAccountId = claude?.account?.localId, onChoose = onProviderIconChange)
            }
            item(key = "app-icon") { AppIconSettings() }
        }

        item(key = "display-heading") { SettingsHeading(R.string.settings_section_display) }
        item { DisplaySettings(settings.percentDisplay, onPercentDisplayChange) }
        item(key = "overview-heading") {
            SettingsDisclosure(R.string.settings_section_overview, overviewExpanded) { overviewExpanded = !overviewExpanded }
        }
        if (overviewExpanded) {
            item(key = "overview") {
                OverviewSettings(settings, onOverviewLayoutChange, onShowTier, onOverviewCreditLayoutChange,
                    onOverviewShowFirstChange, onOverviewShowCreditsChange, onManageCredits)
            }
        }

        item(key = "thresholds-heading") {
            SettingsDisclosure(R.string.settings_section_thresholds, thresholdsExpanded) { thresholdsExpanded = !thresholdsExpanded }
        }
        if (thresholdsExpanded) {
            item {
                UsageCard {
                    Text(
                        text = stringResource(R.string.settings_thresholds_note),
                        style = MaterialTheme.typography.bodyMedium,
                        color = UsageColors.Muted,
                    )
                    Spacer(Modifier.height(8.dp))
                    val healthyAbove = Severity.HEALTHY_ABOVE.toInt().toString()
                    val mediumAbove = Severity.MEDIUM_ABOVE.toInt().toString()
                    InfoRow(
                        stringResource(SeverityPalette.labelRes(Severity.HEALTHY)),
                        stringResource(R.string.settings_threshold_above, percentFigureText(healthyAbove)),
                        UsageColors.Positive,
                    )
                    InfoRow(
                        stringResource(SeverityPalette.labelRes(Severity.MEDIUM)),
                        stringResource(R.string.settings_threshold_range, mediumAbove, percentFigureText(healthyAbove)),
                        UsageColors.Warning,
                    )
                    InfoRow(
                        stringResource(SeverityPalette.labelRes(Severity.LOW)),
                        stringResource(R.string.settings_threshold_range, "1", percentFigureText(mediumAbove)),
                        UsageColors.Warning,
                    )
                    InfoRow(
                        stringResource(SeverityPalette.labelRes(Severity.EXHAUSTED)),
                        percentFigureText("0"),
                        UsageColors.Negative,
                    )
                }
            }
        }

        item { SettingsHeading(R.string.settings_section_sync) }
        item {
            UsageCard {
                Text(
                    text = stringResource(R.string.settings_interval_title),
                    style = MaterialTheme.typography.titleMedium,
                    color = UsageColors.Ink,
                )
                Spacer(Modifier.height(8.dp))
                SettingsSegments {
                    INTERVAL_CHOICES.forEach { minutes ->
                        Segment(
                            label = if (minutes >= 60) stringResource(R.string.countdown_hours, minutes / 60)
                                else stringResource(R.string.countdown_minutes, minutes),
                            selected = settings.syncIntervalMinutes == minutes,
                            onClick = { onSyncIntervalChange(minutes) },
                        )
                    }
                }
                Spacer(Modifier.height(8.dp))
                Text(
                    text = stringResource(R.string.settings_interval_subtitle),
                    style = MaterialTheme.typography.bodySmall,
                    color = UsageColors.Muted,
                )
            }
        }
        if (onCliProxy != null) item(key = "cliproxy") { SettingsLink(R.string.cliproxy_title, onCliProxy) }
        item(key = "diagnostics-heading") {
            SettingsDisclosure(R.string.settings_section_diagnostics, diagnosticsExpanded) { diagnosticsExpanded = !diagnosticsExpanded }
        }
        if (diagnosticsExpanded) {
            item(key = "sync-status") { SyncStatusSettings(state, nowMs) }
            item(key = "sync-diagnostics") {
                UsageCard {
                    InfoRow(stringResource(R.string.settings_diag_accounts), state.accountCount.toString())
                    InfoRow(stringResource(R.string.settings_diag_last_sync), diagnosticAge(state.lastUpdated, nowMs))
                    InfoRow(stringResource(R.string.settings_diag_last_attempt), diagnosticAge(state.diagnostics.lastSyncAttemptAt, nowMs))
                    InfoRow(stringResource(R.string.settings_diag_finished), diagnosticAge(state.diagnostics.lastSyncFinishedAt, nowMs))
                    InfoRow(stringResource(R.string.settings_diag_widgets_repainted), diagnosticAge(state.diagnostics.lastWidgetRefreshAt, nowMs))
                    Spacer(Modifier.height(8.dp))
                    Text(
                        text = stringResource(R.string.settings_diag_note),
                        style = MaterialTheme.typography.bodySmall,
                        color = UsageColors.Muted,
                    )
                }
            }
            item(key = "background-refresh") { BackgroundRefreshCard() }
        }

        item { SettingsHeading(R.string.settings_section_notifications) }
        item { NotificationPermissionSettings(permission) }
        item {
            // The thresholds stay on remaining (the same two crossings); only their wording
            // follows the display mode, so the toggles read in the numbers the user is watching.
            val used = settings.percentDisplay == PercentDisplay.USED
            val first = percentFigureText(if (used) "80" else "20")
            val second = percentFigureText(if (used) "90" else "10")
            UsageCard {
                ToggleRow(
                    title = stringResource(
                        if (used) R.string.settings_notify_above_used_title else R.string.settings_notify_below_left_title,
                        first,
                    ),
                    subtitle = stringResource(
                        if (used) R.string.settings_notify_first_used_subtitle else R.string.settings_notify_first_left_subtitle,
                    ),
                    checked = settings.notifyBelow20Percent,
                    onChange = onNotifyBelow20,
                )
                RuleDivider()
                ToggleRow(
                    title = stringResource(
                        if (used) R.string.settings_notify_above_used_title else R.string.settings_notify_below_left_title,
                        second,
                    ),
                    subtitle = stringResource(R.string.settings_notify_second_subtitle, first),
                    checked = settings.notifyBelow10Percent,
                    onChange = onNotifyBelow10,
                )
                RuleDivider()
                ToggleRow(
                    title = stringResource(R.string.settings_notify_exhausted_title),
                    subtitle = stringResource(R.string.settings_notify_exhausted_subtitle),
                    checked = settings.notifyOnExhausted,
                    onChange = onNotifyExhausted,
                )
            }
        }
        item(key = "reminders-heading") {
            SettingsDisclosure(R.string.settings_reminders, remindersExpanded) { remindersExpanded = !remindersExpanded }
        }
        if (remindersExpanded) {
            item(key = "reminders") {
                UsageCard {
                    ToggleRow(
                        title = stringResource(R.string.settings_notify_reset_credit_title),
                        subtitle = stringResource(R.string.settings_notify_reset_credit_subtitle),
                        checked = settings.notifyOnResetCreditAvailable,
                        onChange = onNotifyResetCredit,
                    )
                    RuleDivider()
                    ToggleRow(
                        title = stringResource(R.string.settings_notify_reset_approaching_title),
                        subtitle = pluralStringResource(
                            R.plurals.settings_notify_reset_approaching_subtitle,
                            settings.resetApproachingMinutes,
                            settings.resetApproachingMinutes,
                        ),
                        checked = settings.notifyOnResetApproaching,
                        onChange = onNotifyResetApproaching,
                    )
                    RuleDivider()
                    ToggleRow(
                        title = stringResource(R.string.settings_notify_credit_expiring_title),
                        subtitle = stringResource(R.string.settings_notify_credit_expiring_subtitle),
                        checked = settings.notifyOnResetCreditExpiring,
                        onChange = onNotifyCreditExpiring,
                    )
                    RuleDivider()
                    ToggleRow(
                        title = stringResource(R.string.settings_notify_auth_expired_title),
                        subtitle = stringResource(R.string.settings_notify_auth_expired_subtitle),
                        checked = settings.notifyOnAuthExpired,
                        onChange = onNotifyAuthExpired,
                    )
                }
            }
        }
        item(key = "policy-heading") {
            SettingsDisclosure(R.string.settings_alert_rules, policyExpanded) { policyExpanded = !policyExpanded }
        }
        if (policyExpanded) {
            item(key = "alert-policy") { AlertPolicySettings(state, onAlertPolicyChange) }
        }

        item { SettingsHeading(R.string.settings_section_status_icons) }
        item {
            StatusIconSettings(
                enabled = settings.statusIconsEnabled,
                pinnedAccountIds = settings.pinnedAccountIds,
                pendingPins = state.pendingPins,
                accounts = state.accounts,
                credits = state.credits,
                showCreditPinsOnLockScreen = settings.showCreditPinsOnLockScreen,
                onShowCreditPinsOnLockScreenChange = onShowCreditPinsOnLockScreenChange,
                permission = permission,
                onEnabledChange = onStatusIconsChange,
                onPinnedChange = onPinnedChange,
            )
        }

        item(key = "backup-heading") {
            SettingsDisclosure(R.string.settings_backup_restore, backupExpanded) { backupExpanded = !backupExpanded }
        }
        if (backupExpanded) {
            item(key = "backup") { BackupSettings(state) }
        }
        item {
            TextAction("GitHub · ZepiGit", {
                context.startFirstAvailable(Intent(Intent.ACTION_VIEW, Uri.parse("https://github.com/ZepiGit")))
            }, color = UsageColors.Muted)
        }
    }
}

@Composable
internal fun SettingsHeading(@StringRes title: Int) {
    SectionHeader(stringResource(title), Modifier.semantics { heading() })
}

@Composable
internal fun SettingsDisclosure(@StringRes title: Int, expanded: Boolean, onClick: () -> Unit) {
    val state = stringResource(if (expanded) R.string.settings_expanded else R.string.settings_collapsed)
    UsageCard(
        modifier = Modifier.semantics {
            heading()
            stateDescription = state
        },
        onClick = onClick,
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(stringResource(title), Modifier.weight(1f), style = MaterialTheme.typography.titleMedium, color = UsageColors.Ink)
            Icon(AppIcons.ChevronRight, null, Modifier.size(20.dp).rotate(if (expanded) -90f else 90f), tint = UsageColors.Muted)
        }
    }
}

/** Opens a settings page of its own. */
@Composable
private fun SettingsLink(@StringRes title: Int, onClick: () -> Unit) {
    UsageCard(onClick = onClick) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(stringResource(title), Modifier.weight(1f), style = MaterialTheme.typography.titleMedium, color = UsageColors.Ink)
            Icon(AppIcons.ChevronRight, null, Modifier.size(20.dp), tint = UsageColors.Muted)
        }
    }
}

/**
 * "37m ago" for a timestamp the diagnostics show, "Never" for none.
 *
 * Its own strings rather than [Countdown.freshnessLabel] with the "Updated" stripped off: cutting a
 * prefix only works in the one language it was written for.
 */
@Composable
private fun diagnosticAge(at: Long?, nowMs: Long): String {
    if (at == null) return stringResource(R.string.settings_diag_never)
    val age = nowMs - at
    if (age < 60_000) return stringResource(R.string.settings_diag_just_now)
    return stringResource(R.string.settings_diag_ago, Countdown.format(age, rememberCountdownTexts()))
}

/**
 * What the device lets this app do in the background, and where to change it.
 *
 * The widgets can only be as current as the background refresh the device allows. A phone
 * that has put the app in a rare standby bucket or restricted its background use defers the
 * refresh by hours, and the one place that could say so was silent: the app showed fresh
 * numbers whenever it was opened, the home screen showed the day the widget was placed, and
 * nothing named the cause. This card does.
 */
@Composable
private fun BackgroundRefreshCard() {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var restrictions by remember(context) { mutableStateOf(BackgroundRestrictions.read(context)) }
    DisposableEffect(lifecycle, context) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                restrictions = BackgroundRestrictions.read(context)
            }
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    UsageCard {
        Text(
            text = stringResource(R.string.settings_background_title),
            style = MaterialTheme.typography.titleMedium,
            color = UsageColors.Ink,
        )
        Spacer(Modifier.height(4.dp))
        Text(
            text = stringResource(R.string.settings_background_body),
            style = MaterialTheme.typography.bodyMedium,
            color = UsageColors.Muted,
        )
        Spacer(Modifier.height(8.dp))
        InfoRow(
            stringResource(R.string.settings_background_use),
            stringResource(
                if (restrictions.backgroundRestricted) R.string.settings_background_restricted
                else R.string.settings_background_allowed,
            ),
        )
        InfoRow(
            stringResource(R.string.settings_battery_optimisation),
            stringResource(
                if (restrictions.batteryOptimised) R.string.settings_battery_on else R.string.settings_battery_off,
            ),
        )
        restrictions.standbyBucket?.let { bucket ->
            InfoRow(stringResource(R.string.settings_standby_bucket), stringResource(standbyBucketRes(bucket)))
        }
        if (restrictions.severe) {
            Spacer(Modifier.height(8.dp))
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                val body = MaterialTheme.typography.bodyMedium
                val lineHeight = with(LocalDensity.current) { body.lineHeight.toDp() }
                Dot(UsageColors.Warning, Modifier.padding(top = dotTopPadding(lineHeight)))
                Text(
                    text = stringResource(R.string.settings_background_held_back),
                    style = body,
                    color = UsageColors.Muted,
                )
            }
        }
        Spacer(Modifier.height(12.dp))
        OutlineButton(stringResource(R.string.settings_open_battery_settings), { openBatterySettings(context) })
    }
}

@StringRes
private fun standbyBucketRes(bucket: BackgroundRestrictions.StandbyBucket): Int = when (bucket) {
    BackgroundRestrictions.StandbyBucket.ACTIVE -> R.string.settings_standby_active
    BackgroundRestrictions.StandbyBucket.WORKING_SET -> R.string.settings_standby_working_set
    BackgroundRestrictions.StandbyBucket.FREQUENT -> R.string.settings_standby_frequent
    BackgroundRestrictions.StandbyBucket.RARE -> R.string.settings_standby_rare
    BackgroundRestrictions.StandbyBucket.RESTRICTED -> R.string.settings_standby_restricted
    BackgroundRestrictions.StandbyBucket.UNKNOWN -> R.string.settings_standby_unknown
}

/**
 * The system's battery-optimisation list, falling back to this app's details page.
 *
 * The list screen needs no permission. The per-app exemption dialog does, and asking for it
 * is a Play policy matter for an app whose background work is a quota check.
 */
private fun openBatterySettings(context: Context) {
    val list = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
    val details = Intent(
        Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
        Uri.fromParts("package", context.packageName, null),
    )
    context.startFirstAvailable(list, details)
}

@Composable
private fun InfoRow(label: String, value: String, marker: Color? = null) {
    FlowRow(
        Modifier.fillMaxWidth().padding(vertical = 4.dp).semantics(mergeDescendants = true) {},
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalArrangement = Arrangement.spacedBy(4.dp),
        itemVerticalAlignment = Alignment.CenterVertically,
    ) {
        Row(
            Modifier.padding(end = 12.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (marker != null) Dot(marker)
            Text(label, style = MaterialTheme.typography.bodyMedium, color = UsageColors.Ink)
        }
        Text(value, style = MaterialTheme.typography.bodyMedium.copy(fontFeatureSettings = "tnum"), color = UsageColors.Muted)
    }
}
