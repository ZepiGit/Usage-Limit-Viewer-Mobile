package com.usagelimits.core.model

import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import kotlin.math.roundToLong

/** A single account's history is keyed by window and fetch time, never by its display label. */
data class UsageSample(
    val windowId: String,
    val fetchedAt: Long,
    val resetAt: Long?,
    val usedPercent: Double,
)

/** Null means no comparable readings. Zero means the meter was observed to stay flat. */
data class DailyUsage(val day: LocalDate, val percentagePoints: Double?)

object UsageTrends {
    private const val HOUR_MS = 3_600_000L
    private const val DAYS = 7
    // Keep a baseline before the first local day, including weeks with a clock change.
    const val RETENTION_MS = 8 * 24 * HOUR_MS
    // Eight days at five-minute intervals take 2,305 samples per window, including both endpoints.
    const val MAX_SAMPLES = 32_768
    private const val MAX_GAP_MS = 4 * HOUR_MS
    internal const val LOOKBACK_MS = 6 * HOUR_MS
    private const val MIN_SPAN_MS = 10 * 60_000L

    fun samples(snapshot: UsageSnapshot): List<UsageSample> {
        if (snapshot.status == SnapshotStatus.FAILED) return emptyList()
        return snapshot.windows.mapNotNull { it.sample(snapshot.fetchedAt) }
    }

    private fun UsageWindow.sample(at: Long): UsageSample? {
        val used = usedPercent ?: return null
        if (!measured || remainingPercent == null || hasConflictingAvailability) return null
        return UsageSample(id, at, resetAt, used)
    }

    /** Pass the previous history followed by the new readings; a corrected reading wins a tie. */
    fun retained(samples: List<UsageSample>, nowMs: Long): List<UsageSample> {
        val cutoff = nowMs - RETENTION_MS
        val history = ordered(samples) { it.fetchedAt in cutoff..nowMs && it.usedPercent in 0.0..100.0 }
        if (history.size > MAX_SAMPLES) history.subList(0, history.size - MAX_SAMPLES).clear()
        return history
    }

    /** Attribute a delta to the local day it was observed, without interpolating across missing days. */
    fun daily(
        samples: List<UsageSample>,
        windowId: String,
        nowMs: Long,
        zone: ZoneId = ZoneId.systemDefault(),
    ): List<DailyUsage> {
        val today = Instant.ofEpochMilli(nowMs).atZone(zone).toLocalDate()
        val first = today.minusDays(DAYS - 1L)
        val starts = LongArray(DAYS) { first.plusDays(it.toLong()).atStartOfDay(zone).toInstant().toEpochMilli() }
        val from = starts.first() - MAX_GAP_MS
        val history = ordered(samples) { it.windowId == windowId && it.fetchedAt in from..nowMs }
        val totals = arrayOfNulls<Double>(DAYS)
        var day = 0
        for (i in 1 until history.size) {
            val current = history[i]
            if (current.fetchedAt < starts.first()) continue
            val delta = current.changeSince(history[i - 1]) ?: continue
            while (day + 1 < DAYS && current.fetchedAt >= starts[day + 1]) day++
            totals[day] = (totals[day] ?: 0.0) + delta
        }
        return List(DAYS) { DailyUsage(first.plusDays(it.toLong()), totals[it]) }
    }

    /** Estimated exhaustion in epoch milliseconds, only while the current cycle is still open. */
    fun forecast(
        samples: List<UsageSample>,
        window: UsageWindow,
        snapshot: UsageSnapshot,
        nowMs: Long,
    ): Long? {
        val reset = window.resetAt ?: return null
        if (reset <= nowMs || snapshot.status == SnapshotStatus.FAILED || snapshot.isStaleAt(nowMs)) return null
        val latest = window.sample(snapshot.fetchedAt) ?: return null
        if (latest.usedPercent >= 100.0 || latest.fetchedAt > nowMs) return null
        val from = nowMs - LOOKBACK_MS
        val history = ordered(samples) { it.windowId == window.id && it.fetchedAt in from..nowMs }
        if (history.lastOrNull() != latest) return null

        // Walk only the uninterrupted suffix: a correction, reset or gap starts a new baseline.
        var start = history.lastIndex
        var recentIncrease = false
        while (start > 0) {
            val current = history[start]
            val change = current.changeSince(history[start - 1]) ?: break
            if (change > 0 && nowMs - current.fetchedAt < Severity.STALE_AFTER_MS) recentIncrease = true
            start--
        }
        val first = history[start]
        val span = latest.fetchedAt - first.fetchedAt
        if (!recentIncrease || history.size - start < 3 || span < MIN_SPAN_MS) return null
        val delay = span * (100.0 - latest.usedPercent) / (latest.usedPercent - first.usedPercent)
        if (delay >= reset.toDouble() - latest.fetchedAt) return null
        val estimate = latest.fetchedAt + delay.roundToLong()
        return estimate.takeIf { it > nowMs && it < reset }
    }

    private fun UsageSample.changeSince(previous: UsageSample): Double? {
        if (fetchedAt - previous.fetchedAt !in 1..MAX_GAP_MS || previous.resetAt != resetAt ||
            (resetAt != null && resetAt <= fetchedAt) || previous.usedPercent !in 0.0..100.0 ||
            usedPercent !in previous.usedPercent..100.0
        ) return null
        return usedPercent - previous.usedPercent
    }

    private val byTime = compareBy<UsageSample>({ it.fetchedAt }, { it.windowId })

    private inline fun ordered(samples: List<UsageSample>, include: (UsageSample) -> Boolean): MutableList<UsageSample> {
        val result = samples.filterTo(ArrayList(), include)
        result.sortWith(byTime)
        var kept = 0
        for (sample in result) {
            if (kept > 0) {
                val previous = result[kept - 1]
                if (previous.fetchedAt == sample.fetchedAt && previous.windowId == sample.windowId) kept--
            }
            result[kept++] = sample
        }
        if (kept < result.size) result.subList(kept, result.size).clear()
        return result
    }
}
