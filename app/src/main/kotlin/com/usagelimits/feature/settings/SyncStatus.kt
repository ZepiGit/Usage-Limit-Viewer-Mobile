package com.usagelimits.feature.settings

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.usagelimits.R
import com.usagelimits.core.database.AccountUsage
import com.usagelimits.core.model.CreditEntry
import com.usagelimits.core.model.CreditStatus
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.sync.RATE_LIMITED_PAUSE_MESSAGE
import com.usagelimits.core.sync.RateLimitCooldown
import com.usagelimits.core.time.Countdown
import com.usagelimits.feature.UsageUiState
import com.usagelimits.feature.accounts.signInMessage
import com.usagelimits.feature.overview.RefreshEstimate
import com.usagelimits.ui.components.RuleDivider
import com.usagelimits.ui.components.UsageCard
import com.usagelimits.ui.theme.UsageColors
import java.time.ZoneId

@Composable
internal fun SyncStatusSettings(state: UsageUiState, nowMs: Long) {
    if (state.accounts.isEmpty() && state.credits.isEmpty()) return
    val interval = state.settings.syncIntervalMinutes
    val zone = ZoneId.systemDefault()
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        SettingsHeading(R.string.refresh_by_account)
        UsageCard {
            state.accounts.forEachIndexed { index, usage ->
                if (index > 0) RuleDivider(Modifier.padding(vertical = 12.dp))
                val account = usage.account
                SyncStatusRow(account.provider.displayName, account.maskedEmail ?: account.label,
                    usageSyncStatus(usage, nowMs, interval, zone))
            }
            state.credits.forEachIndexed { index, entry ->
                if (index > 0 || state.accounts.isNotEmpty()) RuleDivider(Modifier.padding(vertical = 12.dp))
                SyncStatusRow(entry.account.provider.displayName, entry.account.label,
                    creditSyncStatusText(entry, nowMs, interval, zone))
            }
            Spacer(Modifier.height(12.dp))
            Text(stringResource(R.string.refresh_timing_note), style = MaterialTheme.typography.bodySmall,
                color = UsageColors.Muted)
        }
    }
}

@Composable
private fun SyncStatusRow(provider: String, label: String, text: String) {
    Column(Modifier.semantics(mergeDescendants = true) {}, verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(if (label == provider) provider else stringResource(R.string.refresh_account_name, provider, label),
            style = MaterialTheme.typography.titleSmall, color = UsageColors.Ink)
        Text(text, style = MaterialTheme.typography.bodySmall, color = UsageColors.Muted)
    }
}

@Composable
internal fun usageSyncStatus(usage: AccountUsage, nowMs: Long, syncIntervalMinutes: Int, zone: ZoneId): String =
    syncStatusText(usage.measurementAt, usage.snapshot?.lastAttemptAt, usage.backgroundNotBefore,
        nowMs, syncIntervalMinutes, zone, usage.snapshot?.status)

@Composable
internal fun CreditSyncStatus(entry: CreditEntry, nowMs: Long, syncIntervalMinutes: Int) {
    Text(creditSyncStatusText(entry, nowMs, syncIntervalMinutes, ZoneId.systemDefault()),
        style = MaterialTheme.typography.bodySmall, color = UsageColors.Muted)
}

@Composable
private fun creditSyncStatusText(entry: CreditEntry, nowMs: Long, syncIntervalMinutes: Int, zone: ZoneId): String =
    syncStatusText(entry.lastSuccessfulSync, entry.lastAttemptAt, entry.backgroundNotBefore,
        nowMs, syncIntervalMinutes, zone, if (entry.snapshot?.status == CreditStatus.FAILED) SnapshotStatus.FAILED else null)

@Composable
internal fun creditStatusMessage(entry: CreditEntry, nowMs: Long): String? {
    val error = entry.snapshot?.error ?: return null
    return if (error == RATE_LIMITED_PAUSE_MESSAGE &&
        !RateLimitCooldown.shouldSkip(true, { nowMs }) { entry.backgroundNotBefore }
    ) stringResource(R.string.refresh_previous_limit) else signInMessage(entry.account.provider, error)
}

@Composable
private fun syncStatusText(
    success: Long?, attempt: Long?, notBefore: Long?, nowMs: Long, interval: Int, zone: ZoneId, status: SnapshotStatus?,
): String {
    val locale = LocalConfiguration.current.locales[0]
    val never = stringResource(R.string.settings_diag_never)
    fun stamp(time: Long?) = time?.let { Countdown.asOfStamp(it, zone, locale, nowMs) } ?: never
    val estimate = RefreshEstimate(attempt, interval, notBefore, nowMs)
    val updated = stamp(success)
    val tried = if (attempt == success) updated else stamp(attempt)
    val next = when {
        estimate.nextAt != null -> stringResource(R.string.refresh_estimated, stamp(estimate.nextAt))
        attempt != null -> stringResource(R.string.refresh_due)
        else -> stringResource(R.string.refresh_pending)
    }
    val pause = estimate.cooldownUntil?.let { stringResource(R.string.refresh_cooldown, stamp(it)) }
    val successLine = stringResource(R.string.refresh_success, updated)
    val attemptLine = stringResource(when (status) {
        SnapshotStatus.FAILED -> R.string.refresh_attempt_failed
        SnapshotStatus.PARTIAL -> R.string.refresh_attempt_partial
        SnapshotStatus.OK, null -> R.string.refresh_attempt
    }, tried)
    return buildString {
        appendLine(successLine)
        appendLine(attemptLine)
        append(next)
        if (pause != null) append('\n').append(pause)
    }
}
