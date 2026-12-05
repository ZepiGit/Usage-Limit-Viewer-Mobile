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
import com.usagelimits.core.database.UsageRepository
import com.usagelimits.core.di.AppContainer
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.settings.SettingsStore
import com.usagelimits.core.sync.Publication
import com.usagelimits.core.sync.resetTestWorkManager
import kotlinx.coroutines.Dispatchers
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
    private var deleteFails = false
    private var presentationChanges = 0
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
            override val settingsStore = SettingsStore(settingsData)
            override val publication = object : Publication {
                override suspend fun cacheMoved() {}
                override suspend fun presentationChanged() { presentationChanges++ }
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
