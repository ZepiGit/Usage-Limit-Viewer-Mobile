package com.usagelimits.feature.accounts

import android.content.res.Resources
import androidx.compose.animation.core.Animatable
import com.usagelimits.ui.theme.UsageMotion
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.annotation.StringRes
import com.usagelimits.R
import com.usagelimits.core.model.CreditProviderId
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.ProviderRegion
import com.usagelimits.core.model.SignInGuidance
import com.usagelimits.ui.AppIcons
import androidx.compose.material3.Icon
import com.usagelimits.ui.components.Dot
import com.usagelimits.ui.components.InkButton
import com.usagelimits.ui.components.LedgerField
import com.usagelimits.ui.components.OutlineButton
import com.usagelimits.ui.components.RuleDivider
import com.usagelimits.ui.components.ScreenTitle
import com.usagelimits.ui.components.Spinner
import com.usagelimits.ui.components.TextAction
import com.usagelimits.ui.components.UsageCard
import com.usagelimits.ui.text.apiKeyHintRes
import com.usagelimits.ui.text.creditKeyHintRes
import com.usagelimits.ui.text.providerRegionLabelRes
import com.usagelimits.ui.text.safeStatusText
import com.usagelimits.ui.theme.UsageColors
import com.usagelimits.ui.theme.UsageType

