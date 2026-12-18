package com.usagelimits.feature.update

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.withResumed
import com.usagelimits.R
import com.usagelimits.core.update.AppUpdates
import com.usagelimits.core.update.InstallStatus
import com.usagelimits.core.update.UpdateFailure
import com.usagelimits.core.update.UpdateState
import com.usagelimits.feature.settings.startFirstAvailable
import com.usagelimits.ui.components.ProgressBar
import com.usagelimits.ui.components.Spinner
import com.usagelimits.ui.text.percentFigureText
import com.usagelimits.ui.theme.UsageColors
import com.usagelimits.ui.theme.UsageType

/**
 * The in-app update prompt: it observes the activity's resume (the permission can be granted
 * while Android's settings screen was in front) and starts Android's install confirmation once
 * the app is in front to receive it.
 */
@Composable
internal fun UpdatePrompt(updates: AppUpdates, installedVersion: String) {
    val state by updates.state.collectAsState()
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    DisposableEffect(lifecycle, updates) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) updates.resumed()
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    val confirmation = (state as? UpdateState.Installing)?.confirmation
    if (confirmation != null) {
        LaunchedEffect(lifecycle, confirmation) {
            lifecycle.withResumed {
                if ((updates.state.value as? UpdateState.Installing)?.confirmation !== confirmation) return@withResumed
                updates.confirmationLaunched()
                if (runCatching { context.startActivity(confirmation) }.isFailure) {
                    updates.installStatus(InstallStatus.Failed)
                }
            }
        }
    }
    UpdateDialog(
        state = state,
        installedVersion = installedVersion,
        onUpdate = updates::update,
        onSkip = updates::skip,
        onDismiss = updates::dismiss,
        onCancel = updates::cancel,
        onOpenSettings = { context.startFirstAvailable(*unknownAppSourcesIntents(context)) },
    )
}

/** The "Install unknown apps" switch for this app, then the app's details as the fallback. */
internal fun unknownAppSourcesIntents(context: Context): Array<Intent> {
    val app = Uri.fromParts("package", context.packageName, null)
    return arrayOf(
        Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, app),
        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, app),
    )
}

/**
 * One [AlertDialog] call site for every visible state, so a state change recomposes the same
 * dialog window instead of closing and reopening it. Downloading and installing ignore taps
 * outside so a stray touch on the scrim cannot close either step.
 */
@Composable
internal fun UpdateDialog(
    state: UpdateState,
    installedVersion: String,
    onUpdate: () -> Unit,
    onSkip: () -> Unit,
    onDismiss: () -> Unit,
    onCancel: () -> Unit,
    onOpenSettings: () -> Unit,
) {
    val title = when (state) {
        UpdateState.Hidden -> return
        is UpdateState.Offer -> stringResource(R.string.update_title)
        is UpdateState.NeedsPermission -> stringResource(R.string.update_permission_title)
        is UpdateState.Downloading -> stringResource(R.string.update_downloading_title, state.release.version.toString())
        is UpdateState.Installing -> stringResource(R.string.update_installing_title)
        is UpdateState.Failed -> stringResource(R.string.update_failed_title)
    }
    AlertDialog(
        onDismissRequest = if (state is UpdateState.Downloading) onCancel else onDismiss,
        properties = DialogProperties(
            dismissOnClickOutside = state !is UpdateState.Downloading && state !is UpdateState.Installing,
        ),
        containerColor = UsageColors.Raised,
        title = {
            Text(title, style = MaterialTheme.typography.titleMedium, color = UsageColors.Ink)
        },
        text = {
            when (state) {
                is UpdateState.Offer -> Text(
                    stringResource(R.string.update_body, state.release.version.toString(), installedVersion),
                    color = UsageColors.Muted,
                )
                is UpdateState.NeedsPermission -> Text(
                    stringResource(R.string.update_permission_body),
                    color = UsageColors.Muted,
                )
                is UpdateState.Downloading -> Column(
                    // TalkBack reads file name, percentage and progress as one sentence.
                    Modifier.fillMaxWidth().semantics(mergeDescendants = true) {},
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Row(
                        Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(12.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            state.release.apkName,
                            Modifier.weight(1f),
                            style = MaterialTheme.typography.bodyMedium,
                            color = UsageColors.Muted,
                            maxLines = 2,
                        )
                        if (state.percent == null) {
                            Spinner()
                        } else {
                            Text(percentFigureText(state.percent.toString()), style = UsageType.Figure, color = UsageColors.Ink)
                        }
                    }
                    if (state.percent != null) ProgressBar(state.percent / 100f, Modifier.fillMaxWidth())
                }
                is UpdateState.Installing -> Row(
                    Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    // The spinner centres on the first text line, not the whole paragraph.
                    verticalAlignment = Alignment.Top,
                ) {
                    Spinner(Modifier.padding(top = 2.dp))
                    Text(
                        stringResource(R.string.update_installing_body),
                        Modifier.weight(1f),
                        color = UsageColors.Muted,
                    )
                }
                is UpdateState.Failed -> Text(
                    stringResource(
                        when (state.reason) {
                            UpdateFailure.DOWNLOAD -> R.string.update_failed_download
                            UpdateFailure.CHECKSUM -> R.string.update_failed_checksum
                            UpdateFailure.INSTALL -> R.string.update_failed_install
                        },
                    ),
                    color = UsageColors.Muted,
                )
                UpdateState.Hidden -> Unit
            }
        },
        confirmButton = {
            when (state) {
                is UpdateState.Offer -> TextButton(onUpdate) { Text(stringResource(R.string.update_action_update), color = UsageColors.Ink) }
                is UpdateState.NeedsPermission -> TextButton(onOpenSettings) { Text(stringResource(R.string.update_action_open_settings), color = UsageColors.Ink) }
                is UpdateState.Downloading -> TextButton(onCancel) { Text(stringResource(R.string.action_cancel), color = UsageColors.Muted) }
                is UpdateState.Installing -> TextButton(onDismiss) { Text(stringResource(R.string.update_action_close), color = UsageColors.Muted) }
                UpdateState.Hidden -> Unit
                is UpdateState.Failed -> TextButton(onUpdate) { Text(stringResource(R.string.action_retry), color = UsageColors.Ink) }
            }
        },
        dismissButton = {
            when (state) {
                is UpdateState.Offer -> TextButton(onSkip) { Text(stringResource(R.string.update_action_skip), color = UsageColors.Muted) }
                is UpdateState.NeedsPermission -> TextButton(onDismiss) { Text(stringResource(R.string.action_cancel), color = UsageColors.Muted) }
                is UpdateState.Failed -> TextButton(onDismiss) { Text(stringResource(R.string.update_action_close), color = UsageColors.Muted) }
                else -> Unit
            }
        },
    )
}

