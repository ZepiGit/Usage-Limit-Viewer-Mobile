package com.usagelimits.feature.settings

import android.content.ActivityNotFoundException
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.annotation.StringRes
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import androidx.lifecycle.viewmodel.compose.viewModel
import com.usagelimits.R
import com.usagelimits.UsageLimitsApp
import com.usagelimits.core.backup.BackupDocument
import com.usagelimits.core.backup.BackupRules
import com.usagelimits.feature.UsageUiState
import com.usagelimits.ui.components.LedgerField
import com.usagelimits.ui.components.OutlineButton
import com.usagelimits.ui.components.UsageCard
import com.usagelimits.ui.theme.UsageColors
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal sealed interface BackupStep {
    data object Idle : BackupStep
    data class Password(val source: Uri?) : BackupStep
    data object Working : BackupStep
    data class Save(val encrypted: ByteArray, val launched: Boolean = false) : BackupStep
    data class Confirm(val document: BackupDocument) : BackupStep
    data class Restored(val result: com.usagelimits.core.backup.RestoreResult) : BackupStep
    data class Message(@StringRes val text: Int, val error: Boolean = true) : BackupStep
}

/** Retain the encrypted document through the picker, never put passwords in saved state. */
internal class BackupViewModel : ViewModel() {
    var step by mutableStateOf<BackupStep>(BackupStep.Idle)

    fun perform(@StringRes failure: Int, action: suspend () -> BackupStep) {
        step = BackupStep.Working
        viewModelScope.launch {
            step = try {
                withContext(Dispatchers.IO) { action() }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: javax.crypto.AEADBadTagException) {
                BackupStep.Message(R.string.backup_unlock_failed)
            } catch (_: Exception) {
                // Provider and decoder messages can contain document paths or account data.
                BackupStep.Message(failure)
            }
        }
    }
}

