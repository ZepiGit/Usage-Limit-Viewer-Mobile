package com.usagelimits.core.sync

import android.Manifest
import android.app.Application
import android.app.Notification
import android.app.NotificationManager
import android.content.Context
import com.usagelimits.R
import com.usagelimits.core.cliproxy.CliProxyTestApp
import com.usagelimits.core.database.TransactionRunner
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.model.UsageSnapshot
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WindowCategory
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.io.IOException
import java.time.Instant
import java.time.ZoneId

/**
 * What happens to the notification that is already shown when another finding joins it, or when a
 * synced account is hidden or removed.
 */
@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class, sdk = [36], qualifiers = "en")
class HiddenAccountNotificationTest {
    @get:Rule val folder = TemporaryFolder()

    private class Shade(val app: CliProxyTestApp) {
        val manager: NotificationManager = app.context.getSystemService(NotificationManager::class.java)
        /** Runs once, after the claims of a delivery and before its post. */
        var afterClaims: (suspend () -> Unit)? = null
        private val publisher = NotificationPublisher(
            app.context, app.settings, app.db.notificationDao(), now = { app.now },
            transactions = object : TransactionRunner {
                override suspend fun <T> inTransaction(block: suspend () -> T): T {
                    val result = app.transactions.inTransaction(block)
                    afterClaims?.let {
                        afterClaims = null
                        it()
                    }
                    return result
                }
            },
        )

        init {
            app.removing = publisher::removeAccounts
        }

        /** [afterRead] runs before the settings are read. */
        suspend fun publish(afterRead: suspend () -> Unit = {}, beforeRead: () -> Unit = {}) = publisher.publishFor {
            beforeRead()
            app.repository.accountUsageOnce().also { afterRead() }
        }

        fun shown(): Notification? =
            manager.activeNotifications.singleOrNull { it.id == NotificationPublisher.NOTIFICATION_ID }?.notification

        fun lines(): List<String>? =
            shown()?.extras?.getCharSequenceArray(Notification.EXTRA_TEXT_LINES)?.map { it.toString() }

        /** A synced account that needs a new sign-in, which is a standing finding. */
        suspend fun synced(): ProviderAccount {
            val account = app.repository.upsertFromLogin(ProviderId.CODEX, "cliproxy:one", null, "Ada", null, emptyMap())
                .copy(credentialReference = "cliproxy:none", attributes = mapOf("source" to "cliproxy"))
            app.repository.saveAccount(account)
            app.repository.saveFailure(account.localId, "sign in", app.now, requiresReauthentication = true)
            return account
        }

        /** A direct account that has run out, which is an alert and said only once. */
        suspend fun direct() {
            val account = app.repository.upsertFromLogin(ProviderId.CODEX, "two", null, "Bob", null, emptyMap())
            val window = UsageWindow("w", "5h limit", WindowCategory.FIVE_HOUR, 100.0, 18_000, null, exhausted = true)
            app.repository.saveSnapshot(UsageSnapshot(account.localId, app.now, SnapshotStatus.OK, listOf(window)))
        }

        /** A direct account that needs a new sign-in, which is a standing finding too. */
        suspend fun expired() {
            val account = app.repository.upsertFromLogin(ProviderId.CODEX, "three", null, "Cleo", null, emptyMap())
            app.repository.saveFailure(account.localId, "sign in", app.now, requiresReauthentication = true)
        }

        /** Removes [account] while another delivery asks for its turn right after the rows are gone. */
        suspend fun removeBesideDelivery(account: ProviderAccount): List<String>? = coroutineScope {
            var delivery: Deferred<Unit>? = null
            var atRead: List<String>? = null
            val remove = app.removing
            app.removing = { ids, delete ->
                remove(ids) {
                    // Runs at once as far as the publisher lets it, which is up to its read without the lock.
                    delete().also { delivery = async(start = CoroutineStart.UNDISPATCHED) { publish { atRead = lines() } } }
                }
            }
            app.sync.removeAccount(account.localId)
            delivery!!.await()
            atRead
        }

