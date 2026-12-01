package com.usagelimits.feature

import androidx.lifecycle.ViewModelStore
import androidx.lifecycle.viewModelScope
import androidx.test.core.app.ApplicationProvider
import androidx.work.WorkManager
import com.usagelimits.R
import com.usagelimits.UsageLimitsApp
import com.usagelimits.core.auth.CredentialStore
import com.usagelimits.core.auth.CredentialWriteException
import com.usagelimits.core.credits.MemoryCredentialStore
import com.usagelimits.core.di.AppContainer
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.sync.Publication
import com.usagelimits.core.sync.resetTestWorkManager
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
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
    private var publicationFails = false
    private var deleteFails = false
    private lateinit var container: AppContainer
    private lateinit var vm: UsageViewModel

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
            override val publication = object : Publication {
                override suspend fun cacheMoved() { if (publicationFails) throw IOException("fixture write failure") }
                override suspend fun presentationChanged() {}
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

    @Test fun `a refresh that fails outside the sync shows refresh failed and ends`() = runBlocking {
        publicationFails = true

        vm.refresh()

        assertEquals(app.getString(R.string.message_refresh_failed), message())
        assertFalse(vm.state.value.isRefreshing)
    }

    @Test fun `a single account refresh that fails outside the sync shows refresh failed and ends`() = runBlocking {
        val account = container.repository.upsertFromLogin(ProviderId.CODEX, "one", null, null, null, emptyMap())
        publicationFails = true

        vm.refreshAccount(account.localId)

        assertEquals(app.getString(R.string.message_refresh_failed), message())
        assertFalse(vm.state.value.isRefreshing)
    }

    @Test fun `a removal whose credential delete fails says so and keeps the account`() = runBlocking {
        val account = container.repository.upsertFromLogin(ProviderId.CODEX, "kept", null, null, null, emptyMap())
        deleteFails = true

        vm.removeAccount(account.localId)

        assertEquals(app.getString(R.string.message_account_remove_failed), message())
        assertNotNull(container.repository.account(account.localId))
    }
}
