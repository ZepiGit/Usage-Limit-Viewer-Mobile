package com.usagelimits.core.backup

import android.app.Application
import androidx.datastore.preferences.core.PreferenceDataStoreFactory
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.usagelimits.core.cliproxy.CliProxyRows
import com.usagelimits.core.credits.MemoryCredentialStore
import com.usagelimits.core.database.CreditRepository
import com.usagelimits.core.database.RoomTransactionRunner
import com.usagelimits.core.database.UsageLimitsDatabase
import com.usagelimits.core.database.UsageRepository
import com.usagelimits.core.database.WidgetConfigEntity
import com.usagelimits.core.model.CreditAccount
import com.usagelimits.core.model.CreditProviderId
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.ProviderRegion
import com.usagelimits.core.model.WidgetScope
import com.usagelimits.core.model.creditPinId
import com.usagelimits.core.settings.AppSettings
import com.usagelimits.core.settings.SettingsStore
import com.usagelimits.core.sync.Publication
import com.usagelimits.widget.WidgetMetrics
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class, sdk = [36])
@GraphicsMode(GraphicsMode.Mode.LEGACY)
class BackupRestoreTest {
    @get:Rule val folder = TemporaryFolder()

    private val publication = object : Publication {
        override suspend fun cacheMoved(): Unit = error("Restore must not request fresh data or evaluate alerts")
        override suspend fun presentationChanged(): Unit = error("Only the public restore flow publishes")
        override suspend fun notificationsAllowedAgain(): Unit = error("Restore cannot grant permissions")
    }

    @Test fun `restore preserves credentials and remaps legacy scopes widgets and pins atomically`() = runBlocking {
        val context = ApplicationProvider.getApplicationContext<Application>()
        val db = Room.inMemoryDatabaseBuilder(context, UsageLimitsDatabase::class.java).build()
        val job = SupervisorJob()
        try {
            val store = SettingsStore(PreferenceDataStoreFactory.create(scope = CoroutineScope(job + Dispatchers.IO)) {
                File(folder.root, "restore.preferences_pb")
            })
            val runner = RoomTransactionRunner(db)
            val usage = UsageRepository(db.accountDao(), db.usageSnapshotDao(), transactions = runner)
            val credits = CreditRepository(db.creditDao(), transactions = runner)
            val service = AndroidBackup(context, db, store, publication, usage, credits,
                CliProxyRows(usage, MemoryCredentialStore()))
            val connected = usage.upsertFromLogin(ProviderId.CODEX, "existing", "work@example.org", "Work", "pro",
                mapOf("local" to "keep"))
            val second = usage.upsertFromLogin(ProviderId.CODEX, "second", null, "Second", null, emptyMap())
            usage.reorderAccounts(listOf(second.localId, connected.localId))
            store.setAccountsManuallyOrdered(true)
            val old = CreditAccount("credit-moonshot-9854d87e646df67a", CreditProviderId.MOONSHOT, "Old", "keep-reference",
                mapOf("region" to "cn", "local" to "keep"), createdAt = 42)
            credits.upsert(old)
            store.recordNotificationPermissionHandled()
            store.setShowCreditPinsOnLockScreen(true)
            val widget = WidgetConfigEntity(91, WidgetScope.CUSTOM.name, null, null, 0,
                customAccountIdsJson = "[\"second\",\"first\"]", layoutMetricsJson = WidgetMetrics().toJson(), backgroundOpacity = 40)
            val layouts = BackupWidget.capture(listOf(widget), mapOf("MiniRingsWidget" to listOf(91)),
                mapOf("first" to usageRef(0), "second" to usageRef(1)))
            val settings = BackupSettingsData.capture(AppSettings(showSubscriptionTier = false), emptyMap())
                .copy(pins = listOf(usageRef(1), creditRef(0), creditRef(1)))
            val backup = BackupDocument(1, listOf(
                BackupUsage(ProviderId.CODEX.id, "existing", "Different", null),
                BackupUsage(ProviderId.CLAUDE.id, "new", "Home", null),
            ), listOf(
                BackupCredit(old).copy(label = "China", threshold = "12.50"),
                BackupCredit(old).copy(region = ProviderRegion.INTL.id, label = "International"),
            ), settings, layouts)
            val placements = mapOf("MiniRingsWidget" to listOf(17))
            assertEquals(RestoreResult(2, 0), service.applyDocument(BackupDocument.decode(backup.encode()), placements))
            assertEquals(connected, usage.account(connected.localId))
            val added = usage.accounts().single { it.provider == ProviderId.CLAUDE }
            assertEquals("old accounts keep their order and the restored one goes last",
                listOf(second, connected, added), usage.accounts())
            assertTrue("restoring V1 keeps this device's manual mode", store.settings.first().accountsManuallyOrdered)
            assertNotEquals(usageRef(1), added.localId)
            assertNull(usage.snapshot(added.localId))
            val china = checkNotNull(credits.account(old.id))
            assertEquals(old.credentialReference, china.credentialReference)
            assertEquals("keep", china.attributes["local"])
            assertEquals("China", china.label)
            assertEquals("12.50", china.customThreshold?.toPlainString())
            val intl = checkNotNull(credits.account(CreditAccount.unscopedIdFor(old.id)))
            assertNotEquals(old.credentialReference, intl.credentialReference)
            assertNull(credits.snapshot(intl.id))
            val restored = store.settings.first()
            assertEquals(listOf(added.localId, creditPinId(china.id), creditPinId(intl.id)), restored.pinnedAccountIds)
            assertTrue(restored.notificationPermissionHandled)
            assertFalse(restored.showCreditPinsOnLockScreen)
            assertFalse(restored.showSubscriptionTier)
            val placed = checkNotNull(db.widgetConfigDao().get(17))
            assertEquals(40, placed.backgroundOpacity)
            assertEquals("[\"${added.localId}\",\"${connected.localId}\"]", placed.customAccountIdsJson)
            assertNull(db.widgetConfigDao().get(91))
            assertEquals(RestoreResult(0, 1), service.applyDocument(backup, emptyMap()))
            assertEquals(added, usage.upsertFromLogin(ProviderId.CLAUDE, "new", null, "Home", null, emptyMap()))
            assertEquals(intl, credits.account(intl.id))

            // Force a conflict after inserting a new account. No row or preference may survive it.
            usage.upsertFromLogin(ProviderId.KIMI, "regional", null, null, null, mapOf("region" to "intl"))
            val before = usage.accounts()
            val conflict = backup.copy(usage = listOf(BackupUsage(ProviderId.CODEX.id, "unexpected", null, null),
                BackupUsage(ProviderId.KIMI.id, "regional", null, ProviderRegion.CN.id)))
            try {
                service.applyDocument(conflict, placements)
                throw AssertionError("Accepted inconsistent region")
            } catch (_: IllegalArgumentException) {
                assertEquals(before, usage.accounts())
                assertEquals(restored, store.settings.first())
                assertEquals(placed, db.widgetConfigDao().get(17))
            }
        } finally {
            job.cancelAndJoin()
            db.close()
        }
    }
}
