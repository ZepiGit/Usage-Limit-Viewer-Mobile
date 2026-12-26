package com.usagelimits.core.settings

import androidx.datastore.preferences.core.PreferenceDataStoreFactory
import app.cash.turbine.test
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/**
 * The skipped update version is stored outside [AppSettings]: a skip must not re-emit the
 * settings flow and repaint every widget, the same reason `status_icon_eligibility` lives there.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class SkippedUpdateTest {

    @get:Rule
    val settingsFiles = TemporaryFolder()

    @Test
    fun `skipUpdate is read back without emitting a settings change`() = runTest {
        val job = SupervisorJob()
        val scope = CoroutineScope(job + StandardTestDispatcher(testScheduler))
        try {
            val file = File(settingsFiles.root, "usage_limits_settings.preferences_pb")
            // Decoding shares the test's scheduler; otherwise a late emission would go unnoticed.
            val store = SettingsStore(PreferenceDataStoreFactory.create(scope = scope) { file }, StandardTestDispatcher(testScheduler))
            store.settings.test {
                val before = awaitItem()

                store.skipUpdate("0.5.3")

                assertEquals("0.5.3", store.skippedUpdateVersion.first())
                assertEquals("a skip is not a preference change", before, store.settings.first())
                runCurrent()
                expectNoEvents()
            }
        } finally {
            job.cancelAndJoin()
        }
    }
}
