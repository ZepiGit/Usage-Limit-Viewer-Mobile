package com.usagelimits.widget

import android.content.Intent
import androidx.test.core.app.ApplicationProvider
import androidx.work.Configuration
import androidx.work.WorkManager
import androidx.work.testing.SynchronousExecutor
import androidx.work.testing.WorkManagerTestInitHelper
import com.usagelimits.UsageLimitsApp
import com.usagelimits.core.di.AppContainer
import com.usagelimits.core.sync.Publication
import com.usagelimits.core.sync.resetTestWorkManager
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper
import org.robolectric.util.ReflectionHelpers
import java.util.concurrent.atomic.AtomicInteger

/**
 * A time-zone change repaints the placed widgets once.
 *
 * Their reset and "As of" stamps are local times formatted when they render, and nothing in the
 * cache moves with the zone. The broadcast goes through Robolectric's delivery to the receivers
 * the manifest declares, so the test also covers the manifest's intent filter. The publication
 * is a counting substitute that returns at once: delivery and the request both run on the main
 * looper, so idling it decides the count, and no WorkManager work or Glance session is started.
 */
@RunWith(RobolectricTestRunner::class)
@Config(application = UsageLimitsApp::class, sdk = [36])
class WidgetTimeZoneRepaintTest {
    private val app: UsageLimitsApp get() = ApplicationProvider.getApplicationContext()
    private lateinit var originalContainer: AppContainer
    private val presentationRequests = AtomicInteger()

    @Before fun setUp() {
        runBlocking { app.startupJob?.join() }
        WorkManager.getInstance(app).cancelAllWork().result.get()
        resetTestWorkManager()
        WorkManagerTestInitHelper.initializeTestWorkManager(app, Configuration.Builder().setExecutor(SynchronousExecutor()).build())
        originalContainer = app.container
        ReflectionHelpers.setField(app, "container", object : AppContainer(app) {
            override val publication: Publication = object : Publication {
                override suspend fun cacheMoved() = Unit
                override suspend fun presentationChanged() { presentationRequests.incrementAndGet() }
                override suspend fun notificationsAllowedAgain() = Unit
            }
        })
    }

    @After fun tearDown() {
        try {
            WorkManager.getInstance(app).cancelAllWork().result.get()
            ShadowLooper.idleMainLooper()
        } finally {
            ReflectionHelpers.setField(app, "container", originalContainer)
            resetTestWorkManager()
        }
    }

    @Test fun `a time zone change asks for one repaint of the widgets`() {
        app.sendBroadcast(Intent(Intent.ACTION_TIMEZONE_CHANGED).putExtra(Intent.EXTRA_TIMEZONE, "Asia/Tokyo"))
        ShadowLooper.idleMainLooper()

        assertEquals("one presentation event for every widget", 1, presentationRequests.get())
    }
}
