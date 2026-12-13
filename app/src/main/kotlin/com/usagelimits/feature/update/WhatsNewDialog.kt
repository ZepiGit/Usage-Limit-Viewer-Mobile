package com.usagelimits.feature.update

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogProperties
import com.usagelimits.R
import com.usagelimits.core.update.UpdateState
import com.usagelimits.ui.theme.UsageColors

/** A single, dismissible release summary; it waits when the install update prompt is visible. */
@Composable
internal fun WhatsNewPrompt(
    visible: Boolean,
    updateState: UpdateState,
    installedVersion: String,
    onDismiss: () -> Unit,
) {
    if (!visible || updateState !is UpdateState.Hidden) return
    AlertDialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(dismissOnClickOutside = false),
        containerColor = UsageColors.Raised,
        title = {
            Text(
                stringResource(R.string.whats_new_title, installedVersion),
                Modifier.semantics { heading() },
                style = MaterialTheme.typography.titleMedium,
                color = UsageColors.Ink,
            )
        },
        text = {
            Column(
                Modifier.fillMaxWidth().verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                WhatsNewBullet(R.string.whats_new_usage)
                WhatsNewBullet(R.string.whats_new_refresh)
                WhatsNewBullet(R.string.whats_new_credits)
                WhatsNewBullet(R.string.whats_new_settings)
            }
        },
        confirmButton = {
            TextButton(onClick = onDismiss) {
                Text(stringResource(R.string.whats_new_dismiss), color = UsageColors.Ink)
            }
        },
    )
}

@Composable
private fun WhatsNewBullet(text: Int) {
    Row(
        Modifier.fillMaxWidth().semantics(mergeDescendants = true) {},
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Text("•", Modifier.clearAndSetSemantics {}, color = UsageColors.Ink)
        Text(
            stringResource(text),
            Modifier.weight(1f).padding(top = 1.dp),
            color = UsageColors.Muted,
        )
    }
}
