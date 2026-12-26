package com.usagelimits.feature.accounts

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.usagelimits.R
import com.usagelimits.UsageLimitsApp
import com.usagelimits.core.model.DailyUsage
import com.usagelimits.core.model.Severity
import com.usagelimits.core.model.UsageSample
import com.usagelimits.core.model.UsageSnapshot
import com.usagelimits.core.model.UsageTrends
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.time.Countdown
import com.usagelimits.ui.components.ErrorBlock
import com.usagelimits.ui.components.RuleDivider
import com.usagelimits.ui.components.SectionHeader
import com.usagelimits.ui.components.SkeletonBar
import com.usagelimits.ui.components.UsageBar
import com.usagelimits.ui.components.UsageCard
import com.usagelimits.ui.text.rememberCountdownTexts
import com.usagelimits.ui.text.windowLabelRes
import com.usagelimits.ui.theme.UsageColors
import com.usagelimits.ui.theme.UsageType
import java.text.NumberFormat
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

private data class WindowTrend(val days: List<DailyUsage>, val forecast: Long?)

private class AccountTrends(
    val zone: ZoneId,
    val from: Long,
    val until: Long,
    val windows: List<WindowTrend>,
)

private fun trends(
    samples: List<UsageSample>, snapshot: UsageSnapshot, nowMs: Long, zone: ZoneId,
): AccountTrends {
    val today = Instant.ofEpochMilli(nowMs).atZone(zone).toLocalDate()
    var until = today.plusDays(1).atStartOfDay(zone).toInstant().toEpochMilli()
    fun boundary(at: Long) { if (at > nowMs && at < until) until = at }
    boundary(snapshot.fetchedAt)
    boundary(snapshot.fetchedAt + Severity.STALE_AFTER_MS)
    // Daily totals include readings up to now. Forecasts also lose old baselines and recent
    // increases, even on a day without a new reading. The six-hour lower bound is inclusive.
    val grouped = samples.groupBy { sample ->
        boundary(sample.fetchedAt)
        boundary(sample.fetchedAt + UsageTrends.LOOKBACK_MS + 1)
        boundary(sample.fetchedAt + Severity.STALE_AFTER_MS)
        sample.windowId
    }
    val windows = snapshot.windows.map { window ->
        val history = grouped[window.id].orEmpty()
        val forecast = UsageTrends.forecast(history, window, snapshot, nowMs)
        forecast?.let(::boundary)
        WindowTrend(UsageTrends.daily(history, window.id, nowMs, zone), forecast)
    }
    return AccountTrends(zone, nowMs, until, windows)
}

@Composable
internal fun UsageHistory(accountId: String, snapshot: UsageSnapshot, nowMs: Long, stale: Boolean) {
    val app = LocalContext.current.applicationContext as? UsageLimitsApp
    HistoryChart(snapshot, nowMs, stale, read = app?.let {
        { withContext(Dispatchers.IO) { it.container.repository.history(accountId) } }
    })
}

