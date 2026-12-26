package com.usagelimits.feature.accounts

import android.Manifest
import android.app.NotificationManager
import androidx.lifecycle.ViewModelStore
import androidx.test.core.app.ApplicationProvider
import androidx.work.WorkManager
import com.usagelimits.R
import com.usagelimits.UsageLimitsApp
import com.usagelimits.core.auth.CredentialStore
import com.usagelimits.core.auth.OAuthCredentials
import com.usagelimits.core.credits.MemoryCredentialStore
import com.usagelimits.core.di.AppContainer
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WindowCategory
import com.usagelimits.core.network.ProviderException
import com.usagelimits.core.sync.resetTestWorkManager
import com.usagelimits.providers.LoginChallenge
import com.usagelimits.providers.ProviderProfile
import com.usagelimits.providers.ProviderRegistry
import com.usagelimits.providers.UsageProvider
import com.usagelimits.providers.UsageResult
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper

@RunWith(RobolectricTestRunner::class)
@Config(application = UsageLimitsApp::class, sdk = [36])
@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
class AddAccountPublicationTest {
    private val app: UsageLimitsApp get() = ApplicationProvider.getApplicationContext()
    private val viewModels = ViewModelStore()
    private var failBoundary = false

    @Before fun setUp() = runBlocking {
        app.startupJob?.join()
        WorkManager.getInstance(app).cancelAllWork().result.get()
        shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        Dispatchers.setMain(UnconfinedTestDispatcher())
    }

    @After fun tearDown() {
        viewModels.clear()
        WorkManager.getInstance(app).cancelAllWork().result.get()
        ShadowLooper.idleMainLooper()
        resetTestWorkManager()
        Dispatchers.resetMain()
    }

    @Test fun `adding an account publishes an alert-worthy first reading`() = addAccount()

    @Test fun `adding an account succeeds and alerts even when boundary scheduling fails`() {
        failBoundary = true
        addAccount()
    }

    @Test fun `a rejected pasted key asks the user to check the key`() = runBlocking {
        val vm = viewModel(login = { throw ProviderException.Unauthorized() })
        startKeyLogin(vm)
        val failed = vm.state.first { it is AddAccountState.Failed } as AddAccountState.Failed
        assertEquals(app.getString(R.string.auth_key, ProviderId.CLAUDE.displayName), failed.message)
        assertTrue(failed.viaKey)
    }

    @Test fun `a denied key shows access guidance and not the server response`() = runBlocking {
        val vm = viewModel(login = { throw ProviderException.Forbidden("secret in body") })
        startKeyLogin(vm)
        val failed = vm.state.first { it is AddAccountState.Failed } as AddAccountState.Failed
        assertEquals(app.getString(R.string.auth_denied, ProviderId.CLAUDE.displayName), failed.message)
    }

    @Test fun `failed sign-in never displays a transport diagnostic with a secret`() = runBlocking {
        val vm = viewModel(login = { throw ProviderException.Offline("Could not connect to https://secret.invalid/?key=secret.") })
        startKeyLogin(vm)
        val failed = vm.state.first { it is AddAccountState.Failed } as AddAccountState.Failed
        assertEquals(app.getString(R.string.auth_unknown, ProviderId.CLAUDE.displayName), failed.message)
    }

    @Test fun `a sign-in that fits no single account says that nothing was changed`() = ambiguousSignIn(
        "This account cannot be told apart from another one that is already here. Nothing was changed.",
    )

    @Test
    @Config(qualifiers = "de")
    fun `a sign-in that fits no single account is explained in German too`() = ambiguousSignIn(
        "Dieses Konto lässt sich nicht von einem anderen unterscheiden, das schon hier ist. Es wurde nichts geändert.",
    )

    private fun ambiguousSignIn(sentence: String) = runBlocking {
        val workspace = mapOf("chatgpt_account_id" to "workspace-one")
        // Without an address nothing says which member of the workspace signed in.
        val codex = container(
            provider = ProviderId.CODEX, profile = ProviderProfile("workspace-one", null, null, "Plus", workspace),
        )
        val member = codex.directSignIn.store(
            ProviderId.CODEX, ProviderProfile("workspace-one", "ada@example.test", null, "Plus", workspace),
            OAuthCredentials("fixture", null, null, null),
        )
        val vm = AddAccountViewModel(codex).also { viewModels.put("add", it) }
        startKeyLogin(vm, ProviderId.CODEX)
        val finished = vm.state.first { it is AddAccountState.Success || it is AddAccountState.Failed }
        assertEquals(sentence, (finished as AddAccountState.Failed).message)
        assertEquals(listOf(member), codex.repository.accounts())
    }

