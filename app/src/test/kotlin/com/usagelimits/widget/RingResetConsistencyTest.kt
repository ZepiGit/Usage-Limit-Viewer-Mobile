package com.usagelimits.widget

import android.content.Context
import android.content.res.Configuration
import androidx.test.core.app.ApplicationProvider
import com.usagelimits.core.model.PercentDisplay
import com.usagelimits.core.model.Severity
import com.usagelimits.core.model.WindowCategory
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Locale
import java.util.TimeZone

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "en")
class RingResetConsistencyTest {

    private val context: Context = ApplicationProvider.getApplicationContext()

    @Test
    fun `visible and spoken resets share the midnight time form in English and German`() {
        val now = Instant.parse("2026-09-09T23:59:59Z").toEpochMilli()
        val resetAt = Instant.parse("2026-09-10T00:00:00Z").toEpochMilli()
        val previousZone = TimeZone.getDefault()
        TimeZone.setDefault(TimeZone.getTimeZone(ZoneOffset.UTC))
        try {
            for (locale in listOf(Locale.US, Locale.GERMANY)) {
                val configuration = Configuration(context.resources.configuration).apply { setLocale(locale) }
                val localized = context.createConfigurationContext(configuration)
                val row = WidgetRow("Weekly", WindowCategory.WEEKLY, 60.0, resetAt, Severity.HEALTHY)
                val account = WidgetAccount("a", "Claude", null, listOf(row), Severity.HEALTHY, representative = row)
                val visible = compactRingReset(localized, resetAt, ZoneOffset.UTC, nowMs = now)
                val spoken = ringDescription(localized.resources, account,
                    row.presentation(null, PercentDisplay.LEFT), nowMs = now)
                val reset = Instant.ofEpochMilli(resetAt).atZone(ZoneOffset.UTC)
                val weekday = DateTimeFormatter.ofPattern("EEE", locale).format(reset)
                val time = DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT).withLocale(locale).format(reset)
                val expected = "$weekday $time"
                val spokenPrefix = if (locale == Locale.GERMANY) "Reset" else "Resets"
                assertEquals("$locale visible reset", expected, visible)
                assertTrue("$locale speech should contain '$spokenPrefix $expected': $spoken",
                    "$spokenPrefix $expected" in spoken)
            }
        } finally {
            TimeZone.setDefault(previousZone)
        }
    }
}
