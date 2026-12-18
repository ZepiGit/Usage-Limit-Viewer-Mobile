package com.usagelimits.feature.credits

import androidx.annotation.DrawableRes
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.usagelimits.R
import com.usagelimits.core.model.CreditBalance
import com.usagelimits.core.model.CreditEntry
import com.usagelimits.core.model.CreditFormat
import com.usagelimits.core.model.CreditNumbers
import com.usagelimits.core.model.CreditProviderId
import com.usagelimits.core.model.CreditSeverity
import com.usagelimits.core.model.Severity
import com.usagelimits.core.settings.AppSettings
import com.usagelimits.core.time.Countdown
import com.usagelimits.feature.settings.CreditSyncStatus
import com.usagelimits.feature.settings.creditStatusMessage
import com.usagelimits.ui.components.LargeTextFontScale
import com.usagelimits.ui.AppIcons
import com.usagelimits.ui.components.ErrorBlock
import com.usagelimits.ui.components.StatusMark
import com.usagelimits.ui.components.UsageBar
import com.usagelimits.ui.components.UsageCard
import com.usagelimits.ui.text.creditBalanceLabelRes
import com.usagelimits.ui.text.creditBalanceSpentAmounts
import com.usagelimits.ui.text.creditBalanceUsedAmount
import com.usagelimits.ui.text.rememberCountdownTexts
import com.usagelimits.ui.theme.UsageColors
import com.usagelimits.ui.theme.UsageType
import java.math.BigDecimal

@DrawableRes
internal fun creditIcon(id: CreditProviderId): Int = when (id) {
    CreditProviderId.OPENROUTER -> R.drawable.icon_credit_openrouter
    CreditProviderId.DEEPSEEK -> R.drawable.icon_credit_deepseek
    CreditProviderId.MOONSHOT -> R.drawable.icon_credit_moonshot
    CreditProviderId.XAI -> R.drawable.icon_credit_xai
    CreditProviderId.FAL -> R.drawable.icon_credit_fal
    CreditProviderId.NOVITA -> R.drawable.icon_credit_novita
    CreditProviderId.VERCEL_AI_GATEWAY -> R.drawable.icon_credit_vercel
    CreditProviderId.DEEPINFRA -> R.drawable.icon_credit_deepinfra
    CreditProviderId.TOKENROUTER -> R.drawable.icon_credit_tokenrouter
    CreditProviderId.OLLAMA -> R.drawable.icon_credit_ollama
}

@Composable
internal fun CreditArtwork(provider: CreditProviderId, size: androidx.compose.ui.unit.Dp = 30.dp) {
    com.usagelimits.ui.ProviderArtwork(creditIcon(provider), null, Modifier.size(size))
}

/**
 * The low-balance field as typed. Blank clears the figure; a comma is accepted as the decimal
 * mark because that is what a German keyboard offers.
 */
internal sealed interface ThresholdInput {
    data object Blank : ThresholdInput
    data object Invalid : ThresholdInput
    data class Value(val amount: BigDecimal) : ThresholdInput
}

internal fun parseThreshold(text: String): ThresholdInput {
    if (text.isBlank()) return ThresholdInput.Blank
    val amount = CreditNumbers.parse(text.trim().replace(',', '.'))
    return if (amount != null && amount.signum() > 0) ThresholdInput.Value(amount) else ThresholdInput.Invalid
}

/** One credit account: identity, status, the amount left, and when it was read. */
@Composable
fun CreditCard(
    entry: CreditEntry,
    nowMs: Long,
    staleAfterMs: Long,
    modifier: Modifier = Modifier,
    onClick: (() -> Unit)? = null,
    /** Retry beside a failed read; null hides it. */
    onRetry: (() -> Unit)? = null,
    compact: Boolean = false,
    syncIntervalMinutes: Int = AppSettings.DEFAULT_SYNC_INTERVAL_MINUTES,
) {
    val account = entry.account
    val error = creditStatusMessage(entry, nowMs)
    val freshness = if (compact) null else account.provider.displayName + " · " +
        Countdown.freshnessLabel(entry.lastSuccessfulSync, nowMs, rememberCountdownTexts())
    val largeText = LocalDensity.current.fontScale >= LargeTextFontScale
    val severity = CreditSeverity.of(entry, nowMs, staleAfterMs)
    val balances = CreditSeverity.worstFirst(entry)

    UsageCard(modifier = modifier, contentPadding = PaddingValues(if (compact) 8.dp else 16.dp), onClick = onClick) {
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.heightIn(min = if (compact) 20.dp else 44.dp)) {
            CreditArtwork(account.provider, if (compact) 18.dp else 30.dp)
            Spacer(Modifier.width(if (compact) 8.dp else 12.dp))
            Column(modifier = Modifier.weight(1f)) {
                Text(account.label, style = if (compact) MaterialTheme.typography.bodySmall else MaterialTheme.typography.titleMedium,
                    color = UsageColors.Ink)
                if (!largeText && freshness != null) CreditFreshness(freshness)
            }
            StatusMark(severity)
            if (onClick != null) {
                Box(Modifier.width(24.dp), contentAlignment = Alignment.CenterEnd) {
                    Icon(AppIcons.ChevronRight, contentDescription = null, tint = UsageColors.Faint, modifier = Modifier.size(16.dp))
                }
            }
        }
        if (largeText && freshness != null) CreditFreshness(freshness)
        Spacer(Modifier.height(if (compact) 4.dp else 12.dp))
        if (balances.isEmpty()) {
            if (error != null) {
                ErrorBlock(error, onRetry = onRetry)
            } else {
                Text(text = stringResource(R.string.credit_no_balance), style = MaterialTheme.typography.bodyMedium, color = UsageColors.Muted)
            }
        } else {
            Column(verticalArrangement = Arrangement.spacedBy(if (compact) 4.dp else 12.dp)) {
                balances.forEach { balance -> BalanceRow(balance, severity, compact, nowMs) }
            }
            if (error != null) {
                ErrorBlock(
                    message = stringResource(R.string.credit_showing_last_known, error),
                    modifier = Modifier.padding(top = 12.dp),
                    onRetry = onRetry,
                )
            }
        }
        if (!compact) {
            Spacer(Modifier.height(8.dp))
            CreditSyncStatus(entry, nowMs, syncIntervalMinutes)
        }
    }
}

