package com.usagelimits.widget

import android.appwidget.AppWidgetHostView
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProviderInfo
import android.content.ComponentName
import android.view.View
import android.view.ViewGroup
import android.widget.ImageView
import android.widget.TextView
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.glance.ExperimentalGlanceApi
import androidx.glance.appwidget.GlanceAppWidgetManager
import androidx.glance.appwidget.runComposition
import androidx.test.core.app.ApplicationProvider
import com.usagelimits.UsageLimitsApp
import com.usagelimits.core.database.WidgetConfigEntity
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.model.UsageSnapshot
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WindowCategory
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper
import kotlin.math.roundToInt

/**
 * An account the app has never read has no last known data, so no widget may claim it has.
 *
 * Three accounts, each placed alone in Usage Bars (which writes the note under the account title)
 * and Account Rings (which speaks it): one whose first update failed, one with no reading at all
 * yet, and one whose update failed after a successful reading, which keeps "last known data".
 */
@OptIn(ExperimentalGlanceApi::class, ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(application = UsageLimitsApp::class, sdk = [36], qualifiers = "en-mdpi")
class NeverReadWidgetWordingTest {
    private var nextWidgetId = 900

    @Before fun initializeApplication() {
        runBlocking { ApplicationProvider.getApplicationContext<UsageLimitsApp>().startupJob?.join() }
    }

    private val app get() = ApplicationProvider.getApplicationContext<UsageLimitsApp>()

    @After fun drain() {
        try {
            androidx.work.WorkManager.getInstance(app).cancelAllWork().result.get()
            ShadowLooper.idleMainLooper()
        } finally {
            com.usagelimits.core.sync.resetTestWorkManager()
        }
    }

    @Test fun `a never read account is not said to have last known data`() = assertNotes(
        failedFirst = "Update failed · no data yet",
        notRead = "Not read yet",
        retained = "Update failed · last known data",
    )

    @Config(qualifiers = "de-mdpi")
    @Test fun `a never read account is not said to have last known data in German`() = assertNotes(
        failedFirst = "Aktualisierung fehlgeschlagen · noch keine Daten",
        notRead = "Noch nicht gelesen",
        retained = "Aktualisierung fehlgeschlagen · zuletzt bekannte Daten",
    )

    private fun assertNotes(failedFirst: String, notRead: String, retained: String) = runTest {
        val repository = app.container.repository
        val now = System.currentTimeMillis()
        suspend fun account(key: String) = repository.upsertFromLogin(ProviderId.CLAUDE, key,
            "fixture@example.invalid", key, "Pro", emptyMap()).localId
        // The first update fails: the stored row is FAILED with no windows and no measurement.
        val failedFirstId = account("failed-first").also { repository.saveFailure(it, "No network connection", now) }
        // Added, not yet synced: no snapshot row at all.
        val notReadId = account("not-read")
        // Read once, then a failed update that keeps the reading.
        val retainedId = account("retained").also { id ->
            repository.saveSnapshot(UsageSnapshot(id, now, SnapshotStatus.OK, windows = listOf(
                UsageWindow("week", "Weekly", WindowCategory.WEEKLY, 63.0, 604_800, now + 86_400_000, false))))
            repository.saveFailure(id, "No network connection", now)
        }
        val notes = listOf(failedFirstId to failedFirst, notReadId to notRead, retainedId to retained)
        val settings = app.container.settingsStore
        val originalIcon = settings.settings.first().providerIcons[ProviderId.CLAUDE.id] ?: "claudecode-color"
        Dispatchers.setMain(UnconfinedTestDispatcher(testScheduler))
        try {
            // The default Claude Code artwork draws a bitmap legacy graphics cannot create; the
            // other widget rendering tests place the plain catalog mark for the same reason.
            settings.setProviderIcon(ProviderId.CLAUDE.id, "claude-color")
            for ((id, note) in notes) {
                val others = notes.map { it.second } - note
                inspect("DetailedUsageWidget", id, DpSize(300.dp, 260.dp)) { root ->
                    val text = textViews(root).map { it.text.toString() }
                    assertTrue("Usage Bars writes '$note', got $text", note in text)
                    others.forEach { assertTrue("Usage Bars does not write '$it', got $text", it !in text) }
                }
                inspect("MinimalUsageWidget", id, DpSize(180.dp, 110.dp)) { root ->
                    if (id != retainedId) {
                        val text = textViews(root).map { it.text.toString() }
                        assertTrue("Account Rings writes '$note', got $text", note in text)
                    }
                    val speech = ringImages(root).single().contentDescription.toString()
                    assertTrue("Account Rings speaks '$note': $speech", note in speech)
                    others.forEach { assertTrue("Account Rings does not speak '$it': $speech", it !in speech) }
                }
            }
        } finally {
            try {
                settings.setProviderIcon(ProviderId.CLAUDE.id, originalIcon)
            } finally {
                Dispatchers.resetMain()
            }
        }
    }

    /** Composes [widgetName] for [accountId] at [size] and hands the laid-out view to [check]. */
    private suspend fun inspect(widgetName: String, accountId: String, size: DpSize, check: (View) -> Unit) {
        val placed = WidgetUpdater.allWidgets.first { it.name == widgetName }
        val config = WidgetConfigEntity(nextWidgetId++, "CUSTOM", null, null, System.currentTimeMillis(),
            customAccountIdsJson = "[\"$accountId\"]")
        app.container.widgetConfigDao.upsert(config)
        shadowOf(AppWidgetManager.getInstance(app)).addBoundWidget(config.appWidgetId, AppWidgetProviderInfo().apply {
            provider = ComponentName(app, placed.receiver)
        })
        placed.widget().runComposition(app,
            id = GlanceAppWidgetManager(app).getGlanceIdBy(config.appWidgetId), sizes = listOf(size)).first { remote ->
            val host = AppWidgetHostView(app).apply { setAppWidget(config.appWidgetId, null) }
            val view = remote.apply(app, host)
            host.addView(view)
            remote.reapply(app, view)
            ShadowLooper.idleMainLooper()
            val density = app.resources.displayMetrics.density
            val width = (size.width.value * density).roundToInt()
            val height = (size.height.value * density).roundToInt()
            view.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(height, View.MeasureSpec.EXACTLY))
            view.layout(0, 0, width, height)
            check(view)
            true
        }
    }

    private fun textViews(view: View): List<TextView> = buildList {
        if (view is TextView) add(view)
        if (view is ViewGroup) for (index in 0 until view.childCount) addAll(textViews(view.getChildAt(index)))
    }

    private fun ringImages(view: View): List<ImageView> = buildList {
        if (view is ImageView && !view.contentDescription.isNullOrBlank()) add(view)
        if (view is ViewGroup) for (index in 0 until view.childCount) addAll(ringImages(view.getChildAt(index)))
    }
}
