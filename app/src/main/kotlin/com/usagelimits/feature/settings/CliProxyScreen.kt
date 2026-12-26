package com.usagelimits.feature.settings

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.autofill.ContentDataType
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDataType
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import com.usagelimits.R
import com.usagelimits.core.cliproxy.CliProxyAccountEntry
import com.usagelimits.core.cliproxy.CliProxyOutcome
import com.usagelimits.core.cliproxy.CliProxyState
import com.usagelimits.core.time.Countdown
import com.usagelimits.ui.NoAutofill
import com.usagelimits.ui.PrivateTextInput
import com.usagelimits.ui.SecureWindow
import com.usagelimits.ui.components.ErrorBlock
import com.usagelimits.ui.components.InkButton
import com.usagelimits.ui.components.LedgerField
import com.usagelimits.ui.components.OutlineButton
import com.usagelimits.ui.components.RuleDivider
import com.usagelimits.ui.components.ScreenTitle
import com.usagelimits.ui.components.Spinner
import com.usagelimits.ui.components.UsageCard
import com.usagelimits.ui.theme.UsageColors
import java.time.ZoneId

private val Announced = Modifier.semantics { liveRegion = LiveRegionMode.Polite }

/** Connects one CLIProxyAPI server and shows what the app reads through it. */
@Composable
internal fun CliProxyScreen(
    model: CliProxyViewModel,
    nowMs: Long,
    modifier: Modifier = Modifier,
    zone: ZoneId = ZoneId.systemDefault(),
) {
    val state = model.state.collectAsState().value
    var confirmRemove by remember { mutableStateOf(false) }
    Column(
        modifier = modifier
            .fillMaxSize()
            .background(UsageColors.Ground)
            .verticalScroll(rememberScrollState())
            .padding(16.dp)
            .imePadding(),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        ScreenTitle(stringResource(R.string.cliproxy_title), Modifier.semantics(mergeDescendants = true) { heading() })
        val address = state?.address
        when {
            state == null -> {
                val loading = stringResource(R.string.cliproxy_loading)
                Spinner(Modifier.semantics { contentDescription = loading })
            }
            address == null -> {
                Text(stringResource(R.string.cliproxy_intro),
                    style = MaterialTheme.typography.bodyMedium, color = UsageColors.Muted)
                Credentials(model, changing = false)
            }
            else -> {
                LaunchedEffect(state.keyUnavailable) {
                    if (state.keyUnavailable && !model.editing) model.startEditing(address)
                }
                Server(model, state, address, nowMs, zone)
                if (model.editing) Credentials(model, changing = true)
                Accounts(model, state)
                OutlineButton(stringResource(R.string.cliproxy_remove), { confirmRemove = true },
                    Modifier.padding(top = 24.dp).fillMaxWidth(), enabled = !model.busy, color = UsageColors.NegativeText)
            }
        }
    }
    if (confirmRemove) {
        AlertDialog(
            onDismissRequest = { confirmRemove = false },
            containerColor = UsageColors.Raised,
            title = { Text(stringResource(R.string.cliproxy_remove_title), style = MaterialTheme.typography.titleMedium, color = UsageColors.Ink) },
            text = {
                Text(stringResource(R.string.cliproxy_remove_body), Modifier.verticalScroll(rememberScrollState()),
                    color = UsageColors.Muted)
            },
            confirmButton = {
                TextButton(onClick = {
                    confirmRemove = false
                    model.removeServer()
                }) { Text(stringResource(R.string.account_remove_confirm), color = UsageColors.NegativeText) }
            },
            dismissButton = {
                TextButton(onClick = { confirmRemove = false }) {
                    Text(stringResource(R.string.action_cancel), color = UsageColors.Muted)
                }
            },
        )
    }
}

/**
 * The address and the key. The key is plain composition state: it is gone when the fields close,
 * when the page leaves and when the activity is recreated, and it is never saved.
 */
@Composable
private fun Credentials(model: CliProxyViewModel, changing: Boolean) {
    SecureWindow()
    NoAutofill()
    var managementKey by remember { mutableStateOf("") }
    var submissions by remember { mutableIntStateOf(0) }
    UsageCard {
        Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
            // Until it is refused, a typed address can contain a password.
            PrivateTextInput {
                LedgerField(
                    label = stringResource(R.string.cliproxy_address), value = model.address,
                    onValueChange = { model.address = it }, enabled = !model.busy,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, autoCorrectEnabled = false),
                    fieldModifier = Modifier.testTag("cliproxy-address"),
                )
            }
            // A new field per submission: the old one's undo history still holds the key.
            key(submissions) {
                PrivateTextInput {
                    LedgerField(
                        label = stringResource(R.string.cliproxy_key), value = managementKey,
                        onValueChange = { managementKey = it }, enabled = !model.busy,
                        supporting = if (changing) stringResource(R.string.cliproxy_change_hint) else null,
                        visualTransformation = PasswordVisualTransformation(),
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false),
                        fieldModifier = Modifier.testTag("cliproxy-key")
                            .semantics { contentDataType = ContentDataType.None },
                    )
                }
            }
            Progress(model)
            InkButton(stringResource(R.string.cliproxy_connect), {
                val entered = managementKey
                managementKey = ""
                submissions++
                model.connect(entered, keepKey = { managementKey = entered })
            }, Modifier.fillMaxWidth(), enabled = !model.busy)
        }
    }
}