@Composable
private fun CreditFreshness(text: String) {
    Text(text, style = MaterialTheme.typography.bodySmall, color = UsageColors.Faint)
}

/** The amount in ink (never severity-coloured, a real zero included), its cap, and a data bar. */
@Composable
private fun BalanceRow(balance: CreditBalance, accountSeverity: Severity, compact: Boolean, nowMs: Long) {
    val locale = LocalConfiguration.current.locales[0]
    val resources = LocalContext.current.resources
    val countdownTexts = rememberCountdownTexts()
    // The parsers' own labels are stored in English and translated here; any other label is shown as stored.
    val usedAmount = balance.label?.let(::creditBalanceUsedAmount)
    val spentAmounts = balance.label?.let(::creditBalanceSpentAmounts)
    val balanceLabel = when {
        // A lifetime spend travels as a plain figure, so the money format is the reader's own.
        usedAmount != null -> stringResource(
            R.string.credit_balance_used,
            CreditFormat.string(usedAmount, balance.currency, locale),
        )
        // Two spend figures travel the same way, so both read in the reader's own money format.
        spentAmounts != null -> stringResource(
            R.string.credit_balance_spent,
            CreditFormat.string(spentAmounts.first, balance.currency, locale),
            CreditFormat.string(spentAmounts.second, balance.currency, locale),
        )
        else -> balance.label?.let { stored -> creditBalanceLabelRes(stored)?.let { stringResource(it) } ?: stored }
    }
    // A stale or failed account keeps the grey of its age in the bar.
    val barSeverity = if (accountSeverity == Severity.STALE || accountSeverity == Severity.ERROR) Severity.STALE else Severity.HEALTHY
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        // Keep the primary money figure on its own line. A currency suffix (especially in German)
        // must never be squeezed out by the cap or descriptive label beside it.
        Text(
            text = CreditFormat.line(balance, locale, spentThisMonth = { resources.getString(R.string.credit_spent_this_month, it) }),
            style = (if (compact) UsageType.Stamp else UsageType.Money).copy(fontFeatureSettings = "tnum"),
            color = UsageColors.Ink,
        )
        balance.total?.takeIf { !balance.unlimited && balance.remainingPercent != null }?.let { total ->
            Text(
                text = stringResource(R.string.credit_of_total, CreditFormat.string(total, balance.currency, locale)),
                style = UsageType.Figure,
                color = UsageColors.Muted,
            )
        }
        if (!balance.unlimited) balanceLabel?.let {
            Text(it, style = MaterialTheme.typography.bodySmall, color = UsageColors.Muted)
        }
        balance.remainingPercent?.let { percent ->
            // Money, not a quota window: the percent display mode does not apply.
            UsageBar(percent, barSeverity, Modifier.fillMaxWidth(), height = if (compact) 3.dp else 6.dp)
        }
        // A capped key limit refills on a period; the app's existing absolute stamp says when.
        balance.resetsAt?.let { resetAt ->
            Countdown.absoluteResetLabel(resetAt, nowMs, texts = countdownTexts)?.let { stamp ->
                Text(stamp, style = MaterialTheme.typography.bodySmall, color = UsageColors.Faint)
            }
        }
        // An uncapped key has no bar: its existing label says so instead.
        if (balance.unlimited) balanceLabel?.let {
            Text(it, style = MaterialTheme.typography.bodyMedium, color = UsageColors.Muted)
        }
    }
}
