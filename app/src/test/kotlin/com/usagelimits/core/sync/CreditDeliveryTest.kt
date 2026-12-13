package com.usagelimits.core.sync

import android.Manifest
import android.app.Application
import android.app.Notification
import android.app.NotificationManager
import android.content.Context
import androidx.datastore.preferences.core.PreferenceDataStoreFactory
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.usagelimits.core.database.RoomTransactionRunner
import com.usagelimits.core.database.UsageLimitsDatabase
import com.usagelimits.core.database.UsageRepository
import com.usagelimits.core.model.CreditAccount
import com.usagelimits.core.model.CreditBalance
import com.usagelimits.core.model.CreditEntry
import com.usagelimits.core.model.CreditProviderId
import com.usagelimits.core.model.CreditSnapshot
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.settings.SettingsStore
import com.usagelimits.navigation.ExternalRequest
import java.io.File
import java.io.IOException
import java.time.Instant
import java.time.ZoneId
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "en")
class CreditDeliveryTest {
    @get:Rule val files = TemporaryFolder()
    private val app = ApplicationProvider.getApplicationContext<Application>()
    private val manager = app.getSystemService(NotificationManager::class.java)
    private val database = Room.inMemoryDatabaseBuilder(app, UsageLimitsDatabase::class.java).build()
    private val usage = UsageRepository(database.accountDao(), database.usageSnapshotDao())
    private val now = 1_757_000_000_000L
    private val account = CreditAccount("a", CreditProviderId.FAL, "Studio", "credit:a")

    @Before fun setUp() {
        shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        app.getSharedPreferences(NotificationPublisher.STANDING_PREFS, Context.MODE_PRIVATE).edit().clear().apply()
        dismiss()
    }

    @After fun tearDown() {
        database.close()
        dismiss()
    }

    private fun dismiss() = manager.cancel(NotificationPublisher.NOTIFICATION_ID)

    private fun shown() = manager.activeNotifications.singleOrNull { it.id == NotificationPublisher.NOTIFICATION_ID }
        ?.notification

    private fun reading(amount: Int, age: Long = 0) = CreditEntry(
        account, CreditSnapshot(account.id, listOf(CreditBalance("USD", amount.toBigDecimal())), now - age),
    )

    /** Close both files between launches, rather than sharing a DataStore's in-memory cache. */
    private suspend fun launchApp(
        legacyEpisodeAt: Long? = null,
        block: suspend (SettingsStore, NotificationPublisher) -> Unit,
    ) {
        val job = SupervisorJob()
        val scope = CoroutineScope(Dispatchers.IO + job)
        fun store(name: String) = PreferenceDataStoreFactory.create(scope = scope) {
            File(files.root, "$name.preferences_pb")
        }
        try {
            val settings = SettingsStore(store("settings"))
            val episodes = store("episodes")
            if (legacyEpisodeAt != null) episodes.edit {
                it[stringPreferencesKey("episodes")] = """{"a":{"active":true,"fetchedAt":$legacyEpisodeAt}}"""
            }
            val publisher = NotificationPublisher(
                app, settings, database.notificationDao(), now = { now },
                transactions = RoomTransactionRunner(database), creditStore = episodes,
            )
            block(settings, publisher)
        } finally {
            job.cancelAndJoin()
        }
    }

    private suspend fun NotificationPublisher.publish(entry: CreditEntry) =
        publishFor(readCredits = { listOf(entry) }, readAccounts = usage::accountUsageOnce)

    @Test fun `a dismissed low balance stays quiet across restart and read failure until recovery`() = runBlocking {
        launchApp { settings, publisher ->
            settings.updateAlertPolicy { it.copy(notifyOnLowCredit = true) }
            publisher.publish(reading(3, age = 4))
            val alert = checkNotNull(shown())
            assertEquals("Studio · prepaid balance is low", alert.extras.getCharSequence(Notification.EXTRA_TITLE))
            val target = shadowOf(alert.contentIntent).savedIntent
            assertEquals("credit:a", target.getStringExtra(ExternalRequest.EXTRA_ACCOUNT_ID))
            dismiss()
        }
        launchApp { _, publisher ->
            publisher.publishFor(readCredits = { throw IOException("register unavailable") }, readAccounts = usage::accountUsageOnce)
            publisher.publish(reading(2, age = 3))
            assertNull("a failed read must not re-arm the episode", shown())
            publisher.publish(reading(12, age = 2))
            publisher.publish(reading(1, age = 1))
            assertEquals("Studio · prepaid balance is low", shown()?.extras?.getCharSequence(Notification.EXTRA_TITLE))
        }
    }

    @Test fun `a removal waits for the captured balance to post and releases its episode`() = runBlocking {
        launchApp { settings, publisher ->
            settings.updateAlertPolicy { it.copy(notifyOnLowCredit = true) }
            var register = listOf(reading(1))
            withTimeout(10_000) {
                val resume = CompletableDeferred<Unit>()
                val posting = launch(start = CoroutineStart.UNDISPATCHED) {
                    publisher.publishFor(readCredits = {
                        val snapshot = register
                        resume.await()
                        snapshot
                    }, readAccounts = { emptyList() })
                }
                val removing = launch(start = CoroutineStart.UNDISPATCHED) {
                    publisher.removeCredit(account.id) { id ->
                        register = register.filterNot { it.id == id }
                        assertEquals("the claim and post precede deletion", "Studio · prepaid balance is low",
                            shown()?.extras?.getCharSequence(Notification.EXTRA_TITLE))
                        dismiss()
                    }
                }
                resume.complete(Unit)
                joinAll(posting, removing)
            }
            assertNull("nothing posts after removal", shown())
            // Even an identical timestamp must not suppress a re-add when cleanup succeeded.
            publisher.publish(reading(1))
            assertEquals("a re-added account starts afresh", "Studio · prepaid balance is low",
                shown()?.extras?.getCharSequence(Notification.EXTRA_TITLE))
        }
    }

