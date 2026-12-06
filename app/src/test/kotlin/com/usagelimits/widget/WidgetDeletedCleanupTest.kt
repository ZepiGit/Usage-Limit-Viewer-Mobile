package com.usagelimits.widget

import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Intent
import androidx.test.core.app.ApplicationProvider
import com.usagelimits.UsageLimitsApp
import com.usagelimits.core.database.WidgetConfigEntity
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper

/** Removing a widget from the home screen removes its saved settings, and only its own. */
@RunWith(RobolectricTestRunner::class)
@Config(application = UsageLimitsApp::class, sdk = [36])
class WidgetDeletedCleanupTest {
    private val app: UsageLimitsApp get() = ApplicationProvider.getApplicationContext()
    private val dao get() = app.container.widgetConfigDao

    @Before fun initializeApplication() {
        runBlocking { app.startupJob?.join() }
    }

    @Test fun `a deleted widget's saved settings are removed and a neighbour's stay`() {
        runBlocking {
            dao.upsert(WidgetConfigEntity(41, "CLOSEST_RESETS", null, null, 1L))
            dao.upsert(WidgetConfigEntity(42, "CLOSEST_RESETS", null, null, 1L))
        }

        app.sendBroadcast(
            Intent(AppWidgetManager.ACTION_APPWIDGET_DELETED)
                .setComponent(ComponentName(app, CreditsWidgetReceiver::class.java))
                .putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, 41),
        )
        // The delete is a suspend call that finishes off the main thread; idle until it has
        // landed. The bound only ends a run in which it never does, and the assertion fails it.
        var attempts = 0
        do {
            ShadowLooper.idleMainLooper()
        } while (runBlocking { dao.get(41) } != null && ++attempts < 1_000)

        assertNull("the removed widget's row is gone", runBlocking { dao.get(41) })
        assertNotNull("the other widget keeps its row", runBlocking { dao.get(42) })
    }
}
