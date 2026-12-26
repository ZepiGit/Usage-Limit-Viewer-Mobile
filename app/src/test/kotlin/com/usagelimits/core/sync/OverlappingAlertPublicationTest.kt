package com.usagelimits.core.sync

import android.Manifest
import android.app.Application
import android.app.Notification
import android.app.NotificationManager
import android.content.Context
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.emptyPreferences
import androidx.test.core.app.ApplicationProvider
import com.usagelimits.core.database.AccountUsage
import com.usagelimits.core.database.NotificationDao
import com.usagelimits.core.database.NotificationEventEntity
import com.usagelimits.core.database.NotificationStateEntity
import com.usagelimits.core.database.TransactionRunner
import com.usagelimits.core.model.ConnectionStatus
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.model.UsageSnapshot
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WindowCategory
import com.usagelimits.core.settings.SettingsStore
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import kotlin.time.Duration.Companion.seconds

/**
 * Two publications of usage alerts that overlap: the periodic worker and a pull-to-refresh.
 *
 * The older one read a failed refresh asking for the account to be reconnected. The newer one
 * read the refresh after reconnecting, where the 5h limit is exhausted, and claims that alert.
 * The older one is held either inside its cache read or after its claim, as a publisher resuming
 * late from either is, and lets go only once the newer one has gone as far as the publisher
 * allows. Every alert shares one notification id, so whichever posts last is what the shade
 * holds.
 */
@RunWith(RobolectricTestRunner::class)
class OverlappingAlertPublicationTest {

    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val now = 1_757_000_000_000L

    @Before
    fun allowNotifications() {
        shadowOf(context as Application).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
    }

    /** The ledger and the state table in memory; the one account always exists. */
    private class InMemoryNotificationDao : NotificationDao {
        private val events = mutableMapOf<String, NotificationEventEntity>()
        private val states = mutableMapOf<String, NotificationStateEntity>()

        override suspend fun claim(event: NotificationEventEntity): Long =
            if (events.putIfAbsent(event.eventKey, event) == null) 1L else -1L

        override suspend fun allStates(): List<NotificationStateEntity> = states.values.toList()
        override suspend fun existingAccountIds(): List<String> = listOf(ACCOUNT)
        override suspend fun upsertStates(states: List<NotificationStateEntity>) {
            states.forEach { this.states[it.accountId] = it }
        }

        override suspend fun pruneEventsBefore(cutoff: Long) = Unit
    }

    /** Where the older publication is held. */
    private enum class Hold { IN_CACHE_READ, AFTER_CLAIM }

    /** Holds the first publication that reaches it until [release] opens; later ones pass. */
    private class Gate {
        val reached = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()

        suspend fun holdFirst() {
            if (!reached.isCompleted) {
                reached.complete(Unit)
                release.await()
            }
        }
    }

    /** Commits the claims, then passes [gate] when there is one. */
    private class GatedRunner(private val gate: Gate?) : TransactionRunner {
        override suspend fun <T> inTransaction(block: suspend () -> T): T {
            val result = block()
            gate?.holdFirst()
            return result
        }
    }

    /** Default settings, read without leaving the test scheduler. */
    private object DefaultSettings : DataStore<Preferences> {
        override val data: Flow<Preferences> = flowOf(emptyPreferences())
        override suspend fun updateData(transform: suspend (t: Preferences) -> Preferences): Preferences =
            transform(emptyPreferences())
    }

    private val account = ProviderAccount(
        localId = ACCOUNT, provider = ProviderId.CODEX, externalAccountId = "ext-$ACCOUNT",
        email = null, displayName = "Codex", plan = null, credentialReference = "ref-$ACCOUNT",
        createdAt = 0, lastSuccessfulSync = null, attributes = emptyMap(),
    )

    private val needsReconnect = AccountUsage(
        account,
        UsageSnapshot(
            accountId = ACCOUNT, fetchedAt = now - 60_000, status = SnapshotStatus.FAILED,
            windows = emptyList(), connectionStatus = ConnectionStatus.RECONNECT_REQUIRED,
        ),
    )

    private val exhausted = AccountUsage(
        account,
        UsageSnapshot(
            accountId = ACCOUNT, fetchedAt = now, status = SnapshotStatus.OK,
            windows = listOf(
                UsageWindow(
                    id = "w", label = "5h limit", category = WindowCategory.FIVE_HOUR,
                    usedPercent = 100.0, periodSeconds = 18_000, resetAt = null, exhausted = true,
                ),
            ),
        ),
    )

    /**
     * Runs both publications on one test scheduler, advanced until nothing more can run: the
     * older one up to its gate at [hold], then the newer one as far as the publisher lets it,
     * then the older one to its end. No sleep decides the order, and both jobs end inside the
     * test.
     */
    private fun overlappingPublications(hold: Hold) = runTest(timeout = 30.seconds) {
        val gate = Gate()
        val readGate = gate.takeIf { hold == Hold.IN_CACHE_READ }
        val publisher = NotificationPublisher(
            context, SettingsStore(DefaultSettings, kotlinx.coroutines.test.StandardTestDispatcher(testScheduler)),
            InMemoryNotificationDao(), now = { now },
            transactions = GatedRunner(gate.takeIf { hold == Hold.AFTER_CLAIM }),
        )

        val older = launch {
            publisher.publishFor {
                readGate?.holdFirst()
                listOf(needsReconnect)
            }
        }
        advanceUntilIdle()
        assertTrue("the older publication is held at its gate", gate.reached.isCompleted && !older.isCompleted)

        val newer = launch { publisher.publishFor { listOf(exhausted) } }
        advanceUntilIdle()
        gate.release.complete(Unit)
        advanceUntilIdle()

        assertTrue("both publications ran to their end", older.isCompleted && newer.isCompleted)
    }

    private fun assertShadeHoldsNewestAlert() {
        val manager = context.getSystemService(NotificationManager::class.java)
        val shown = manager.activeNotifications.filter { it.notification.channelId == NotificationPublisher.CHANNEL_ID }
        assertEquals(1, shown.size)
        val lines = shown.single().notification.extras
            .getCharSequenceArray(Notification.EXTRA_TEXT_LINES)?.map { it.toString() }
        assertEquals("the newest claimed alert is what the shade holds", listOf("Codex · 5h limit exhausted"), lines)
    }

    private fun assertNewestFingerprintStored() {
        val stored = context.getSharedPreferences(NotificationPublisher.STANDING_PREFS, Context.MODE_PRIVATE)
            .getString(NotificationPublisher.STANDING_FINGERPRINT, null)
        // The newer reading has no standing finding; the older one's was the reconnect line.
        assertEquals("the newer publication's standing set, which is empty", "", stored)
    }

    @Test
    fun `an older publication resuming late does not replace the newer alert in the shade`() {
        overlappingPublications(Hold.AFTER_CLAIM)
        assertShadeHoldsNewestAlert()
    }

    @Test
    fun `an older publication resuming late does not store its older standing fingerprint`() {
        overlappingPublications(Hold.AFTER_CLAIM)
        assertNewestFingerprintStored()
    }

    @Test
    fun `an older cache read resuming late does not replace the newer alert in the shade`() {
        overlappingPublications(Hold.IN_CACHE_READ)
        assertShadeHoldsNewestAlert()
    }

    @Test
    fun `an older cache read resuming late does not store its older standing fingerprint`() {
        overlappingPublications(Hold.IN_CACHE_READ)
        assertNewestFingerprintStored()
    }

    private companion object {
        const val ACCOUNT = "codex"
    }
}