@Composable
internal fun HistoryChart(
    snapshot: UsageSnapshot,
    nowMs: Long,
    stale: Boolean,
    read: (suspend () -> List<UsageSample>)?,
    computation: CoroutineDispatcher = Dispatchers.Default,
) {
    val zone = ZoneId.systemDefault()
    var samples by remember(snapshot) { mutableStateOf<List<UsageSample>?>(null) }
    var result by remember(snapshot) { mutableStateOf<AccountTrends?>(null) }
    var failed by remember(snapshot) { mutableStateOf(false) }
    val history = result
    // Keep the chart in place when only the clock or time zone changed.
    if (read != null && !failed && (history == null || history.zone != zone || nowMs !in history.from until history.until)) {
        LaunchedEffect(snapshot, zone, nowMs) {
            try {
                val readings = samples ?: read().also { samples = it }
                result = withContext(computation) { trends(readings, snapshot, nowMs, zone) }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                failed = true
            }
        }
    }
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        SectionHeader(stringResource(R.string.history_title), Modifier.semantics { heading() })
        when {
            read == null -> HistoryNote(stringResource(R.string.history_unavailable))
            failed -> UsageCard {
                ErrorBlock(stringResource(R.string.history_unavailable), onRetry = { result = null; failed = false })
            }
            history == null -> SkeletonBar(16.dp)
            else -> {
                HistoryNote(stringResource(R.string.history_explanation))
                UsageCard {
                    snapshot.windows.forEachIndexed { index, window ->
                        if (index > 0) RuleDivider(Modifier.padding(vertical = 12.dp))
                        key(snapshot.accountId, window.id) {
                            WindowHistory(window, snapshot, history.windows[index], nowMs, stale)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun WindowHistory(
    window: UsageWindow,
    snapshot: UsageSnapshot,
    trend: WindowTrend,
    nowMs: Long,
    stale: Boolean,
) {
    val name = windowLabelRes(window.label, window.category, window.scope)?.let { stringResource(it) } ?: window.label
    val title = window.group?.takeIf { it != name }?.let { stringResource(R.string.history_group_window, it, name) } ?: name
    val days = trend.days
    val today = days.last().day
    val peak = days.maxOfOrNull { it.percentagePoints ?: 0.0 } ?: 0.0
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Text(title, Modifier.semantics { heading() }, style = MaterialTheme.typography.labelLarge, color = UsageColors.Ink)
        val forecast = when {
            window.resetElapsedAt(snapshot.fetchedAt, nowMs) -> stringResource(R.string.history_reset)
            stale || snapshot.isStaleAt(nowMs) || !window.measured -> stringResource(R.string.history_stale)
            window.severity == Severity.EXHAUSTED -> stringResource(R.string.history_exhausted)
            window.resetAt == null -> stringResource(R.string.history_unknown_reset)
            else -> trend.forecast?.takeIf { it > nowMs }?.let {
                stringResource(R.string.history_forecast, Countdown.format(it - nowMs, rememberCountdownTexts()))
            } ?: stringResource(R.string.history_insufficient)
        }
        HistoryNote(forecast)
        if (days.none { it.percentagePoints != null }) {
            HistoryNote(stringResource(R.string.history_empty))
        } else {
            val locale = LocalConfiguration.current.locales[0]
            val pattern = rememberCountdownTexts().resetDatePattern()
            val date = remember(locale, pattern) { DateTimeFormatter.ofPattern(pattern, locale) }
            val number = remember(locale) { NumberFormat.getNumberInstance(locale).apply { maximumFractionDigits = 1 } }
            days.forEachIndexed { index, day ->
                if (index > 0) RuleDivider(Modifier.padding(vertical = 4.dp))
                val label = if (day.day == today) stringResource(R.string.resets_today) else date.format(day.day)
                key(day.day) { HistoryDay(title, label, day, peak, number) }
            }
        }
    }
}

@Composable
private fun HistoryDay(title: String, label: String, day: DailyUsage, peak: Double, number: NumberFormat) {
    val points = day.percentagePoints
    val value = when {
        points == null -> stringResource(R.string.history_no_data)
        points > 0 && points < 0.1 -> stringResource(R.string.history_small_value)
        else -> number.format(points)
    }
    val spoken = if (points == null) stringResource(R.string.history_missing_spoken, title, label)
        else stringResource(R.string.history_day_spoken, title, label, value)
    Column(Modifier.clearAndSetSemantics { contentDescription = spoken }, verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(label, Modifier.weight(1f), style = MaterialTheme.typography.bodySmall, color = UsageColors.Muted)
            Text(value, style = UsageType.Stamp, color = UsageColors.Ink)
        }
        if (points != null) {
            // A day can cover several reset periods. Scale to the busiest day, not to one quota.
            UsageBar(
                if (peak > 0) points / peak * 100 else 0.0,
                Severity.HEALTHY,
                Modifier.fillMaxWidth(),
                height = 8.dp,
            )
        } else {
            Spacer(Modifier.height(6.dp))
        }
    }
}

@Composable
private fun HistoryNote(text: String) {
    Text(text, style = MaterialTheme.typography.bodySmall, color = UsageColors.Muted)
}