/**
 * Add-account flow.
 *
 * Each provider's step is described in plain language before the browser opens, because an
 * unexplained jump to an OAuth page is exactly what a phishing flow looks like.
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
fun AddAccountScreen(
    state: AddAccountState,
    providers: List<ProviderId>,
    onStart: (ProviderId) -> Unit,
    onCancel: () -> Unit,
    onDone: () -> Unit,
    onSubmitApiKey: (String) -> Unit,
    modifier: Modifier = Modifier,
    /** The pasted-key way in, for a provider that offers one beside its flow. */
    onStartWithKey: (ProviderId) -> Unit = {},
    /** The device-code way in, for a provider whose browser redirect may not land. */
    onStartWithDeviceCode: (ProviderId) -> Unit = {},
    /** The region picked for Kimi or Z.ai, before the code or key step. */
    onChooseRegion: (ProviderId, ProviderRegion) -> Unit = { _, _ -> },
) {
    val motion = UsageMotion.current
    val activeState by rememberUpdatedState(state)
    var displayedState by remember { mutableStateOf(state) }
    val opacity = remember { Animatable(1f) }

    LaunchedEffect(state, motion) {
        if (!motion.enabled) {
            displayedState = state
            opacity.snapTo(1f)
        } else {
            // Nur bei null tauschen: auch ein dritter Schritt kann keine zweite Karte überblenden.
            if (displayedState != state) {
                opacity.animateTo(0f, motion.exit())
                displayedState = state
            }
            opacity.animateTo(1f, motion.enterFromHidden())
        }
    }

    Column(
        modifier = modifier
            .fillMaxSize()
            .background(UsageColors.Ground)
            .verticalScroll(rememberScrollState())
            .imePadding()
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        ScreenTitle(stringResource(R.string.add_account_title))

        val visibleStep = if (motion.enabled) displayedState else state
        key(visibleStep) {
            val step = visibleStep
            val acceptsInput = { step == activeState && (!motion.enabled || opacity.targetValue == 1f) }
            val inputModifier = if (acceptsInput()) Modifier else Modifier
                .clearAndSetSemantics {}
                .focusProperties { canFocus = false }
                .pointerInput(Unit) {
                    awaitPointerEventScope {
                        while (true) awaitPointerEvent(PointerEventPass.Initial).changes.forEach { it.consume() }
                    }
                }
            Column(
                modifier = inputModifier.graphicsLayer { alpha = if (motion.enabled) opacity.value else 1f },
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                when (val state = step) {
                    is AddAccountState.PickProvider -> {
                        Text(
                            text = stringResource(R.string.add_pick_intro),
                            style = MaterialTheme.typography.bodyMedium,
                            color = UsageColors.Muted,
                        )
                        Spacer(Modifier.height(4.dp))
                        UsageCard(contentPadding = PaddingValues(0.dp)) {
                            providers.forEachIndexed { index, provider ->
                                if (index > 0) RuleDivider(Modifier.padding(horizontal = 16.dp))
                                ProviderRow(provider) { if (acceptsInput()) onStart(provider) }
                            }
                        }
                    }

                    is AddAccountState.ChoosingRegion -> {
                        UsageCard {
                            Text(
                                text = stringResource(R.string.add_region_title, state.provider.displayName),
                                style = MaterialTheme.typography.titleMedium,
                                color = UsageColors.Ink,
                            )
                            Text(
                                text = stringResource(R.string.add_region_body),
                                style = MaterialTheme.typography.bodyMedium,
                                color = UsageColors.Muted,
                            )
                            Spacer(Modifier.height(14.dp))
                            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                ProviderRegion.options(state.provider).forEach { option ->
                                    OutlineButton(
                                        providerRegionLabelRes(state.provider, option)?.let { stringResource(it) } ?: option.label(state.provider),
                                        { if (acceptsInput()) onChooseRegion(state.provider, option) },
                                        Modifier.fillMaxWidth(),
                                    )
                                }
                            }
                        }
                        TextAction(stringResource(R.string.action_cancel), { if (acceptsInput()) onCancel() }, color = UsageColors.Muted)
                    }

                    is AddAccountState.Starting -> LoadingCard(stringResource(R.string.add_starting, state.provider.displayName))

                    is AddAccountState.AwaitingDeviceCode -> {
                        // Reading the code off the screen and typing it into a browser on the same phone
                        // means holding eight characters in your head while switching apps. The code goes
                        // to the clipboard the moment it exists, so the sign-in page needs a paste and
                        // nothing else.
                        val clipboard = LocalClipboardManager.current
                        val uriHandler = LocalUriHandler.current
                        var copied by remember(state.userCode) { mutableStateOf(false) }
                        val copy = {
                            clipboard.setText(AnnotatedString(state.userCode))
                            copied = true
                        }
                        LaunchedEffect(state.userCode) { copy() }

                        UsageCard {
                            Text(
                                text = stringResource(R.string.add_enter_code),
                                style = MaterialTheme.typography.titleMedium,
                                color = UsageColors.Ink,
                            )
                            Text(
                                text = stringResource(R.string.add_code_body, state.verificationUri),
                                style = MaterialTheme.typography.bodyMedium,
                                color = UsageColors.Muted,
                            )
                            Spacer(Modifier.height(14.dp))
                            // The sheet's lead figure: a code, so the figure face, in ink.
                            Text(
                                text = state.userCode,
                                style = UsageType.Code,
                                // 0.04em, enough to read the code a character at a time.
                                letterSpacing = 1.2.sp,
                                color = UsageColors.Ink,
                                textAlign = TextAlign.Center,
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = 48.dp)
                                    // The code itself is the biggest target on the card, so it is also
                                    // the copy button.
                                    .clickable(onClick = { if (acceptsInput()) copy() }),
                            )
                            Spacer(Modifier.height(6.dp))
                            Text(
                                text = stringResource(if (copied) R.string.add_code_copied else R.string.add_code_tap_to_copy),
                                style = MaterialTheme.typography.bodySmall,
                                color = UsageColors.Faint,
                                textAlign = TextAlign.Center,
                                modifier = Modifier.fillMaxWidth(),
                            )
                            Spacer(Modifier.height(14.dp))
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                InkButton(stringResource(R.string.add_copy_code), { if (acceptsInput()) copy() }, Modifier.weight(1f))
                                // The browser was opened once already. This is for the times it was not —
                                // no default browser, the tab dismissed, the wrong profile — where the
                                // flow is otherwise dead with a code and nowhere to put it.
                                OutlineButton(stringResource(R.string.add_open_page), { if (acceptsInput()) uriHandler.openUri(state.verificationUri) }, Modifier.weight(1f))
                            }
                            Spacer(Modifier.height(14.dp))
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Spinner()
                                Spacer(Modifier.width(10.dp))
                                Text(
                                    text = stringResource(R.string.add_waiting),
                                    style = MaterialTheme.typography.bodyMedium,
                                    color = UsageColors.Muted,
                                )
                            }
                        }
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(16.dp), verticalArrangement = Arrangement.Center) {
                            if (state.keyAlternative) {
                                // The flow is the default because it costs the user nothing. The key
                                // is for when the flow's account cannot reach the API yet.
                                TextAction(stringResource(R.string.add_use_api_key_instead), { if (acceptsInput()) onStartWithKey(state.provider) })
                            }
                            TextAction(stringResource(R.string.action_cancel), { if (acceptsInput()) onCancel() }, color = UsageColors.Muted)
                        }
                    }

                    is AddAccountState.AwaitingApiKey -> {
                        val uriHandler = LocalUriHandler.current
                        var key by remember(state.provider) { mutableStateOf("") }

                        UsageCard {
                            Text(
                                text = stringResource(R.string.add_paste_key_title, state.provider.displayName),
                                style = MaterialTheme.typography.titleMedium,
                                color = UsageColors.Ink,
                            )
                            Text(
                                text = apiKeyHintRes(state.provider)?.let { stringResource(it) } ?: state.hint,
                                style = MaterialTheme.typography.bodyMedium,
                                color = UsageColors.Muted,
                            )
                            Spacer(Modifier.height(14.dp))
                            LedgerField(
                                label = stringResource(R.string.add_api_key_label),
                                value = key,
                                onValueChange = { if (acceptsInput()) key = it },
                                visualTransformation = PasswordVisualTransformation(),
                                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false),
                            )
                            Spacer(Modifier.height(14.dp))
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                InkButton(stringResource(R.string.add_connect), { if (acceptsInput()) onSubmitApiKey(key) }, Modifier.weight(1f), enabled = key.isNotBlank())
                                OutlineButton(stringResource(R.string.add_open_console), { if (acceptsInput()) uriHandler.openUri(state.consoleUrl) }, Modifier.weight(1f))
                            }
                        }
                        TextAction(stringResource(R.string.action_cancel), { if (acceptsInput()) onCancel() }, color = UsageColors.Muted)
                    }

                    is AddAccountState.AwaitingBrowser -> {
                        val uriHandler = LocalUriHandler.current
                        LoadingCard(stringResource(R.string.add_browser_wait))
                        if (state.deviceCodeAlternative) {
                            // The browser flow needs the browser to reach this app on
                            // localhost, and not every phone lets it. The code needs nothing
                            // of the sort, so it is offered right where the wait would
                            // otherwise run out the clock.
                            Text(
                                text = stringResource(R.string.add_browser_not_returning),
                                style = MaterialTheme.typography.bodyMedium,
                                color = UsageColors.Muted,
                            )
                        }
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(16.dp), verticalArrangement = Arrangement.Center) {
                            if (state.deviceCodeAlternative) {
                                TextAction(stringResource(R.string.add_use_device_code), { if (acceptsInput()) onStartWithDeviceCode(state.provider) })
                            }
                            state.authorizationUrl?.let { url ->
                                TextAction(stringResource(R.string.add_open_page_again), { if (acceptsInput()) uriHandler.openUri(url) })
                            }
                            TextAction(stringResource(R.string.action_cancel), { if (acceptsInput()) onCancel() }, color = UsageColors.Muted)
                        }
                    }

                    is AddAccountState.Success -> {
                        UsageCard {
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                Dot(UsageColors.Positive)
                                Text(
                                    text = stringResource(R.string.add_connected),
                                    style = MaterialTheme.typography.titleMedium,
                                    color = UsageColors.Ink,
                                )
                            }
                            Text(
                                text = stringResource(R.string.add_now_monitored, state.accountLabel),
                                style = MaterialTheme.typography.bodyMedium,
                                color = UsageColors.Muted,
                            )
                        }
                        InkButton(stringResource(R.string.action_done), { if (acceptsInput()) onDone() }, Modifier.fillMaxWidth())
                    }

                    is AddAccountState.Failed -> {
                        UsageCard {
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                Dot(UsageColors.Negative)
                                Text(
                                    text = stringResource(R.string.add_signin_failed),
                                    style = MaterialTheme.typography.titleMedium,
                                    color = UsageColors.Ink,
                                )
                            }
                            Text(
                                text = state.message,
                                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                                style = MaterialTheme.typography.bodyMedium,
                                color = UsageColors.Muted,
                            )
                        }
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(16.dp), verticalArrangement = Arrangement.Center) {
                            state.provider?.let { provider ->
                                InkButton(
                                    stringResource(R.string.add_try_again),
                                    // The same way in as the attempt that failed: someone who
                                    // chose the code because the browser never came back
                                    // must not be sent back to the browser by "try again".
                                    {
                                        if (acceptsInput()) {
                                            when {
                                                state.viaDeviceCode -> onStartWithDeviceCode(provider)
                                                state.viaKey && state.keyAlternative -> onStartWithKey(provider)
                                                else -> onStart(provider)
                                            }
                                        }
                                    },
                                )
                                if (state.keyAlternative) {
                                    if (state.viaKey) {
                                        TextAction(stringResource(R.string.add_use_device_code), { if (acceptsInput()) onStart(provider) })
                                    } else {
                                        TextAction(stringResource(R.string.add_use_api_key), { if (acceptsInput()) onStartWithKey(provider) })
                                    }
                                }
                                ProviderRegion.options(provider).forEach { option ->
                                    TextAction(
                                        providerRegionLabelRes(provider, option)?.let { stringResource(it) } ?: option.label(provider),
                                        { if (acceptsInput()) onChooseRegion(provider, option) },
                                    )
                                }
                                if (state.deviceCodeAlternative) {
                                    if (state.viaDeviceCode) {
                                        TextAction(stringResource(R.string.add_use_browser), { if (acceptsInput()) onStart(provider) })
                                    } else {
                                        TextAction(stringResource(R.string.add_use_device_code), { if (acceptsInput()) onStartWithDeviceCode(provider) })
                                    }
                                }
                            }
                            TextAction(stringResource(R.string.action_back), { if (acceptsInput()) onCancel() }, color = UsageColors.Muted)
                        }
                    }
                }
            }
        }
    }
}

