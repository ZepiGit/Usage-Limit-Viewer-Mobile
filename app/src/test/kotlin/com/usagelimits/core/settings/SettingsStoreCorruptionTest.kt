package com.usagelimits.core.settings

import androidx.datastore.preferences.core.PreferenceDataStoreFactory
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/**
 * The settings file can arrive unreadable (a torn write, a corrupt filesystem). Every collector of
 * the settings flow died on the first read of such a file, so the app crashed on every launch
 * until its data was cleared, which also removed the accounts.
 */
class SettingsStoreCorruptionTest {

    @get:Rule
    val settingsFiles = TemporaryFolder()

    @Test
    fun `a corrupt settings file falls back to the defaults and is written afresh`() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val file = settingsFiles.newFile("usage_limits_settings.preferences_pb")
            // Bytes that are no preferences file: a varint that never ends.
            file.writeBytes(byteArrayOf(-1, -1, -1, -1, -1))
            val dataStore = PreferenceDataStoreFactory.create(scope = scope, corruptionHandler = settingsCorruptionHandler) {
                file
            }
            val store = SettingsStore(dataStore)

            assertEquals(AppSettings(), store.settings.first())

            store.setSyncInterval(15)
            assertEquals(15, store.settings.first().syncIntervalMinutes)
        } finally {
            scope.cancel()
        }
    }
}
