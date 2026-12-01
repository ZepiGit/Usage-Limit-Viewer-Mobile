package com.usagelimits.widget

import android.appwidget.AppWidgetManager
import android.content.Intent
import androidx.glance.appwidget.GlanceAppWidgetManager
import androidx.test.core.app.ApplicationProvider
import androidx.work.Configuration
import androidx.work.WorkManager
import androidx.work.testing.SynchronousExecutor
import androidx.work.testing.WorkManagerTestInitHelper
import com.usagelimits.UsageLimitsApp
import com.usagelimits.core.database.WidgetConfigEntity
import com.usagelimits.core.model.CreditAccount
import com.usagelimits.core.model.CreditBalance
import com.usagelimits.core.model.CreditProviderId
import com.usagelimits.core.model.CreditSnapshot
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.model.UsageSnapshot
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WindowCategory
import com.usagelimits.core.sync.resetTestWorkManager
import com.usagelimits.core.time.EnglishCountdownTexts
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper
import java.math.BigDecimal
import java.time.Instant
import java.time.ZoneId

/**
 * A widget session that is already running draws its local times in the new zone after a zone
 * change, with no new reading.
 *
 * Glance does not restart `provideGlance` on a repaint; the session collects the observed view
 * as Compose state and redraws only when the new value differs from the one it holds. So each
 * test holds the view a running session would hold, changes only the zone source, runs the
 * repaint the zone broadcast asks for (`presentationChanged()`), and checks that the next view
 * differs and that the stamp the widget draws from it is in the new zone. The clock and the zone
 * are variables; the timeout only fails a hung collector. No widget is bound, so the repaint
 * starts no Glance session, and WorkManager is the test manager, which runs no sync.
 *
 * The reset is at 01:30 UTC on 11 January, 5h 30m after "now" (20:00 UTC on 10 January): a
 * weekday stamp in UTC, and 10:30 today in Tokyo (UTC+9), where it is already 05:00 on the 11th.
 */
@RunWith(RobolectricTestRunner::class)
@Config(application = UsageLimitsApp::class, sdk = [36])
class RunningWidgetZoneChangeTest {
    private val app: UsageLimitsApp get() = ApplicationProvider.getApplicationContext()

    private val now = Instant.parse("2025-01-10T20:00:00Z").toEpochMilli()
    private val resetAt = Instant.parse("2025-01-11T01:30:00Z").toEpochMilli()
    private var zone: ZoneId = ZoneId.of("UTC")

    @Before fun setUp() = runBlocking {
        app.startupJob?.join()
        WorkManager.getInstance(app).cancelAllWork().result.get()
        ShadowLooper.idleMainLooper()
        resetTestWorkManager()
        WorkManagerTestInitHelper.initializeTestWorkManager(app, Configuration.Builder().setExecutor(SynchronousExecutor()).build())
        // Keep the repaint's diagnostic timestamp distinct from whatever an earlier test wrote.
        app.container.settingsStore.recordWidgetRefresh(0L)
    }

    @After fun drain() {
        try {
            WorkManager.getInstance(app).cancelAllWork().result.get()
            ShadowLooper.idleMainLooper()
        } finally {
            resetTestWorkManager()
        }
    }

    @Test fun `a running usage widget shows the next reset in the new zone after a zone change`() = runBlocking {
        val repository = app.container.repository
        val account = repository.upsertFromLogin(ProviderId.CLAUDE, "zone", null, "Zone", null, emptyMap())
        repository.saveSnapshot(UsageSnapshot(account.localId, now - 60_000, SnapshotStatus.OK, listOf(
            UsageWindow("5h", "5h limit", WindowCategory.FIVE_HOUR, 40.0, 18_000, resetAt, exhausted = false),
        )))
        val config = WidgetConfigEntity(302, "ALL_ACCOUNTS", null, null, now)
        app.container.widgetConfigDao.upsert(config)
        val glanceId = checkNotNull(GlanceAppWidgetManager(app).getGlanceIdBy(
            Intent().putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, config.appWidgetId)))

        val views = Channel<WidgetUpdater.WidgetView>(Channel.UNLIMITED)
        val session = launch(start = CoroutineStart.UNDISPATCHED) {
            WidgetUpdater.observe(app, glanceId, now = { now }, zone = { zone }).collect { views.send(it) }
        }
        try {
            val before = withTimeout(10_000) { views.receive() }
            val shownBefore = checkNotNull(nextResetStamp(before.snapshot, before.zone, EnglishCountdownTexts, now))
            assertTrue("UTC shows 1:30: $shownBefore", "1:30" in shownBefore)
            assertFalse("UTC does not show Tokyo's time: $shownBefore", "10:30" in shownBefore)

            zone = ZoneId.of("Asia/Tokyo")
            app.container.publication.presentationChanged()

            val after = withTimeout(10_000) { views.receive() }
            assertNotEquals("a running session redraws only for a view that differs", before, after)
            val shownAfter = checkNotNull(nextResetStamp(after.snapshot, after.zone, EnglishCountdownTexts, now))
            assertTrue("the next reset is shown at Tokyo's 10:30: $shownAfter", "10:30" in shownAfter)
        } finally {
            session.cancelAndJoin()
            views.close()
        }
    }

    @Test fun `a running Credits widget shows its As of time in the new zone after a zone change`() = runBlocking {
        val fetchedAt = resetAt
        val credit = CreditAccount("zone-credit", CreditProviderId.FAL, "Zone", "credit:zone-credit", createdAt = fetchedAt)
        app.container.creditRepository.upsert(credit, CreditSnapshot(credit.id, listOf(CreditBalance("USD", BigDecimal(100))), fetchedAt))

        val snapshots = Channel<CreditWidgetSnapshot>(Channel.UNLIMITED)
        val session = launch(start = CoroutineStart.UNDISPATCHED) {
            WidgetUpdater.observeCredits(app, now = { fetchedAt + 60_000 }, zone = { zone }).collect { snapshots.send(it) }
        }
        try {
            val before = withTimeout(10_000) { snapshots.receive() }
            val shownBefore = statusText(before.rows.single(), EnglishCreditWidgetTexts, before.zone, fetchedAt + 60_000)
            assertTrue("UTC shows 1:30: $shownBefore", "1:30" in shownBefore)
            assertFalse("UTC does not show Tokyo's time: $shownBefore", "10:30" in shownBefore)

            zone = ZoneId.of("Asia/Tokyo")
            app.container.publication.presentationChanged()

            val after = withTimeout(10_000) { snapshots.receive() }
            assertNotEquals("a running session redraws only for a snapshot that differs", before, after)
            assertEquals("no balance or reading changed", before.rows, after.rows)
            val shownAfter = statusText(after.rows.single(), EnglishCreditWidgetTexts, after.zone, fetchedAt + 60_000)
            assertTrue("the As of time is Tokyo's 10:30: $shownAfter", "10:30" in shownAfter)
        } finally {
            session.cancelAndJoin()
            snapshots.close()
        }
    }
}
