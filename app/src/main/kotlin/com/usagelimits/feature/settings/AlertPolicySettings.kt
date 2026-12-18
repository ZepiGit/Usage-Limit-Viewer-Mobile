package com.usagelimits.feature.settings

import android.app.TimePickerDialog
import android.text.format.DateFormat
import androidx.annotation.StringRes
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.usagelimits.R
import com.usagelimits.core.model.CreditProviderId
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.notifications.AlertPolicy
import com.usagelimits.feature.UsageUiState
import com.usagelimits.ui.AppIcons
import com.usagelimits.ui.components.RuleDivider
import com.usagelimits.ui.components.ToggleRow
import com.usagelimits.ui.components.UsageCard
import com.usagelimits.ui.theme.UsageColors
import java.time.LocalTime
import java.time.format.DateTimeFormatter

@Composable
internal fun AlertPolicySettings(state: UsageUiState, onChange: ((AlertPolicy) -> AlertPolicy) -> Unit) {
    val policy = state.settings.alertPolicy
    var providersExpanded by rememberSaveable { mutableStateOf(false) }
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        UsageCard {
            ToggleRow(
                title = stringResource(R.string.alertui_low_credit),
                subtitle = stringResource(R.string.alertui_low_help),
                checked = policy.notifyOnLowCredit,
                onChange = { enabled -> onChange { it.copy(notifyOnLowCredit = enabled) } },
            )
            RuleDivider()
            ToggleRow(
                title = stringResource(R.string.alertui_quiet_hours),
                subtitle = stringResource(R.string.alertui_quiet_help),
                checked = policy.quietHoursEnabled,
                onChange = { enabled -> onChange { it.copy(quietHoursEnabled = enabled) } },
            )
            if (policy.quietHoursEnabled) {
                QuietTime(R.string.alertui_quiet_start, policy.quietStartMinute) { minute ->
                    onChange { it.copy(quietStartMinute = minute) }
                }
                QuietTime(R.string.alertui_quiet_end, policy.quietEndMinute) { minute ->
                    onChange { it.copy(quietEndMinute = minute) }
                }
                if (policy.quietStartMinute == policy.quietEndMinute) {
                    Text(
                        stringResource(R.string.alertui_same_time),
                        Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                        style = MaterialTheme.typography.bodySmall, color = UsageColors.Warning,
                    )
                }
            }
        }
        Text(stringResource(R.string.alertui_rules_help), style = MaterialTheme.typography.bodySmall, color = UsageColors.Muted)
        SettingsDisclosure(R.string.alertui_providers, providersExpanded) { providersExpanded = !providersExpanded }
        if (providersExpanded) {
            UsageCard {
                RulesHeading(R.string.alertui_usage_providers)
                ProviderId.entries.forEach { provider ->
                    ProviderRule(provider.displayName, provider.id, policy, onChange)
                }
                RuleDivider()
                RulesHeading(R.string.alertui_credit_providers)
                CreditProviderId.entries.forEach { provider ->
                    ProviderRule(provider.displayName, "credit:${provider.id}", policy, onChange)
                }
            }
        }
        if (state.accounts.isNotEmpty()) {
            UsageCard {
                RulesHeading(R.string.alertui_usage_accounts)
                state.accounts.forEach { usage ->
                    val account = usage.account
                    key(account.localId) {
                        val label = stringResource(R.string.alertui_account, account.provider.displayName, account.label)
                        AccountRule(label, account.localId, policy, onChange)
                        if (account.localId in state.settings.mutedAccountIds) {
                            Text(stringResource(R.string.alertui_muted), Modifier.padding(bottom = 8.dp),
                                style = MaterialTheme.typography.bodySmall, color = UsageColors.Muted)
                        }
                    }
                }
            }
        }
        if (state.credits.isNotEmpty()) {
            UsageCard {
                RulesHeading(R.string.alertui_credit_accounts)
                state.credits.forEach { entry ->
                    key(entry.id) {
                        val label = stringResource(R.string.alertui_account, entry.account.provider.displayName, entry.account.label)
                        AccountRule(label, "credit:${entry.id}", policy, onChange)
                    }
                }
            }
        }
    }
}

