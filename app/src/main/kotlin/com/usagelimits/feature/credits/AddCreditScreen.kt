package com.usagelimits.feature.credits

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import com.usagelimits.R
import com.usagelimits.core.model.CreditProviderId
import com.usagelimits.core.model.ProviderRegion
import com.usagelimits.ui.components.Dot
import com.usagelimits.ui.components.ErrorBlock
import com.usagelimits.ui.components.InkButton
import com.usagelimits.ui.components.LedgerField
import com.usagelimits.ui.components.OutlineButton
import com.usagelimits.ui.components.RuleDivider
import com.usagelimits.ui.components.ScreenTitle
import com.usagelimits.ui.components.Segment
import com.usagelimits.ui.components.SegmentedRow
import com.usagelimits.ui.components.TextAction
import com.usagelimits.ui.components.UsageCard
import com.usagelimits.ui.text.creditKeyHintRes
import com.usagelimits.ui.text.creditRegionLabelRes
import com.usagelimits.ui.text.creditTeamHintRes
import com.usagelimits.ui.text.creditUnavailableReasonRes
import com.usagelimits.ui.theme.UsageColors

/**
 * Add a credit balance: pick the provider, paste a key, and it is tried against the provider
 * before anything is saved. Anthropic and OpenAI are listed, disabled, with the reason.
 */
@Composable
fun AddCreditScreen(
    state: AddCreditState,
    onSubmit: (CreditProviderId, key: String, label: String, ProviderRegion, teamId: String, lowThreshold: String) -> Unit,
    onCancel: () -> Unit,
    onDone: () -> Unit,
    modifier: Modifier = Modifier,
) {
    var selected by remember { mutableStateOf<CreditProviderId?>(null) }
    // The provider the last add was tried for. A failure belongs to it, not to the form that is open now.
    var attempted by remember { mutableStateOf<CreditProviderId?>(null) }
    val uriHandler = LocalUriHandler.current
    val busy = state is AddCreditState.Validating

    Column(
        modifier = modifier
            .fillMaxSize()
            .background(UsageColors.Ground)
            .verticalScroll(rememberScrollState())
            .padding(16.dp)
            .imePadding(),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        ScreenTitle(stringResource(R.string.credit_add_title))

        if (state is AddCreditState.Added) {
            UsageCard {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Dot(UsageColors.Positive)
                    Text(stringResource(R.string.credit_added), style = MaterialTheme.typography.titleMedium, color = UsageColors.Ink)
                }
                Text(
                    stringResource(R.string.credit_now_tracked, state.label),
                    style = MaterialTheme.typography.bodyMedium, color = UsageColors.Muted,
                )
            }
            InkButton(stringResource(R.string.action_done), onDone, Modifier.fillMaxWidth())
            return@Column
        }

        Text(
            stringResource(R.string.credit_add_intro),
            style = MaterialTheme.typography.bodyMedium, color = UsageColors.Muted,
        )

        UsageCard(contentPadding = PaddingValues(0.dp)) {
            CreditProviderId.entries.forEachIndexed { index, provider ->
                if (index > 0) RuleDivider(Modifier.padding(horizontal = 16.dp))
                ProviderRow(
                    name = provider.displayName, subtitle = stringResource(creditKeyHintRes(provider)),
                    selected = provider == selected, enabled = !busy,
                    provider = provider, onOpen = { uriHandler.openUri(provider.consoleUrl) },
                ) {
                    selected = provider
                    // Picking a provider opens a fresh form; an earlier failure is not about it.
                    attempted = null
                }
            }
            CreditProviderId.notPossible.forEach { unavailable ->
                RuleDivider(Modifier.padding(horizontal = 16.dp))
                ProviderRow(name = unavailable.displayName, subtitle = creditUnavailableReasonRes(unavailable)?.let { stringResource(it) } ?: unavailable.reason, selected = false, enabled = false) {}
            }
        }

        selected?.let { provider ->
            KeyForm(
                provider = provider,
                state = if (state is AddCreditState.Failed && attempted != provider) AddCreditState.Idle else state,
                onSubmit = { id, key, label, region, teamId, threshold ->
                    attempted = id
                    onSubmit(id, key, label, region, teamId, threshold)
                },
            )
        }

        TextAction(stringResource(R.string.action_cancel), onCancel, color = UsageColors.Muted)
    }
}

