package com.usagelimits.core.model

import kotlinx.serialization.Serializable
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant
import java.time.ZoneId

class UsageTrendsTest {
    @Serializable
    private data class Table(
        val description: String,
        val originMs: Long,
        val vectors: List<Vector>,
        val retention: Retention,
        val capture: Capture,
    ) {
        fun time(minutes: Int) = originMs + minutes * 60_000L
        fun sample(row: Reading) = UsageSample(row.id, time(row.minute), row.reset?.let(::time), row.used)
    }

    @Serializable
    private data class Reading(val id: String, val minute: Int, val reset: Int?, val used: Double)

    @Serializable
    private data class Vector(
        val name: String,
        val zone: String,
        val now: Int,
        val current: Int,
        val readings: List<Reading>,
        val daily: List<Double?>,
        val forecast: Int?,
    )

    @Serializable
    private data class Retention(
        val now: Int,
        val capacity: Int,
        val fiveMinuteWindows: List<String>,
        val dailyAtMidnightUTC: List<Double?>,
        val readings: List<Reading>,
        val keep: List<Int>,
    )

    @Serializable
    private data class Capture(
        val windows: List<Window>,
        val ok: List<String>,
        val partial: List<String>,
        val failed: List<String>,
    )

    @Serializable
    private data class Window(val id: String, val used: Double?, val measured: Boolean, val exhausted: Boolean)

    private val table = SharedVectors.parse(SharedVectors.file("usage-trends.json").readText(), Table.serializer())

    private fun UsageSample.window() = UsageWindow(
        windowId, windowId, WindowCategory.OTHER, usedPercent, null, resetAt, usedPercent == 100.0,
    )

    @Test
    fun `daily points and live forecasts match the shared local calendar vectors`() {
        assertTrue(table.vectors.isNotEmpty())
        for (vector in table.vectors) {
            val samples = vector.readings.map(table::sample)
            val current = samples[vector.current]
            val zone = ZoneId.of(vector.zone)
            val now = table.time(vector.now)
            val days = UsageTrends.daily(samples, current.windowId, now, zone)
            val today = Instant.ofEpochMilli(now).atZone(zone).toLocalDate()
            assertEquals(vector.name, (6L downTo 0L).map(today::minusDays), days.map { it.day })
            assertEquals(vector.name, vector.daily, days.map { it.percentagePoints })

            val window = current.window()
            val snapshot = UsageSnapshot("acct", current.fetchedAt, SnapshotStatus.OK, listOf(window))
            val expected = vector.forecast?.let(table::time)
            assertEquals(vector.name, expected, UsageTrends.forecast(samples, window, snapshot, now))
            if (expected != null) {
                val failed = snapshot.copy(status = SnapshotStatus.FAILED)
                assertNull(vector.name, UsageTrends.forecast(samples, window, failed, now))
                val cached = window.copy(measured = false)
                val partial = snapshot.copy(status = SnapshotStatus.PARTIAL, windows = listOf(cached))
                assertNull(vector.name, UsageTrends.forecast(samples, cached, partial, now))
            }
        }
    }

    @Test
    fun `retention keeps only distinct current observations and bounds dense histories`() {
        val rule = table.retention
        val samples = rule.readings.map(table::sample)
        val now = table.time(rule.now)
        assertEquals(rule.keep.map(samples::get), UsageTrends.retained(samples, now))
        val dense = (0..rule.capacity).map { offset -> UsageSample("a", now - offset * 1000L, null, 2.0) }
        assertEquals(dense.dropLast(1).reversed(), UsageTrends.retained(dense, now))
    }

    @Test
    fun `five minute refreshes preserve eight days and midnight increases for every window`() {
        val rule = table.retention
        val day = 24 * 60
        val now = table.time(8 * day)
        val samples = buildList {
            for (minute in 0..8 * day step 5) {
                for (id in rule.fiveMinuteWindows) {
                    add(UsageSample(id, table.time(minute), null, (minute / day).toDouble()))
                }
            }
        }
        val history = UsageTrends.retained(samples, now)
        for (id in rule.fiveMinuteWindows) {
            val days = UsageTrends.daily(history, id, now, ZoneId.of("UTC"))
            assertEquals(id, rule.dailyAtMidnightUTC, days.map { it.percentagePoints })
        }
        assertEquals(samples.size, history.size)
    }

    @Test
    fun `only measured usable windows enter the history on a successful read`() {
        val rule = table.capture
        val windows = rule.windows.map {
            UsageWindow(it.id, it.id, WindowCategory.OTHER, it.used, null, table.time(10), it.exhausted, measured = it.measured)
        }
        for ((status, ids) in listOf(
            SnapshotStatus.OK to rule.ok, SnapshotStatus.PARTIAL to rule.partial, SnapshotStatus.FAILED to rule.failed,
        )) {
            val snapshot = UsageSnapshot("acct", table.originMs, status, windows)
            val expected = ids.map { id ->
                val source = rule.windows.single { it.id == id }
                UsageSample(id, table.originMs, table.time(10), requireNotNull(source.used))
            }
            assertEquals(status.name, expected, UsageTrends.samples(snapshot))
        }
    }
}
