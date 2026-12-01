package com.usagelimits.core.settings

import androidx.datastore.preferences.core.PreferenceDataStoreFactory
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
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
        val job = SupervisorJob()
        val scope = CoroutineScope(job + Dispatchers.IO)
        try {
            val file = settingsFiles.newFile("usage_limits_settings.preferences_pb")
            // Bytes that are no preferences file: a varint that never ends.
            val corrupt = byteArrayOf(-1, -1, -1, -1, -1)
            file.writeBytes(corrupt)
            val dataStore = PreferenceDataStoreFactory.create(
                scope = scope,
                corruptionHandler = settingsCorruptionHandler,
            ) {
                file
            }
            val store = SettingsStore(dataStore)

            assertEquals(AppSettings(), store.settings.first())
            assertFalse("the first read replaces the corrupt file", file.readBytes().contentEquals(corrupt))

            store.setSyncInterval(15)
            assertEquals(15, store.settings.first().syncIntervalMinutes)
        } finally {
            job.cancelAndJoin()
        }
    }
}