/** A 56dp ledger row; the chosen one carries a 1.5dp ink border. Unavailable rows are plain grey text. */
@Composable
private fun ProviderRow(
    name: String,
    subtitle: String,
    selected: Boolean,
    enabled: Boolean,
    provider: CreditProviderId? = null,
    onOpen: (() -> Unit)? = null,
    onClick: () -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 56.dp)
            .then(if (selected) Modifier.border(1.5.dp, UsageColors.Ink, MaterialTheme.shapes.medium) else Modifier)
            .clickable(enabled = enabled, onClick = onClick)
            .padding(horizontal = 16.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        if (provider != null) CreditArtwork(provider)
        Column(Modifier.weight(1f)) {
            Text(name, style = MaterialTheme.typography.titleMedium, color = if (enabled || selected) UsageColors.Ink else UsageColors.Muted)
            Text(subtitle, style = MaterialTheme.typography.bodyMedium, color = if (enabled || selected) UsageColors.Muted else UsageColors.Faint)
        }
        if (onOpen != null) {
            val openDescription = stringResource(R.string.credit_open_key_page_description, name)
            OutlineButton(stringResource(R.string.credit_open), onOpen, Modifier.semantics { contentDescription = openDescription })
        }
    }
}

@Composable
private fun KeyForm(
    provider: CreditProviderId,
    state: AddCreditState,
    onSubmit: (CreditProviderId, String, String, ProviderRegion, String, String) -> Unit,
) {
    val uriHandler = LocalUriHandler.current
    var key by remember(provider) { mutableStateOf("") }
    var label by remember(provider) { mutableStateOf("") }
    var teamId by remember(provider) { mutableStateOf("") }
    var threshold by remember(provider) { mutableStateOf("") }
    var region by remember(provider) { mutableStateOf(CreditProviderId.regions.first()) }
    val busy = state is AddCreditState.Validating
    val thresholdInvalid = state is AddCreditState.Failed && state.message == stringResource(R.string.credit_error_threshold)

    UsageCard {
        Text(stringResource(R.string.credit_connect_title, provider.displayName), style = MaterialTheme.typography.titleMedium, color = UsageColors.Ink)
        Spacer(Modifier.height(10.dp))

        if (provider.hasRegion) {
            Text(
                stringResource(R.string.credit_region_hint),
                style = MaterialTheme.typography.bodyMedium, color = UsageColors.Muted,
            )
            Spacer(Modifier.height(6.dp))
            SegmentedRow {
                CreditProviderId.regions.forEach { option ->
                    Segment(stringResource(creditRegionLabelRes(option)), option == region) { if (!busy) region = option }
                }
            }
            Spacer(Modifier.height(10.dp))
        }

        LedgerField(
            label = stringResource(R.string.credit_name_label), value = label, onValueChange = { label = it }, enabled = !busy,
            placeholder = provider.displayName,
        )
        Spacer(Modifier.height(12.dp))
        if (provider.acceptsTeamId) {
            LedgerField(
                label = stringResource(R.string.credit_team_label), value = teamId,
                onValueChange = { teamId = it }, enabled = !busy,
                supporting = stringResource(creditTeamHintRes(provider)),
            )
            Spacer(Modifier.height(12.dp))
        }
        LedgerField(
            label = stringResource(R.string.credit_threshold_label), value = threshold, onValueChange = { threshold = it }, enabled = !busy,
            isError = thresholdInvalid,
            supporting = stringResource(if (thresholdInvalid) R.string.credit_threshold_invalid else R.string.credit_threshold_supporting),
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Decimal),
        )
        Spacer(Modifier.height(12.dp))
        LedgerField(
            label = stringResource(R.string.add_api_key_label), value = key, onValueChange = { key = it }, enabled = !busy,
            visualTransformation = PasswordVisualTransformation(),
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false),
        )

        if (state is AddCreditState.Failed) {
            ErrorBlock(state.message, Modifier.padding(top = 12.dp).semantics { liveRegion = LiveRegionMode.Polite })
        }

        Spacer(Modifier.height(16.dp))
        // Keep actions stacked so translated labels and large text retain their full touch target
        // instead of being squeezed into half-width buttons.
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            InkButton(
                stringResource(if (busy) R.string.credit_checking else R.string.credit_check_and_add),
                { onSubmit(provider, key, label, region, teamId, threshold) },
                Modifier.fillMaxWidth(), enabled = key.isNotBlank() && !busy, busy = busy,
            )
            OutlineButton(stringResource(R.string.add_open_console), { uriHandler.openUri(provider.consoleUrl) }, Modifier.fillMaxWidth())
        }
    }
}
