package com.usagelimits.feature

import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.emptyPreferences
import androidx.lifecycle.ViewModelStore
import androidx.lifecycle.viewModelScope
import androidx.test.core.app.ApplicationProvider
import androidx.work.WorkManager
import com.usagelimits.R
import com.usagelimits.UsageLimitsApp
import com.usagelimits.core.auth.CredentialStore
import com.usagelimits.core.auth.CredentialWriteException
import com.usagelimits.core.credits.MemoryCredentialStore
import com.usagelimits.core.database.AccountDao
import com.usagelimits.core.database.AccountEntity
import com.usagelimits.core.database.RoomTransactionRunner
import com.usagelimits.core.database.TransactionRunner
import com.usagelimits.core.database.UsageRepository
import com.usagelimits.core.di.AppContainer
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.settings.SettingsStore
import com.usagelimits.core.sync.Publication
import com.usagelimits.core.sync.resetTestWorkManager
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.withTimeoutOrNull
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper
import java.io.IOException

/**
 * A refresh or an account removal the person starts can meet a disk or a keystore that says no.
 * The view model's scope has no exception handler, so such a failure used to end the process.
 * These fixtures force the failure and check what the person sees afterwards.
 */
@RunWith(RobolectricTestRunner::class)
@Config(application = UsageLimitsApp::class, sdk = [36])
@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
class UsageViewModelStorageFailureTest {
    private val app: UsageLimitsApp get() = ApplicationProvider.getApplicationContext()
    private val viewModels = ViewModelStore()
    private val preferences = MutableStateFlow<Preferences>(emptyPreferences())
    private var accountListReadFails = false
    private var accountReadFails = false
    private var settingsWriteFails = false
    private var beforeCommit: suspend () -> Unit = {}
    private var deleteFails = false
    private var presentationChanges = 0
    private var recordPublication: suspend () -> Unit = {}
    private var publicationGate: CompletableDeferred<Unit>? = null
    private val firstPublication = CompletableDeferred<Unit>()
    private lateinit var container: AppContainer
    private lateinit var vm: UsageViewModel

    private val settingsData = object : DataStore<Preferences> {
        override val data = preferences

        override suspend fun updateData(transform: suspend (Preferences) -> Preferences): Preferences {
            if (settingsWriteFails) throw IOException("fixture settings write failure")
            val updated = transform(preferences.value)
            preferences.value = updated
            return updated
        }
    }

    @Before fun setUp() = runBlocking {
        app.startupJob?.join()
        WorkManager.getInstance(app).cancelAllWork().result.get()
        Dispatchers.setMain(UnconfinedTestDispatcher())
        val memory = MemoryCredentialStore()
        container = object : AppContainer(app) {
            override val credentialStore = object : CredentialStore by memory {
                override suspend fun delete(reference: String) {
                    if (deleteFails) throw CredentialWriteException(reference)
                    memory.delete(reference)
                }
            }
            override val repository: UsageRepository by lazy {
                val accounts = database.accountDao()
                UsageRepository(
                    object : AccountDao by accounts {
                        override suspend fun getAll(): List<AccountEntity> {
                            if (accountListReadFails) throw IOException("fixture account list read failure")
                            return accounts.getAll()
                        }

                        override suspend fun getById(localId: String): AccountEntity? {
                            if (accountReadFails) throw IOException("fixture account read failure")
                            return accounts.getById(localId)
                        }
                    },
                    database.usageSnapshotDao(),
                    transactions = RoomTransactionRunner(database),
                )
            }
            override val transactions = object : TransactionRunner {
                private val room by lazy { RoomTransactionRunner(database) }
                override suspend fun <T> inTransaction(block: suspend () -> T): T = room.inTransaction {
                    block().also { beforeCommit() }
                }
            }
            override val settingsStore = SettingsStore(settingsData)
            override val publication = object : Publication {
                override suspend fun cacheMoved() {}
                override suspend fun presentationChanged() {
                    recordPublication()
                    presentationChanges++
                    firstPublication.complete(Unit)
                    publicationGate?.await()
                }
                override suspend fun notificationsAllowedAgain() {}
            }
        }
        vm = UsageViewModel(container, app)
        viewModels.put("usage", vm)
    }

    @After fun tearDown() {
        viewModels.clear()
        runBlocking { vm.viewModelScope.coroutineContext[Job]!!.join() }
        WorkManager.getInstance(app).cancelAllWork().result.get()
        ShadowLooper.idleMainLooper()
        resetTestWorkManager()
        Dispatchers.resetMain()
    }

    @Test fun `a failed order preference write rolls back the rows and reports the failure`() = runBlocking {
        val ids = listOf("first", "second").map {
            container.repository.upsertFromLogin(ProviderId.CODEX, it, null, null, null, emptyMap()).localId
        }
        settingsWriteFails = true
        vm.reorderAccounts(ids.reversed())
        assertEquals(app.getString(R.string.message_order_save_failed), message())
        assertEquals(ids, container.repository.accounts().map { it.localId })
        assertFalse(container.settingsStore.settings.first().accountsManuallyOrdered)
        assertEquals(0, presentationChanges)
    }

    @Test fun `a failed order commit restores automatic order and reports the failure`() = runBlocking {
        val ids = listOf("first", "second").map {
            container.repository.upsertFromLogin(ProviderId.CODEX, it, null, null, null, emptyMap()).localId
        }
        beforeCommit = { throw IOException("fixture commit failure") }
        vm.reorderAccounts(ids.reversed())
        assertEquals(app.getString(R.string.message_order_save_failed), message())
        assertEquals(ids, container.repository.accounts().map { it.localId })
        assertFalse("manual order was switched on without a committed order",
            container.settingsStore.settings.first().accountsManuallyOrdered)
        assertEquals(0, presentationChanges)
    }

