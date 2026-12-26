package com.usagelimits.feature.settings

import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.usagelimits.R
import com.usagelimits.core.database.AccountUsage
import com.usagelimits.core.model.CreditEntry
import com.usagelimits.core.model.MAX_PINNED_ACCOUNTS
import com.usagelimits.core.model.creditPinId
import com.usagelimits.core.model.pinnedAccountIds as pinsInUse
import com.usagelimits.core.model.title
import com.usagelimits.ui.components.OutlineButton
import com.usagelimits.ui.components.RuleDivider
import com.usagelimits.ui.components.ToggleRow
import com.usagelimits.ui.components.UsageCard
import com.usagelimits.ui.theme.UsageColors

/**
 * Status bar icons share one limit across usage and credit accounts. Showing pinned balances
 * on the lock screen requires an additional opt-in.
 *
 * State in, events out: [onEnabledChange] reports the switch, [onPinnedChange] one account and
 * whether it should be pinned; the change is applied to the stored pins when its turn comes. The
 * order the icons show in is the app's account order, decided where they are published.
 *
 * [pendingPins] are changes made but not stored yet, while earlier changes are still published.
 * The toggles show them at once and count them against the limit, so a toggle does not spring
 * back under the finger and a fourth pin cannot be tapped while three are waiting.
 *
 * At most [MAX_PINNED_ACCOUNTS] can be pinned. With that many pinned, the section says so and the
 * toggles of the other accounts are disabled, so a fourth pin is refused here, before it is
 * stored. The note under the list states what Android decides on its own.
 *
 * Turning the switch on while notifications are not allowed asks through [permission], the
 * same flow the notification card uses. The switch itself is stored either way; once the
 * permission is given, the application observer publishes the cached state and the icons appear.
 * The section says, politely announced, whether icons can be shown. When only the "Status bar icons"
 * category is switched off in Android, it says so and leads to that category's settings;
 * switching it on there shows the icons on return, the same way a grant does.
 */
@Composable
internal fun StatusIconSettings(
    enabled: Boolean,
    pinnedAccountIds: List<String>,
    pendingPins: Map<String, Boolean>,
    accounts: List<AccountUsage>,
    credits: List<CreditEntry>,
    showCreditPinsOnLockScreen: Boolean,
    onShowCreditPinsOnLockScreenChange: (Boolean) -> Unit,
    permission: NotificationPermissionState,
    onEnabledChange: (Boolean) -> Unit,
    onPinnedChange: (accountId: String, pinned: Boolean) -> Unit,
) {
    UsageCard {
        ToggleRow(
            title = stringResource(R.string.settings_status_icons_switch),
            subtitle = stringResource(R.string.settings_status_icons_subtitle),
            checked = enabled,
            onChange = { on ->
                onEnabledChange(on)
                if (on && !permission.allowed) permission.request()
            },
        )
        val showable = permission.allowed && !permission.statusIconsBlocked
        Text(
            stringResource(when {
                !permission.allowed -> R.string.settings_status_icons_blocked
                permission.statusIconsBlocked -> R.string.settings_status_icons_category_blocked
                else -> R.string.settings_status_icons_allowed
            }),
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
            style = MaterialTheme.typography.bodyMedium,
            color = if (showable) UsageColors.Muted else UsageColors.Warning,
        )
        // Notifications as a whole are the notification card's to fix; a category switched off
        // on its own is fixed in its own settings, which alerts do not share.
        if (permission.allowed && permission.statusIconsBlocked) {
            Spacer(Modifier.height(12.dp))
            OutlineButton(
                stringResource(R.string.settings_status_icons_open_category),
                onClick = permission::openStatusIconSettings,
            )
        }
        if (enabled) {
            // The pins in use, as the icons show them: more than the limit can be stored after a hidden
            // account came back. Changes still waiting to be stored count, accounts that are gone do not.
            val pinned = pinsInUse(
                enabled = true,
                pinned = pinnedAccountIds.filter { pendingPins[it] != false } + pendingPins.filterValues { it }.keys,
                usageAccountIds = accounts.map { it.account.localId },
                creditAccountIds = credits.map { it.id },
            )
            val full = pinned.size >= MAX_PINNED_ACCOUNTS
            RuleDivider(Modifier.padding(vertical = 12.dp))
            Text(
                stringResource(R.string.settings_status_icons_choose),
                modifier = Modifier.semantics { heading() },
                style = MaterialTheme.typography.titleMedium,
                color = UsageColors.Ink,
            )
            Spacer(Modifier.height(4.dp))
            Text(
                stringResource(R.string.settings_status_icons_pinned_count, pinned.size, MAX_PINNED_ACCOUNTS),
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                style = MaterialTheme.typography.bodyMedium,
                color = UsageColors.Muted,
            )
            Spacer(Modifier.height(8.dp))
            if (accounts.isEmpty() && credits.isEmpty()) {
                Text(
                    stringResource(R.string.settings_status_icons_no_accounts),
                    style = MaterialTheme.typography.bodyMedium,
                    color = UsageColors.Muted,
                )
            }
            accounts.forEach { usage ->
                RuleDivider()
                val account = usage.account
                PinRow(account.label, account.title(), account.label, account.localId in pinned, full) {
                    onPinnedChange(account.localId, it)
                }
            }
            if (credits.isNotEmpty()) {
                val kind = stringResource(R.string.androidpins_settings_credit_balance)
                credits.forEach { entry ->
                    RuleDivider()
                    val id = creditPinId(entry.id)
                    val label = entry.account.label
                    val provider = entry.account.provider.displayName
                    PinRow(label, "$provider · $kind", "$label · $provider · $kind", id in pinned, full) {
                        onPinnedChange(id, it)
                    }
                }
                RuleDivider()
                ToggleRow(
                    title = stringResource(R.string.androidpins_lock_screen_title),
                    subtitle = stringResource(R.string.androidpins_lock_screen_subtitle),
                    checked = showCreditPinsOnLockScreen,
                    onChange = onShowCreditPinsOnLockScreenChange,
                )
            }
        }
        Spacer(Modifier.height(8.dp))
        Text(
            stringResource(R.string.settings_status_icons_note),
            style = MaterialTheme.typography.bodySmall,
            color = UsageColors.Faint,
        )
    }
}

@Composable
private fun PinRow(
    label: String,
    subtitle: String,
    spokenLabel: String,
    pinned: Boolean,
    full: Boolean,
    onChange: (Boolean) -> Unit,
) {
    ToggleRow(
        title = label,
        subtitle = subtitle,
        checked = pinned,
        onChange = onChange,
        description = if (full && !pinned) {
            stringResource(R.string.settings_status_icons_pin_full, spokenLabel, MAX_PINNED_ACCOUNTS)
        } else {
            stringResource(R.string.settings_status_icons_pin, spokenLabel)
        },
        enabled = pinned || !full,
    )
}