        suspend fun beginQuietHours() {
            val local = Instant.ofEpochMilli(app.now).atZone(ZoneId.systemDefault())
            val minute = local.hour * 60 + local.minute
            app.settings.updateAlertPolicy {
                it.copy(quietHoursEnabled = true, quietStartMinute = minute, quietEndMinute = (minute + 1) % 1440)
            }
        }

        suspend fun hide(account: ProviderAccount) =
            app.repository.saveAccount(account.copy(attributes = account.attributes + ("cliproxyHidden" to "true")))
    }

    private fun run(test: suspend Shade.() -> Unit) = runBlocking {
        CliProxyTestApp(folder.root).use { app ->
            shadowOf(app.context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
            app.context.getSharedPreferences(NotificationPublisher.STANDING_PREFS, Context.MODE_PRIVATE).edit().clear().apply()
            val shade = Shade(app)
            shade.manager.cancelAll()
            withTimeout(60_000) { shade.test() }
        }
    }

    @Test fun `an unread alert stays when only a standing finding is new`() = run {
        direct()
        publish()
        assertEquals(listOf(BOB), lines())
        expired()
        publish()
        assertEquals(listOf(BOB, CLEO), lines())
        assertEquals("silent", Notification.GROUP_ALERT_SUMMARY, shown()!!.groupAlertBehavior)
        synced()
        publish()
        assertEquals("a finding is not repeated as an alert", listOf(BOB, CLEO, ADA), lines())
    }

    @Test fun `a dismissed alert does not come back with a new standing finding`() = run {
        direct()
        publish()
        manager.cancel(NotificationPublisher.NOTIFICATION_ID)
        expired()
        publish()
        assertEquals(listOf(CLEO), lines())
    }

    @Test fun `a notification about hidden accounts only is cancelled, also during quiet hours`() = run {
        val ada = synced()
        publish()
        assertEquals(listOf(ADA), lines())
        beginQuietHours()
        hide(ada)
        publish()
        assertNull(shown())
    }

    @Test fun `the lines of other accounts stay and are not announced again`() = run {
        val ada = synced()
        direct()
        publish()
        assertEquals(listOf(BOB, ADA), lines())
        assertEquals("the alert may sound", Notification.GROUP_ALERT_ALL, shown()!!.groupAlertBehavior)
        hide(ada)
        publish()
        assertEquals(listOf(BOB), lines())
        assertEquals("silent", Notification.GROUP_ALERT_SUMMARY, shown()!!.groupAlertBehavior)

        app.repository.saveAccount(ada)
        publish()
        assertEquals("the same finding is not posted again", listOf(BOB), lines())
    }

    @Test fun `a dismissed notification does not come back without the hidden account`() = run {
        val ada = synced()
        direct()
        publish()
        manager.cancel(NotificationPublisher.NOTIFICATION_ID)
        hide(ada)
        publish()
        assertNull(shown())
    }

    @Test fun `without a hidden account nothing is posted again`() = run {
        direct()
        publish()
        assertEquals(listOf(BOB), lines())
        // Stands in for the notification, so that any new post or cancellation shows.
        manager.notify(
            NotificationPublisher.NOTIFICATION_ID,
            Notification.Builder(app.context, NotificationPublisher.CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_notification).setContentTitle("untouched").build(),
        )
        publish()
        assertEquals("untouched", shown()?.extras?.getCharSequence(Notification.EXTRA_TITLE)?.toString())
    }

    @Test fun `removing one synced account takes only its line away and forgets it`() = run {
        val ada = synced()
        direct()
        publish()
        assertEquals(listOf(BOB, ADA), lines())
        app.sync.removeAccount(ada.localId)
        assertEquals(listOf(BOB), lines())
        assertEquals("silent", Notification.GROUP_ALERT_SUMMARY, shown()!!.groupAlertBehavior)

        // What was said about the removed account must not silence a new one.
        synced()
        publish()
        assertEquals(listOf(BOB, ADA), lines())
    }

    @Test fun `removing the server takes the lines of its accounts away, also during quiet hours`() = run {
        synced()
        direct()
        publish()
        beginQuietHours()
        app.sync.removeServer()
        assertEquals(listOf(BOB), lines())
    }

    @Test fun `a delivery that is under way does not bring a removed account back`() = run {
        val ada = synced()
        direct()
        val claimed = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val removing = CompletableDeferred<Unit>()
        var atDeletion: List<String>? = null
        afterClaims = {
            claimed.complete(Unit)
            release.await()
        }
        val remove = app.removing
        app.removing = { ids, delete ->
            removing.complete(Unit)
            remove(ids) {
                atDeletion = lines()
                delete()
            }
        }
        coroutineScope {
            val delivery = async(start = CoroutineStart.UNDISPATCHED) { publish() }
            claimed.await()
            val removal = async(start = CoroutineStart.UNDISPATCHED) { app.sync.removeAccount(ada.localId) }
            // The removal shares this thread, so it goes on until it waits for the delivery.
            removing.await()
            release.complete(Unit)
            delivery.await()
            removal.await()
        }
        assertEquals("the delivery ends before the account goes", listOf(BOB, ADA), atDeletion)
        assertEquals(listOf(BOB), lines())
    }

    @Test fun `a delivery right after the deletion neither drops nor repeats the other lines`() = run {
        val ada = synced()
        expired()
        direct()
        publish()
        assertEquals(listOf(BOB, ADA, CLEO), lines())
        val atRead = removeBesideDelivery(ada)
        assertEquals("the line is gone before the next delivery reads", listOf(BOB, CLEO), atRead)
        assertEquals("the alert that is said only once stays", listOf(BOB, CLEO), lines())
        assertEquals("silent", Notification.GROUP_ALERT_SUMMARY, shown()!!.groupAlertBehavior)
    }

    @Test fun `a delivery right after the deletion does not bring a dismissed notification back`() = run {
        val ada = synced()
        expired()
        direct()
        publish()
        manager.cancel(NotificationPublisher.NOTIFICATION_ID)
        removeBesideDelivery(ada)
        assertNull(shown())
    }

    @Test fun `removing the server does not let a delivery under way announce a muted account`() = run {
        val ada = synced()
        app.settings.setAccountNotifications(ada.localId, false)
        direct()
        publish()
        assertEquals(listOf(BOB), lines())
        val read = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val removing = CompletableDeferred<Unit>()
        var atDeletion: List<String>? = null
        val remove = app.removing
        app.removing = { ids, delete ->
            removing.complete(Unit)
            remove(ids) {
                atDeletion = lines()
                delete()
            }
        }
        coroutineScope {
            val delivery = async(start = CoroutineStart.UNDISPATCHED) {
                publish(afterRead = {
                    read.complete(Unit)
                    release.await()
                })
            }
            read.await()
            val removal = async(start = CoroutineStart.UNDISPATCHED) { app.sync.removeServer() }
            // The removal shares this thread, so it goes on until it waits for the delivery.
            removing.await()
            release.complete(Unit)
            delivery.await()
            removal.await()
        }
        assertEquals("the delivery says nothing about the muted account", listOf(BOB), atDeletion)
        assertEquals(listOf(BOB), lines())
        assertEquals("the mute goes with the account", emptySet<String>(), app.settings.settings.first().mutedAccountIds)
    }

    @Test fun `a removal that fails withdraws nothing`() = run {
        val ada = synced()
        direct()
        publish()
        app.storage.writeFailure = IOException("no storage")
        assertTrue(runCatching { app.sync.removeAccount(ada.localId) }.isFailure)
        assertEquals(listOf(BOB, ADA), lines())
        assertEquals("the account is still there", 2, app.repository.allAccounts().size)
    }

    private companion object {
        const val CLEO = "Cleo needs to be reconnected"
        const val ADA = "Ada needs a new sign-in in CLIProxyAPI"
        const val BOB = "Bob · 5h limit exhausted"
    }
}