    @Test fun `submitting a key shows progress while the provider checks it`() = runBlocking {
        val checking = CompletableDeferred<Unit>()
        val finishCheck = CompletableDeferred<Unit>()
        val vm = viewModel(login = {
            checking.complete(Unit)
            finishCheck.await()
            throw ProviderException.Offline()
        })
        startKeyLogin(vm)
        checking.await()
        try {
            assertEquals(AddAccountState.Starting(ProviderId.CLAUDE), vm.state.value)
        } finally {
            finishCheck.complete(Unit)
            vm.state.first { it is AddAccountState.Failed }
        }
        Unit
    }

    @Test fun `a failed key write removes the new account row`() = runBlocking {
        val container = failingSaveContainer()
        val vm = AddAccountViewModel(container).also { viewModels.put("add", it) }
        startKeyLogin(vm)
        vm.state.first { it is AddAccountState.Failed }
        assertTrue(container.repository.accounts().none { it.externalAccountId == "fixture" })
    }

    @Test fun `a failed replacement keeps an existing account even when its old key is missing`() = runBlocking {
        val container = failingSaveContainer()
        val existing = container.repository.upsertFromLogin(
            ProviderId.CLAUDE, "fixture", null, null, null, emptyMap(),
        )
        val vm = AddAccountViewModel(container).also { viewModels.put("add", it) }
        startKeyLogin(vm)
        vm.state.first { it is AddAccountState.Failed }
        assertEquals(existing.localId, container.repository.account(existing.localId)?.localId)
    }

    private fun failingSaveContainer() = container(
        credentials = object : CredentialStore by MemoryCredentialStore() {
            override suspend fun save(reference: String, credentials: OAuthCredentials) {
                throw IllegalStateException("Key write failed")
            }
        },
    )

    private fun viewModel(login: suspend () -> OAuthCredentials) =
        AddAccountViewModel(container(login = login)).also { viewModels.put("add", it) }

    private suspend fun startKeyLogin(vm: AddAccountViewModel, provider: ProviderId = ProviderId.CLAUDE) {
        vm.startLogin(app, provider)
        vm.state.first { it is AddAccountState.AwaitingApiKey }
        vm.submitApiKey("fixture")
    }

    private fun container(
        credentials: CredentialStore = MemoryCredentialStore(),
        provider: ProviderId = ProviderId.CLAUDE,
        profile: ProviderProfile = ProviderProfile("fixture", "test@example.com", null, "Pro"),
        login: suspend () -> OAuthCredentials = { OAuthCredentials("fixture", null, null, null) },
    ): AppContainer {
        val client = object : UsageProvider {
            override val providerId = provider
            override suspend fun beginLogin() = LoginChallenge.ApiKey("https://example.test", "Key")
            override suspend fun completeLogin(challenge: LoginChallenge, userInput: String?) = login()
            override suspend fun refresh(credentials: OAuthCredentials) = credentials
            override suspend fun fetchProfile(credentials: OAuthCredentials) = profile
            override suspend fun fetchUsage(account: ProviderAccount, credentials: OAuthCredentials) =
                UsageResult(listOf(UsageWindow("weekly", "Weekly", WindowCategory.WEEKLY,
                    usedPercent = 95.0, resetAt = System.currentTimeMillis() + 3_600_000,
                    periodSeconds = 604_800, exhausted = false)))
        }
        return object : AppContainer(app) {
            override val credentialStore = credentials
            override val providerRegistry = ProviderRegistry(mapOf(provider to client))
            override val publication by lazy {
                if (!failBoundary) super.publication
                else com.usagelimits.core.sync.OutOfAppPublication(
                    app, repository, creditRepository, settingsStore,
                    notificationPublisher, statusIconPublisher,
                    scheduleBoundary = { throw IllegalStateException("WorkManager unavailable") },
                )
            }
        }
    }

    private fun addAccount() = runBlocking {
        val vm = viewModel(login = { OAuthCredentials("fixture", null, null, null) })
        startKeyLogin(vm)
        val finished = vm.state.first { it is AddAccountState.Success || it is AddAccountState.Failed }

        assertTrue("Login must finish before checking its publication: $finished", finished is AddAccountState.Success)
        val alerts = shadowOf(app.getSystemService(NotificationManager::class.java)).allNotifications
            .filter { it.channelId == "usage_alerts" }
        assertEquals("The first low reading must not wait for another sync", 1, alerts.size)
        if (failBoundary) {
            assertTrue("The broken scheduler must exercise failure containment",
                org.robolectric.shadows.ShadowLog.getLogsForTag("Publication").any {
                    it.msg == "presentation boundary publication failed" && it.throwable != null
                })
        }
    }
}