@Composable
internal fun BackupSettings(state: UsageUiState) {
    val model: BackupViewModel = viewModel()
    val context = LocalContext.current.applicationContext
    fun backup() = (context as UsageLimitsApp).container.backup
    val create = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/octet-stream")) { uri ->
        val pending = model.step as? BackupStep.Save
        when {
            uri == null -> model.step = BackupStep.Idle
            pending == null -> model.step = BackupStep.Message(R.string.backup_save_failed)
            else -> model.perform(R.string.backup_save_failed) {
                backup().write(uri, pending.encrypted)
                BackupStep.Message(R.string.backup_saved, error = false)
            }
        }
    }
    val open = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        model.step = if (uri == null) BackupStep.Idle else BackupStep.Password(uri)
    }
    fun pick(launch: () -> Unit) {
        try {
            launch()
        } catch (_: ActivityNotFoundException) {
            model.step = BackupStep.Message(R.string.backup_picker_missing)
        }
    }
    val step = model.step
    val enabled = state.loaded && !state.accountStorageUnreadable && state.pendingPins.isEmpty() &&
        step !is BackupStep.Working && step !is BackupStep.Save
    val status = Modifier.semantics { liveRegion = LiveRegionMode.Polite }
    UsageCard {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(stringResource(R.string.backup_description), style = MaterialTheme.typography.bodyMedium, color = UsageColors.Ink)
            Text(stringResource(R.string.backup_widgets), style = MaterialTheme.typography.bodySmall, color = UsageColors.Muted)
            OutlineButton(stringResource(R.string.backup_export), { model.step = BackupStep.Password(null) },
                Modifier.fillMaxWidth(), enabled = enabled)
            OutlineButton(stringResource(R.string.backup_import), { pick { open.launch(arrayOf("*/*")) } },
                Modifier.fillMaxWidth(), enabled = enabled)
            when (step) {
                BackupStep.Working -> Text(stringResource(R.string.backup_working), status,
                    style = MaterialTheme.typography.bodyMedium, color = UsageColors.Muted)
                is BackupStep.Message -> Text(stringResource(step.text), status, style = MaterialTheme.typography.bodyMedium,
                    color = if (step.error) UsageColors.NegativeText else UsageColors.Ink)
                is BackupStep.Restored -> Column(status, verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(stringResource(R.string.backup_restored), style = MaterialTheme.typography.titleSmall, color = UsageColors.Ink)
                    if (step.result.newAccounts > 0) Text(stringResource(R.string.backup_reconnect, step.result.newAccounts),
                        style = MaterialTheme.typography.bodyMedium, color = UsageColors.Muted)
                    val leftOut = step.result.leftOutAccounts
                    if (leftOut > 0) Text(pluralStringResource(R.plurals.backup_left_out, leftOut, leftOut),
                        style = MaterialTheme.typography.bodyMedium, color = UsageColors.Muted)
                    if (step.result.skippedWidgets > 0) Text(stringResource(R.string.backup_skipped, step.result.skippedWidgets),
                        style = MaterialTheme.typography.bodyMedium, color = UsageColors.Muted)
                    if (step.result.scheduleFailed) Text(stringResource(R.string.backup_schedule_failed),
                        style = MaterialTheme.typography.bodyMedium, color = UsageColors.NegativeText)
                }
                else -> Unit
            }
        }
    }
    val dismiss = { model.step = BackupStep.Idle }
    when (step) {
        is BackupStep.Save -> LaunchedEffect(step) {
            if (!step.launched) {
                model.step = step.copy(launched = true)
                pick { create.launch("UsageLimits-Android.ulbackup") }
            }
        }
        is BackupStep.Password -> PasswordDialog(step.source == null, dismiss) { password ->
            val source = step.source
            if (source == null) model.perform(R.string.backup_export_failed) {
                BackupStep.Save(backup().export(password))
            } else model.perform(R.string.backup_open_failed) {
                BackupStep.Confirm(backup().open(source, password))
            }
        }
        is BackupStep.Confirm -> AlertDialog(
            onDismissRequest = dismiss,
            containerColor = UsageColors.Raised,
            title = { Text(stringResource(R.string.backup_confirm_title)) },
            text = {
                Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Text(stringResource(R.string.backup_summary, step.document.usage.size, step.document.credits.size, step.document.widgets.size))
                    Text(stringResource(R.string.backup_replace))
                    Text(stringResource(R.string.backup_reauth))
                }
            },
            confirmButton = {
                TextButton(enabled = enabled, onClick = {
                    model.perform(R.string.backup_restore_failed) { BackupStep.Restored(backup().restore(step.document)) }
                }) { Text(stringResource(R.string.backup_restore)) }
            },
            dismissButton = { TextButton(onClick = dismiss) { Text(stringResource(R.string.action_cancel)) } },
        )
        else -> Unit
    }
}

@Composable
private fun PasswordDialog(export: Boolean, onDismiss: () -> Unit, onSubmit: (String) -> Unit) {
    var password by remember { mutableStateOf("") }
    var confirmation by remember { mutableStateOf("") }
    val valid = BackupRules.password(password)
    val mismatch = export && confirmation != password
    val keyboard = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false)
    AlertDialog(
        onDismissRequest = onDismiss,
        containerColor = UsageColors.Raised,
        properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
        title = { Text(stringResource(if (export) R.string.backup_export else R.string.backup_unlock)) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                if (export) Text(stringResource(R.string.backup_password_warning))
                LedgerField(
                    label = stringResource(R.string.backup_password), value = password,
                    onValueChange = { password = it },
                    keyboardOptions = keyboard, visualTransformation = PasswordVisualTransformation(),
                    supporting = stringResource(R.string.backup_password_rules), isError = password.isNotEmpty() && !valid,
                )
                if (export) LedgerField(
                    label = stringResource(R.string.backup_repeat_password), value = confirmation,
                    onValueChange = { confirmation = it },
                    keyboardOptions = keyboard, visualTransformation = PasswordVisualTransformation(),
                    isError = mismatch && confirmation.isNotEmpty(),
                    supporting = if (mismatch && confirmation.isNotEmpty()) stringResource(R.string.backup_password_mismatch) else null,
                )
            }
        },
        confirmButton = {
            TextButton(onClick = { onSubmit(password) }, enabled = valid && !mismatch) {
                Text(stringResource(if (export) R.string.backup_choose_location else R.string.backup_unlock))
            }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.action_cancel)) } },
    )
}