@Composable
internal fun signInMessage(provider: ProviderId, message: String): String {
    val resources = LocalResources.current
    return SignInGuidance.stored(provider, message)?.text(resources, provider.displayName)
        ?: safeAccountMessage(resources, provider.displayName, message)
}

@Composable
internal fun signInMessage(provider: CreditProviderId, message: String): String {
    val resources = LocalResources.current
    return SignInGuidance.stored(provider, message)?.text(resources, provider.displayName, provider)
        ?: safeAccountMessage(resources, provider.displayName, message)
}

internal fun safeAccountMessage(resources: Resources, name: String, message: String): String =
    if (message == "Network unavailable") resources.getString(R.string.auth_network_unavailable)
    else safeStatusText(resources, message) ?: resources.getString(R.string.auth_unknown, name)

internal fun SignInGuidance.text(resources: Resources, name: String, credit: CreditProviderId? = null): String {
    val id = when (this) {
        SignInGuidance.SESSION -> R.string.auth_session
        SignInGuidance.REGIONAL_SESSION -> R.string.auth_regional_session
        SignInGuidance.KEY -> R.string.auth_key
        SignInGuidance.REGIONAL_KEY -> R.string.auth_regional_key
        SignInGuidance.ACCESS_DENIED -> R.string.auth_denied
        SignInGuidance.REGIONAL_DENIED -> R.string.auth_regional_denied
        SignInGuidance.PAID_PLAN -> return resources.getString(R.string.auth_paid_plan)
        SignInGuidance.APPROVAL_DENIED -> R.string.auth_approval_denied
        SignInGuidance.SCOPE -> R.string.auth_scope
        SignInGuidance.DEVICE_EXPIRED -> R.string.auth_device_expired
        SignInGuidance.BROWSER_TIMEOUT -> R.string.auth_browser_timeout
        SignInGuidance.CREDIT_KEY, SignInGuidance.CREDIT_DENIED -> {
            val hint = resources.getString(creditKeyHintRes(requireNotNull(credit)))
            val resource = if (this == SignInGuidance.CREDIT_KEY) R.string.auth_credit_key else R.string.auth_credit_denied
            return resources.getString(resource, name, hint)
        }
        SignInGuidance.ACCOUNT_SCOPE -> return resources.getString(R.string.auth_account_scope)
        SignInGuidance.BILLING_SCOPE -> return resources.getString(R.string.auth_billing_scope)
        SignInGuidance.MISSING_KEY -> R.string.auth_missing_key
        SignInGuidance.PROJECT -> return resources.getString(R.string.auth_project)
    }
    return resources.getString(id, name)
}