    @Test fun `clearing the view model still commits and publishes both queued drops in order`() = runBlocking {
        val ids = listOf("one", "two", "three").map {
            container.repository.upsertFromLogin(ProviderId.CODEX, it, null, null, null, emptyMap()).localId
        }
        val first = ids.reversed()
        val last = listOf(ids[1], ids[2], ids[0])
        val started = CompletableDeferred<Unit>()
        val gate = CompletableDeferred<Unit>()
        val scope = vm.viewModelScope.coroutineContext[Job]!!
        val publishedOrders = mutableListOf<List<String>>()
        recordPublication = { publishedOrders += container.repository.accounts().map { it.localId } }
        beforeCommit = { started.complete(Unit); gate.await() }
        try {
            vm.reorderAccounts(first)
            withTimeout(5_000) { started.await() }
            vm.reorderAccounts(last)
            viewModels.clear()
        } finally {
            gate.complete(Unit)
        }
        withTimeout(5_000) { scope.join() }
        assertEquals(listOf(first, last), publishedOrders)
        assertEquals(last, container.repository.accounts().map { it.localId })
    }

    @Test fun `drops and automatic mode publish in sequence and automatic keeps the last order`() = runBlocking {
        val ids = listOf("one", "two", "three").map {
            container.repository.upsertFromLogin(ProviderId.CODEX, it, null, null, null, emptyMap()).localId
        }
        val scope = vm.viewModelScope.coroutineContext[Job]!!
        val background = scope.children.toSet()
        val gate = CompletableDeferred<Unit>()
        publicationGate = gate
        try {
            vm.reorderAccounts(ids.reversed())
            withTimeout(5_000) { firstPublication.await() }
            vm.reorderAccounts(listOf(ids[1], ids[2], ids[0]))
            vm.setAutomaticAccountOrder()
            assertEquals(ids.reversed(), container.repository.accounts().map { it.localId })
            assertEquals(true, container.settingsStore.settings.first().accountsManuallyOrdered)
            assertEquals(1, presentationChanges)
        } finally {
            gate.complete(Unit)
        }
        withTimeout(5_000) { scope.children.filterNot { it in background }.toList().joinAll() }
        assertEquals(listOf(ids[1], ids[2], ids[0]), container.repository.accounts().map { it.localId })
        assertFalse(container.settingsStore.settings.first().accountsManuallyOrdered)
        assertEquals(3, presentationChanges)
    }

    private suspend fun message() = withTimeoutOrNull(5_000) { vm.state.first { it.message != null } }?.message

    private suspend fun finishedRefreshFailure(): UsageUiState {
        val expected = app.getString(R.string.message_refresh_failed)
        return checkNotNull(withTimeoutOrNull(5_000) {
            vm.state.first { it.message == expected && !it.isRefreshing }
        })
    }

    @Test fun `a refresh whose account list read fails shows refresh failed after it ends`() = runBlocking {
        accountListReadFails = true

        vm.refresh()

        val finished = finishedRefreshFailure()
        assertEquals(app.getString(R.string.message_refresh_failed), finished.message)
        assertFalse(finished.isRefreshing)
    }

    @Test fun `a single account refresh whose account read fails shows refresh failed after it ends`() = runBlocking {
        val account = container.repository.upsertFromLogin(ProviderId.CODEX, "one", null, null, null, emptyMap())
        accountReadFails = true

        vm.refreshAccount(account.localId)

        val finished = finishedRefreshFailure()
        assertEquals(app.getString(R.string.message_refresh_failed), finished.message)
        assertFalse(finished.isRefreshing)
    }

    @Test fun `a removal whose credential delete fails says so and keeps the account`() = runBlocking {
        val account = container.repository.upsertFromLogin(ProviderId.CODEX, "kept", null, null, null, emptyMap())
        deleteFails = true

        vm.removeAccount(account.localId)

        assertEquals(app.getString(R.string.message_account_remove_failed), message())
        assertNotNull(container.repository.account(account.localId))
    }

    @Test fun `a failed alert preference write reports that changes were not saved`() = runBlocking {
        val previous = container.settingsStore.settings.first().notifyBelow20Percent
        settingsWriteFails = true

        vm.setNotifyBelow20(!previous)

        assertEquals(app.getString(R.string.message_changes_save_failed), message())
        assertEquals(previous, container.settingsStore.settings.first().notifyBelow20Percent)
    }

    @Test fun `a failed pin write reports the failure and clears the pending pin`() = runBlocking {
        val account = container.repository.upsertFromLogin(ProviderId.CODEX, "pin", null, null, null, emptyMap())
        settingsWriteFails = true

        vm.setPinned(account.localId, true)

        val failed = withTimeoutOrNull(5_000) {
            vm.state.first { it.message != null && it.pendingPins.isEmpty() }
        }
        assertEquals(app.getString(R.string.message_changes_save_failed), failed?.message)
        assertFalse(account.localId in container.settingsStore.settings.first().pinnedAccountIds)
        assertEquals(0, presentationChanges)
    }

    @Test fun `a removed account whose pin cleanup fails reports removal and repaints`() = runBlocking {
        val account = container.repository.upsertFromLogin(ProviderId.CODEX, "removed", null, null, null, emptyMap())
        settingsWriteFails = true

        vm.removeAccount(account.localId)

        assertEquals(app.getString(R.string.message_account_remove_cleanup_failed), message())
        assertNull(container.repository.account(account.localId))
        assertEquals(1, presentationChanges)
    }
}
