package com.usagelimits.core.cliproxy

import androidx.lifecycle.ViewModelStore
import androidx.lifecycle.viewModelScope
import androidx.test.core.app.ApplicationProvider
import androidx.work.Configuration
import androidx.work.WorkManager
import androidx.work.testing.SynchronousExecutor
import androidx.work.testing.WorkManagerTestInitHelper
import com.usagelimits.UsageLimitsApp
import com.usagelimits.core.credits.MemoryCredentialStore
import com.usagelimits.core.database.AccountDao
import com.usagelimits.core.database.AccountEntity
import com.usagelimits.core.database.UsageRepository
import com.usagelimits.core.di.AppContainer
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.sync.Publication
import com.usagelimits.core.sync.SyncWorker
import com.usagelimits.core.sync.resetTestWorkManager
import com.usagelimits.feature.UsageViewModel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper
import org.robolectric.util.ReflectionHelpers
import java.io.IOException

/** Every trigger of a refresh reaches the server, also before there is any account. */
@RunWith(RobolectricTestRunner::class)
@Config(application = UsageLimitsApp::class, sdk = [36])
@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
class CliProxyTriggersTest {
    private val app: UsageLimitsApp get() = ApplicationProvider.getApplicationContext()
    private val server = ScriptedServer()
    private val proxy = CliProxyTestServer().also { it.server.dispatcher = server }
    private val viewModels = ViewModelStore()
    private lateinit var original: AppContainer
    private lateinit var container: AppContainer
    private var refreshing: Job? = null
    private var ahead = 0L

    /** Runs once, after the next read of all accounts. */
    private var afterRead: (suspend () -> Unit)? = null

    /** Synced accounts cannot be written. */
    private var failSynced = false

    private inner class Accounts(private val table: AccountDao) : AccountDao by table {
        override suspend fun getAll(): List<AccountEntity> = table.getAll().also {
            val next = afterRead
            afterRead = null
            next?.invoke()
        }

        override suspend fun upsert(account: AccountEntity) {
            if (failSynced && account.externalAccountId.startsWith("cliproxy:")) throw IOException("no storage")
            table.upsert(account)
        }
    }

    @Before fun setUp() = runBlocking {
        app.startupJob?.join()
        WorkManager.getInstance(app).cancelAllWork().result.get()
        resetTestWorkManager()
        WorkManagerTestInitHelper.initializeTestWorkManager(
            app, Configuration.Builder().setExecutor(SynchronousExecutor()).build(),
        )
        Dispatchers.setMain(UnconfinedTestDispatcher())
        original = app.container
        container = object : AppContainer(app) {
            override val credentialStore = MemoryCredentialStore()
            override val repository by lazy {
                UsageRepository(Accounts(database.accountDao()), database.usageSnapshotDao(), transactions = transactions)
            }
            override val cliProxySync by lazy {
                newCliProxySync(nowMs = { System.currentTimeMillis() + ahead }) { address, key, maySend, report ->
                    proxy.client(key, maySend, report, address.base)
                }
            }
            override val publication = object : Publication {
                override suspend fun cacheMoved() = Unit
                override suspend fun presentationChanged() = Unit
                override suspend fun notificationsAllowedAgain() = Unit
            }
        }
        ReflectionHelpers.setField(app, "container", container)
        // Hours ago, so that the next automatic trigger is due.
        ahead = -4 * 3_600_000L
        assertEquals(CliProxyConnectResult.Answered(CliProxyOutcome.COMPLETE),
            container.cliProxy.connect(CliProxyTestApp.ADDRESS, CliProxyTestServer.KEY))
        ahead = 0
        server.add()
    }

    @After fun tearDown() {
        viewModels.clear()
        runBlocking {
            refreshing?.join()
            container.cliProxy.removeServer()
        }
        proxy.close()
        WorkManager.getInstance(app).cancelAllWork().result.get()
        ShadowLooper.idleMainLooper()
        ReflectionHelpers.setField(app, "container", original)
        resetTestWorkManager()
        Dispatchers.resetMain()
    }