/** A 56dp ledger row: logo, name, how you sign in, chevron. */
@Composable
private fun ProviderRow(provider: ProviderId, onClick: () -> Unit) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 56.dp)
            .clickable(onClick = onClick)
            .padding(horizontal = 16.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        com.usagelimits.ui.ProviderBadge(provider = provider, size = 34.dp)
        Spacer(Modifier.width(12.dp))
        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = provider.displayName,
                style = MaterialTheme.typography.titleMedium,
                color = UsageColors.Ink,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
            Text(
                text = stringResource(loginHintRes(provider)),
                style = MaterialTheme.typography.bodyMedium,
                color = UsageColors.Muted,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
        }
        Icon(AppIcons.ChevronRight, contentDescription = null, tint = UsageColors.Faint, modifier = Modifier.size(16.dp))
    }
}

/** Sets expectations before the browser opens — device code versus a redirect back. */
@StringRes
private fun loginHintRes(provider: ProviderId): Int = when (provider) {
    ProviderId.CODEX -> R.string.add_hint_browser
    ProviderId.XAI -> R.string.add_hint_device_code
    ProviderId.CLAUDE -> R.string.add_hint_browser
    ProviderId.ANTIGRAVITY -> R.string.add_hint_google
    ProviderId.KIMI -> R.string.add_hint_device_code
    ProviderId.DEVIN -> R.string.add_hint_browser
    ProviderId.META -> R.string.add_hint_device_code
    ProviderId.ZAI -> R.string.add_hint_api_key
    ProviderId.OPENCODE -> R.string.add_hint_api_key
    ProviderId.OLLAMA -> R.string.add_hint_api_key
    ProviderId.MINIMAX -> R.string.add_hint_api_key
    ProviderId.CCODE -> R.string.add_hint_api_key
}

@Composable
private fun LoadingCard(message: String) {
    UsageCard {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Spinner()
            Spacer(Modifier.width(12.dp))
            Text(
                text = message,
                style = MaterialTheme.typography.bodyMedium,
                color = UsageColors.Muted,
            )
        }
    }
}
