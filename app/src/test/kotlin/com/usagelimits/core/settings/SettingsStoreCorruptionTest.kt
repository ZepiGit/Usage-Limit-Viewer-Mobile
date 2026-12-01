package com.usagelimits.core.settings

import android.app.Application
import androidx.datastore.preferences.preferencesDataStoreFile
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * The settings file can arrive unreadable (a torn write, a corrupt filesystem). Every collector of
 * the settings flow died on the first read of such a file, so the app crashed on every launch
 * until its data was cleared, which also removed the accounts.
 */
@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class, sdk = [36])
class SettingsStoreCorruptionTest {

    @Test
    fun `a corrupt settings file falls back to the defaults and is written afresh`() = runTest {
        val context = ApplicationProvider.getApplicationContext<Application>()
        val file = context.preferencesDataStoreFile("usage_limits_settings")
        file.parentFile?.mkdirs()
        // Bytes that are no preferences file: a varint that never ends.
        file.writeBytes(byteArrayOf(-1, -1, -1, -1, -1))
        val store = SettingsStore(context)

        assertEquals(AppSettings(), store.settings.first())

        store.setSyncInterval(15)
        assertEquals(15, store.settings.first().syncIntervalMinutes)
        store.setSyncInterval(AppSettings.DEFAULT_SYNC_INTERVAL_MINUTES)
    }
}