@Composable
private fun Server(model: CliProxyViewModel, state: CliProxyState, address: String, nowMs: Long, zone: ZoneId) {
    SettingsHeading(R.string.cliproxy_server)
    UsageCard {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(address, style = MaterialTheme.typography.titleMedium, color = UsageColors.Ink)
            Column(Announced, verticalArrangement = Arrangement.spacedBy(4.dp)) {
                val notice = state.outcome?.notice()
                if (state.keyUnavailable) {
                    Notice(CliProxyNotice(R.string.cliproxy_error_key_unreadable), UsageColors.Negative)
                } else if (notice != null) {
                    Notice(notice, if (state.outcome == CliProxyOutcome.INCOMPLETE) UsageColors.Warning else UsageColors.Negative)
                } else {
                    Text(stringResource(if (state.outcome == null) R.string.cliproxy_not_checked else R.string.cliproxy_connected),
                        style = MaterialTheme.typography.bodyMedium, color = UsageColors.Ink)
                }
                if (!state.keyUnavailable && state.held && state.outcome == CliProxyOutcome.KEY_REJECTED) {
                    SmallText(stringResource(R.string.cliproxy_held))
                }
                state.checkedAt?.let {
                    val stamp = Countdown.asOfStamp(it, zone, LocalConfiguration.current.locales[0], nowMs)
                    SmallText(stringResource(R.string.cliproxy_last_check, stamp))
                }
            }
            // While the fields are open, the progress stands beside their button.
            if (!model.editing) Progress(model)
            // It tests what is stored. What is typed in the open fields is tested by connecting.
            OutlineButton(stringResource(R.string.cliproxy_test), model::test, Modifier.fillMaxWidth(),
                enabled = !model.busy && !model.editing)
            OutlineButton(
                stringResource(if (model.editing) R.string.cliproxy_keep else R.string.cliproxy_change),
                { if (model.editing) model.stopEditing() else model.startEditing(address) },
                Modifier.fillMaxWidth(), enabled = !model.busy,
            )
        }
    }
}

@Composable
private fun Accounts(model: CliProxyViewModel, state: CliProxyState) {
    val (removed, listed) = state.accounts.partition { it.status == CliProxyAccountEntry.Status.REMOVED }
    SettingsHeading(R.string.cliproxy_accounts)
    UsageCard {
        if (listed.isEmpty()) {
            Text(stringResource(R.string.cliproxy_no_accounts), style = MaterialTheme.typography.bodyMedium, color = UsageColors.Muted)
        }
        listed.forEachIndexed { index, entry ->
            if (index > 0) RuleDivider(Modifier.padding(vertical = 12.dp))
            Account(entry)
        }
        if (state.unsupported.isNotEmpty()) {
            RuleDivider(Modifier.padding(vertical = 12.dp))
            val types = state.unsupported.joinToString { if (it.count > 1) "${it.type} × ${it.count}" else it.type }
            SmallText(stringResource(R.string.cliproxy_unsupported, types))
        }
    }
    if (removed.isEmpty()) return
    SettingsHeading(R.string.cliproxy_removed_accounts)
    UsageCard {
        removed.forEachIndexed { index, entry ->
            if (index > 0) RuleDivider(Modifier.padding(vertical = 12.dp))
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Account(entry)
                val description = stringResource(R.string.cliproxy_restore_account, entry.name())
                OutlineButton(stringResource(R.string.cliproxy_restore), { model.restore(entry.id) },
                    Modifier.semantics { contentDescription = description }, enabled = !model.busy)
            }
        }
    }
}

@Composable
private fun Account(entry: CliProxyAccountEntry) {
    Column(Modifier.fillMaxWidth().semantics(mergeDescendants = true) {}, verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(entry.name(), style = MaterialTheme.typography.titleSmall, color = UsageColors.Ink)
        SmallText(stringResource(when (entry.status) {
            CliProxyAccountEntry.Status.SYNCED -> R.string.cliproxy_status_synced
            CliProxyAccountEntry.Status.NEEDS_SIGN_IN -> R.string.stored_cliproxy_sign_in_required
            CliProxyAccountEntry.Status.DIRECT -> R.string.cliproxy_status_direct
            CliProxyAccountEntry.Status.HIDDEN -> R.string.cliproxy_status_hidden
            CliProxyAccountEntry.Status.REMOVED -> R.string.cliproxy_status_removed
        }))
    }
}

@Composable
private fun CliProxyAccountEntry.name(): String {
    val name = maskedEmail?.let { stringResource(R.string.refresh_account_name, provider.displayName, it) } ?: provider.displayName
    return suffix?.let { stringResource(R.string.refresh_account_name, name, it) } ?: name
}

@Composable
private fun Progress(model: CliProxyViewModel) {
    val notice = model.notice
    if (model.busy) {
        Row(Announced, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Spinner()
            Text(stringResource(R.string.cliproxy_working), style = MaterialTheme.typography.bodyMedium, color = UsageColors.Muted)
        }
    } else if (notice != null) {
        Notice(notice, if (notice.failure) UsageColors.Negative else UsageColors.Warning, Announced)
    }
}

@Composable
private fun Notice(notice: CliProxyNotice, dot: Color, modifier: Modifier = Modifier) =
    ErrorBlock(stringResource(notice.text), modifier, dot = dot, detail = notice.hint?.let { stringResource(it) })

@Composable
private fun SmallText(text: String) = Text(text, style = MaterialTheme.typography.bodySmall, color = UsageColors.Muted)