    @Test fun `a publication queued during removal reads the remaining register`() = runBlocking {
        launchApp { settings, publisher ->
            settings.updateAlertPolicy { it.copy(notifyOnLowCredit = true) }
            var register = listOf(reading(1))
            withTimeout(10_000) {
                val resume = CompletableDeferred<Unit>()
                val removing = launch(start = CoroutineStart.UNDISPATCHED) {
                    publisher.removeCredit(account.id) { id ->
                        resume.await()
                        register = register.filterNot { it.id == id }
                    }
                }
                val posting = launch(start = CoroutineStart.UNDISPATCHED) {
                    publisher.publishFor(readCredits = { register }, readAccounts = { emptyList() })
                }
                resume.complete(Unit)
                joinAll(removing, posting)
            }
            assertNull("a removed account cannot alert", shown())
        }
    }

    @Test fun `failed removal propagates and leaves a dismissed episode consumed`() = runBlocking {
        launchApp { settings, publisher ->
            settings.updateAlertPolicy { it.copy(notifyOnLowCredit = true) }
            publisher.publish(reading(1, age = 1))
            checkNotNull(shown())
            dismiss()
            val failure = IOException("credential deletion failed")
            val result = runCatching { publisher.removeCredit(account.id) { throw failure } }
            assertSame(failure, result.exceptionOrNull())
            publisher.publish(reading(1))
            assertNull("the original account is still low", shown())
        }
    }

    @Test fun `a re-add after interrupted cleanup ignores the old instance even after a clock rollback`() = runBlocking {
        launchApp { settings, publisher ->
            settings.updateAlertPolicy { it.copy(notifyOnLowCredit = true) }
            publisher.publish(reading(1).copy(account = account.copy(createdAt = now - 10)))
            checkNotNull(shown())
            dismiss()
        }
        // Room committed the removal, but the process died before the ledger edit.
        launchApp { _, publisher ->
            publisher.publish(reading(1, age = 1).copy(account = account.copy(createdAt = now - 2)))
            assertEquals("Studio · prepaid balance is low", shown()?.extras?.getCharSequence(Notification.EXTRA_TITLE))
        }
    }

    @Test fun `legacy episodes apply only to accounts already present at the measurement`() = runBlocking {
        launchApp(legacyEpisodeAt = now - 2) { settings, publisher ->
            settings.updateAlertPolicy { it.copy(notifyOnLowCredit = true) }
            publisher.publish(reading(1).copy(account = account.copy(createdAt = now - 3)))
            assertNull("upgrading must not replay a dismissed alert", shown())
        }
        launchApp(legacyEpisodeAt = now - 2) { _, publisher ->
            publisher.publish(reading(1).copy(account = account.copy(createdAt = now - 1)))
            assertEquals("Studio · prepaid balance is low", shown()?.extras?.getCharSequence(Notification.EXTRA_TITLE))
        }
    }

    @Test fun `permission and quiet hours consume dips without replaying them later`() = runBlocking {
        launchApp { settings, publisher ->
            settings.updateAlertPolicy { it.copy(notifyOnLowCredit = true) }
            shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
            publisher.publish(reading(1, age = 5))
            assertNull(shown())
            shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
            publisher.publish(reading(1, age = 4))
            assertNull("granting permission must not replay a low balance", shown())
            publisher.publish(reading(9, age = 3))

            val local = Instant.ofEpochMilli(now).atZone(ZoneId.systemDefault())
            val minute = local.hour * 60 + local.minute
            settings.updateAlertPolicy {
                it.copy(quietHoursEnabled = true, quietStartMinute = minute, quietEndMinute = (minute + 1) % 1440)
            }
            publisher.publish(reading(1, age = 2))
            assertNull(shown())
            settings.updateAlertPolicy { it.copy(quietHoursEnabled = false) }
            publisher.publish(reading(1, age = 1))
            assertNull("ending quiet hours must not replay a low balance", shown())
        }
    }

    @Test @Config(qualifiers = "de")
    fun `a German balance alert shares one notification with a standing usage finding`() = runBlocking {
        val user = usage.upsertFromLogin(ProviderId.CODEX, "user", null, "Codex", null, emptyMap())
        usage.saveFailure(user.localId, "expired", now, requiresReauthentication = true)
        launchApp { settings, publisher ->
            settings.updateAlertPolicy { it.copy(notifyOnLowCredit = true) }
            publisher.publish(reading(2))
            val alert = checkNotNull(shown())
            assertEquals("2 Warnungen", alert.extras.getCharSequence(Notification.EXTRA_TITLE))
            val lines = checkNotNull(alert.extras.getCharSequenceArray(Notification.EXTRA_TEXT_LINES))
            assertEquals("Studio · Prepaid-Guthaben ist niedrig", lines.first().toString())
            assertEquals(app.getString(com.usagelimits.R.string.notification_needs_reconnect, user.label), lines.last().toString())
            assertNull(shadowOf(alert.contentIntent).savedIntent.getStringExtra(ExternalRequest.EXTRA_ACCOUNT_ID))
            dismiss()
            publisher.publish(reading(2))
            assertNull("an unchanged standing finding must not bring the dismissed alert back", shown())
        }
    }
}
