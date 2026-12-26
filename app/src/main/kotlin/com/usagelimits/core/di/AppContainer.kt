package com.usagelimits.core.di

import android.content.Context
import com.usagelimits.core.auth.CredentialStore
import com.usagelimits.core.auth.KeystoreCredentialStore
import com.usagelimits.core.backup.AndroidBackup
import com.usagelimits.core.cliproxy.CliProxyClient
import com.usagelimits.core.cliproxy.CliProxyClientFactory
import com.usagelimits.core.cliproxy.CliProxyRows
import com.usagelimits.core.cliproxy.CliProxyService
import com.usagelimits.core.cliproxy.CliProxyStore
import com.usagelimits.core.cliproxy.CliProxySync
import com.usagelimits.core.cliproxy.DirectSignIn
import com.usagelimits.core.cliproxy.isCliProxyHidden
import com.usagelimits.core.model.creditPinId
import com.usagelimits.core.database.UsageLimitsDatabase
import com.usagelimits.core.database.RoomTransactionRunner
import com.usagelimits.core.database.TransactionRunner
import com.usagelimits.core.database.UsageRepository
import com.usagelimits.core.network.HttpClient
import com.usagelimits.core.settings.SettingsStore
import com.usagelimits.core.credits.CreditAccountService
import com.usagelimits.core.database.CreditRepository
import com.usagelimits.core.sync.CreditSyncEngine
import com.usagelimits.core.sync.FullSync
import com.usagelimits.core.sync.SyncEngine
import com.usagelimits.core.sync.NotificationPublisher
import com.usagelimits.core.sync.OutOfAppPublication
import com.usagelimits.core.sync.Publication
import com.usagelimits.providers.credits.CreditRegistry
import com.usagelimits.providers.ProviderRegistry
import com.usagelimits.statusicon.PinIds
import com.usagelimits.statusicon.StatusIconChanges
import com.usagelimits.statusicon.StatusIconPublisher
import kotlinx.coroutines.flow.first
import com.usagelimits.ui.text.ResourceLoopbackPageTexts

/**
 * Manual dependency graph.
 *
 * A DI framework (Hilt) would be the conventional choice, but this graph is small, entirely
 * singleton-scoped, and has no build-variant branching — so annotation processing would add
 * build time and a failure mode without buying anything. Everything is constructed lazily and
 * wired explicitly, which also makes the dependencies obvious in one screenful and keeps tests
 * free to build their own graph.
 *
 * Revisit this if the graph grows scoped or variant-specific bindings.
 */
open class AppContainer(context: Context) {

    private val appContext = context.applicationContext

    val httpClient: HttpClient by lazy { HttpClient() }

    open val credentialStore: CredentialStore by lazy { KeystoreCredentialStore(appContext) }

    protected val database: UsageLimitsDatabase by lazy { UsageLimitsDatabase.build(appContext) }

    /** One runner for everything that must serialise against the database's other writers. */
    open val transactions: TransactionRunner by lazy { RoomTransactionRunner(database) }

    open val repository: UsageRepository by lazy {
        UsageRepository(
            database.accountDao(),
            database.usageSnapshotDao(),
            transactions = transactions,
        )
    }

    val widgetConfigDao by lazy { database.widgetConfigDao() }

    val notificationDao by lazy { database.notificationDao() }

    // The browser page after a redirect sign-in is built far from any Context, so its words are
    // resolved here, from the application's resources, and handed down.
    open val providerRegistry: ProviderRegistry by lazy {
        ProviderRegistry(httpClient, ResourceLoopbackPageTexts(appContext.resources))
    }

    open val settingsStore: SettingsStore by lazy { SettingsStore(appContext) }

    val syncEngine: SyncEngine by lazy {
        SyncEngine(repository, credentialStore, providerRegistry)
    }

    open val creditRepository: CreditRepository by lazy {
        CreditRepository(database.creditDao(), transactions = transactions)
    }

    open val creditRegistry: CreditRegistry by lazy { CreditRegistry(httpClient) }

    val creditSyncEngine: CreditSyncEngine by lazy {
        CreditSyncEngine(creditRepository, credentialStore, creditRegistry)
    }

    val creditAccounts: CreditAccountService by lazy {
        CreditAccountService(creditRepository, credentialStore, creditRegistry)
    }

    internal open val cliProxyStore: CliProxyStore by lazy { CliProxyStore(appContext) }

    internal val cliProxyRows by lazy { CliProxyRows(repository, credentialStore) }

    internal open val cliProxySync: CliProxySync by lazy { newCliProxySync() }

    /** [newClient] is replaced by tests only. */
    internal fun newCliProxySync(
        nowMs: () -> Long = System::currentTimeMillis,
        newClient: CliProxyClientFactory = { address, key, maySend, report ->
            CliProxyClient(address, key, maySend, report)
        },
    ) = CliProxySync(
        cliProxyStore, credentialStore, repository, cliProxyRows, transactions, syncEngine,
        forgetAccounts = settingsStore::forgetAccounts,
        removeWithNotifications = { ids, delete -> notificationPublisher.removeAccounts(ids, delete) },
        publish = { publication.cacheMoved() },
        nowMs = nowMs,
        newClient = newClient,
    )

    internal open val cliProxy: CliProxyService by lazy { cliProxySync }

    internal val fullSync by lazy { FullSync(repository, syncEngine, creditSyncEngine, cliProxySync) }

    internal val directSignIn by lazy {
        DirectSignIn(
            repository, credentialStore, cliProxyRows, transactions, widgetConfigDao,
            replaceAccounts = settingsStore::replaceAccounts,
        )
    }

    val notificationPublisher by lazy {
        NotificationPublisher(appContext, settingsStore, notificationDao, transactions = transactions)
    }

    open val statusIconPublisher: StatusIconPublisher by lazy {
        StatusIconPublisher(appContext, settingsStore, repository::accountUsageOnce, readCredits = creditRepository::entriesOnce)
    }

    /** Every switch and pin change of the status icons goes through here, in turn. */
    val statusIconChanges by lazy {
        StatusIconChanges(
            readPinned = { settingsStore.settings.first().pinnedAccountIds },
            writePinned = settingsStore::setPinnedAccounts,
            writeEnabled = settingsStore::setStatusIconsEnabled,
            readPinIds = {
                val (hidden, visible) = repository.allAccounts().partition { it.isCliProxyHidden }
                PinIds(
                    visible = buildSet {
                        visible.mapTo(this) { it.localId }
                        creditRepository.accounts().mapTo(this) { creditPinId(it.id) }
                    },
                    hidden = hidden.mapTo(mutableSetOf()) { it.localId },
                )
            },
            writeLockScreenVisibility = settingsStore::setShowCreditPinsOnLockScreen,
            forgetAccount = settingsStore::forgetAccount,
            // The property, not a captured value, so a container that replaces it is used.
            publish = { publication.presentationChanged() },
        )
    }

    internal val backup by lazy {
        AndroidBackup(appContext, database, settingsStore, publication, repository, creditRepository, cliProxyRows)
    }

    open val publication: Publication by lazy {
        OutOfAppPublication(appContext, repository, creditRepository, settingsStore, notificationPublisher, statusIconPublisher)
    }
}