    private fun work(enqueue: () -> Unit) = runBlocking {
        enqueue()
        val manager = WorkManager.getInstance(app)
        val request = manager.getWorkInfosForUniqueWork(SyncWorker.ONE_SHOT_WORK_NAME).get().single { !it.state.isFinished }
        WorkManagerTestInitHelper.getTestDriver(app)!!.setAllConstraintsMet(request.id)
        withTimeout(10_000) { manager.getWorkInfoByIdFlow(request.id).first { it?.state?.isFinished == true } }
        assertEquals(1, container.repository.accounts().size)
        assertEquals(2, server.lists.get())
    }

    @Test fun `opening the app`() { work { SyncWorker.syncOnOpen(app) } }

    @Test fun `a tap on a widget`() { work { SyncWorker.syncNow(app) } }

    @Test fun `a due widget tick without any account`() { work { SyncWorker.syncIfCacheAged(app) } }

    @Test fun `the pin of an account that returns while another one is pinned stays`() = runBlocking {
        val other = container.repository.upsertFromLogin(ProviderId.CODEX, "other", null, "Other", null, emptyMap())
        val visible = container.repository.upsertFromLogin(ProviderId.CODEX, "cliproxy:one", null, "Synced", null, emptyMap())
            .let { it.copy(attributes = mapOf("source" to "cliproxy")) }
        container.repository.saveAccount(visible.copy(attributes = visible.attributes + ("cliproxyHidden" to "true")))
        container.settingsStore.setPinnedAccounts(listOf(visible.localId))
        afterRead = { container.repository.saveAccount(visible) }

        assertTrue(container.statusIconChanges.setPinned(other.localId, true))

        assertEquals("it returned in between", null, afterRead)
        assertEquals(listOf(visible.localId, other.localId), container.settingsStore.settings.first().pinnedAccountIds)
    }

    @Test fun `a full refresh says that accounts could not be stored although an account failed`() =
        storageFailure { refresh() }

    @Test fun `a refresh of one account says that others could not be stored although it failed itself`() =
        storageFailure { refreshAccount(it) }

    private fun storageFailure(start: UsageViewModel.(String) -> Unit) = runBlocking {
        // Without a stored sign-in its own reading fails before any request.
        val own = container.repository.upsertFromLogin(ProviderId.CODEX, "own", null, "Own", null, emptyMap())
        failSynced = true
        val vm = UsageViewModel(container, app).also { viewModels.put("usage", it) }
        refreshing = vm.viewModelScope.coroutineContext[Job]
        vm.start(own.localId)
        val message = withTimeout(10_000) { vm.state.first { it.message != null } }.message
        assertEquals(CLIPROXY_ACCOUNTS_NOT_STORED, message)
        assertEquals("its own failure is on the account", SnapshotStatus.FAILED,
            container.repository.snapshot(own.localId)!!.status)
    }

    @Test fun `a refresh in the app and a removal`() = runBlocking {
        val vm = UsageViewModel(container, app).also { viewModels.put("usage", it) }
        refreshing = vm.viewModelScope.coroutineContext[Job]
        vm.refresh()
        val added = withTimeout(10_000) {
            container.repository.observeAccountUsage().first { it.singleOrNull()?.snapshot != null }
        }.single().account
        assertTrue(added.isCliProxy)

        // A pass has hidden the account between the tap and the removal.
        container.repository.saveAccount(added.copy(attributes = added.attributes + ("cliproxyHidden" to "true")))
        container.settingsStore.setPinnedAccounts(listOf(added.localId))
        val scope = vm.viewModelScope.coroutineContext[Job]!!
        val earlier = scope.children.toSet()
        vm.removeAccount(added.localId)
        withTimeout(10_000) { scope.children.filterNot { it in earlier }.toList().joinAll() }
        assertEquals("the pin goes with the account", emptyList<String>(),
            container.settingsStore.settings.first().pinnedAccountIds)
        // The record is stored before the row's deletion commits; only then is it the one entry.
        withTimeout(10_000) {
            container.cliProxy.state.first { it.accounts.singleOrNull()?.status == CliProxyAccountEntry.Status.REMOVED }
        }
        assertEquals(emptyList<Any>(), container.repository.allAccounts())
    }
}