@Composable
private fun QuietTime(@StringRes title: Int, minute: Int, onChange: (Int) -> Unit) {
    val context = LocalContext.current
    val locale = LocalConfiguration.current.locales[0]
    val use24Hours = DateFormat.is24HourFormat(context)
    val label = stringResource(title)
    val clock = remember(minute, locale, use24Hours) {
        val pattern = DateFormat.getBestDateTimePattern(locale, if (use24Hours) "Hm" else "hm")
        LocalTime.of(minute / 60, minute % 60).format(DateTimeFormatter.ofPattern(pattern, locale))
    }
    var editing by rememberSaveable { mutableStateOf(false) }
    RuleDivider()
    PolicyRow(label, clock) { editing = true }
    if (editing) {
        val commit by rememberUpdatedState(onChange)
        DisposableEffect(context, use24Hours) {
            val picker = TimePickerDialog(context, { _, hour, minutes -> commit(hour * 60 + minutes) },
                minute / 60, minute % 60, use24Hours)
            picker.setTitle(label)
            picker.setOnDismissListener { editing = false }
            picker.show()
            onDispose {
                picker.setOnDismissListener(null)
                picker.dismiss()
            }
        }
    }
}

@Composable
private fun RulesHeading(@StringRes title: Int) {
    Text(
        stringResource(title), Modifier.padding(vertical = 8.dp).semantics { heading() },
        style = MaterialTheme.typography.titleMedium, color = UsageColors.Ink,
    )
}

@Composable
private fun ProviderRule(label: String, id: String, policy: AlertPolicy, onChange: ((AlertPolicy) -> AlertPolicy) -> Unit) {
    RulePicker(label, R.string.alertui_default, policy.providerOverrides[id]) { value ->
        onChange { it.copy(providerOverrides = it.providerOverrides.updated(id, value)) }
    }
}

@Composable
private fun AccountRule(label: String, id: String, policy: AlertPolicy, onChange: ((AlertPolicy) -> AlertPolicy) -> Unit) {
    RulePicker(label, R.string.alertui_inherit, policy.accountOverrides[id]) { value ->
        onChange { it.copy(accountOverrides = it.accountOverrides.updated(id, value)) }
    }
}

private fun Map<String, Boolean>.updated(key: String, value: Boolean?): Map<String, Boolean> =
    if (value == null) this - key else this + (key to value)

@Composable
private fun RulePicker(label: String, @StringRes inherited: Int, value: Boolean?, onChange: (Boolean?) -> Unit) {
    var expanded by remember { mutableStateOf(false) }
    fun title(option: Boolean?) = when (option) {
        null -> inherited
        true -> R.string.alertui_allow
        false -> R.string.alertui_block
    }
    RuleDivider()
    Box {
        PolicyRow(label, stringResource(title(value))) { expanded = true }
        DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }, containerColor = UsageColors.Raised) {
            for (option in listOf(null, true, false)) {
                DropdownMenuItem(
                    text = { Text(stringResource(title(option)), color = UsageColors.Ink) },
                    leadingIcon = { RadioButton(selected = option == value, onClick = null) },
                    modifier = Modifier.semantics { selected = option == value },
                    onClick = {
                        expanded = false
                        onChange(option)
                    },
                )
            }
        }
    }
}

@Composable
private fun PolicyRow(label: String, value: String, onClick: () -> Unit) {
    Row(
        Modifier.fillMaxWidth()
            .clickable(role = Role.Button, onClickLabel = stringResource(R.string.action_choose), onClick = onClick)
            .heightIn(min = 48.dp).padding(vertical = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(label, style = MaterialTheme.typography.titleSmall, color = UsageColors.Ink)
            Text(value, style = MaterialTheme.typography.bodySmall, color = UsageColors.Muted)
        }
        Icon(AppIcons.ChevronRight, null, Modifier.size(20.dp).rotate(90f), tint = UsageColors.Muted)
    }
}
