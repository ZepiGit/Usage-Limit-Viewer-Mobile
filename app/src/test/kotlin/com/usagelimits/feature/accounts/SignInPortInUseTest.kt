package com.usagelimits.feature.accounts

import android.app.Application
import android.os.Looper
import androidx.test.core.app.ApplicationProvider
import com.usagelimits.UsageLimitsApp
import com.usagelimits.core.auth.OAuthCredentials
import com.usagelimits.core.credits.MemoryCredentialStore
import com.usagelimits.core.database.AccountDao
import com.usagelimits.core.database.AccountEntity
import com.usagelimits.core.database.UsageRepository
import com.usagelimits.core.database.SnapshotDaoWithHistory
import com.usagelimits.core.database.UsageSnapshotEntity
import com.usagelimits.core.di.AppContainer
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.network.ProviderException
import com.usagelimits.core.oauth.LoopbackServer
import com.usagelimits.core.sync.SyncEngine
import com.usagelimits.drainActivityFixtureWork
import com.usagelimits.providers.LoginChallenge
import com.usagelimits.providers.ProviderProfile
import com.usagelimits.providers.ProviderRegistry
import com.usagelimits.providers.UsageProvider
import com.usagelimits.providers.UsageResult
import com.usagelimits.ui.text.storedMessageText
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.net.BindException
import java.net.InetAddress
import java.net.ServerSocket
import java.net.SocketException

/**
 * A browser sign-in whose loopback port another app holds is told so, in words the user can act
 * on. It used to share the sync wording of every unexpected failure and read "Refresh failed".
 * A listener that fails for any other reason names no port, since freeing one would not help.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SignInPortInUseTest {

    private val app: Application = ApplicationProvider.getApplicationContext()

    @After
    fun drainStartupWork() {
        (app as? UsageLimitsApp)?.drainActivityFixtureWork()
    }

    /** Starts [listener] the way the redirect providers do, and goes no further. */
    private class RedirectProvider(private val listener: LoopbackServer) : UsageProvider {
        override val providerId = ProviderId.CLAUDE
        override suspend fun beginLogin(): LoginChallenge {
            listener.start()
            error("the listener opened")
        }
        override suspend fun completeLogin(challenge: LoginChallenge, userInput: String?): OAuthCredentials =
            error("unused")
        override suspend fun refresh(credentials: OAuthCredentials) = credentials
        override suspend fun fetchProfile(credentials: OAuthCredentials): ProviderProfile = error("unused")
        override suspend fun fetchUsage(account: ProviderAccount, credentials: OAuthCredentials): UsageResult =
            error("unused")
    }

    /** The sign-in failure shown when [listener] cannot open. */
    private fun failureShown(listener: LoopbackServer): String {
        val container = object : AppContainer(app) {
            override val providerRegistry = ProviderRegistry(mapOf(ProviderId.CLAUDE to RedirectProvider(listener)))
        }
        val vm = AddAccountViewModel(container)
        vm.startLogin(app, ProviderId.CLAUDE)
        shadowOf(Looper.getMainLooper()).idle()
        return (vm.state.value as AddAccountState.Failed).message
    }

    /** The sign-in failure shown while another socket holds the listener's port. */
    private fun failureWhilePortIsTaken(): String {
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { held ->
            return failureShown(LoopbackServer(held.localPort)).replace(held.localPort.toString(), "<port>")
        }
    }

    /** A listener the OS was to place on a port of its choosing, failing as a device can. */
    private fun systemPortListener() = LoopbackServer(0, openSocket = { throw BindException("Address already in use") })

    @Test
    fun `a taken sign-in port names the port instead of a refresh failure`() {
        assertEquals(
            "Port <port> is in use, so the sign-in cannot be received. Close whatever is using it and try again.",
            failureWhilePortIsTaken(),
        )
    }

    @Test
    @Config(qualifiers = "de")
    fun `a taken sign-in port is explained in German too`() {
        assertEquals(
            "Port <port> wird bereits verwendet, daher kann die Anmeldung nicht empfangen werden. " +
                "Beende, was den Port belegt, und versuche es erneut.",
            failureWhilePortIsTaken(),
        )
    }

    @Test
    fun `a listener that fails for any other reason names no port`() {
        val sentence = "The sign-in could not open a local listener for the browser's reply. Try again."
        assertEquals(sentence, failureShown(systemPortListener()))
        assertEquals(sentence, failureShown(LoopbackServer(54545, openSocket = { throw SocketException("no socket") })))
    }

    @Test
    @Config(qualifiers = "de")
    fun `a listener that fails for any other reason is explained in German too`() {
        assertEquals(
            "Die Anmeldung konnte keinen lokalen Empfänger für die Antwort des Browsers öffnen. Versuche es erneut.",
            failureShown(systemPortListener()),
        )
    }

    @Test
    fun `an unexpected sync failure still reads Refresh failed`() = runBlocking {
        val account = ProviderAccount(
            localId = "a", provider = ProviderId.CLAUDE, externalAccountId = "ext-a", email = null,
            displayName = null, plan = null, credentialReference = "claude_a", createdAt = 0L, lastSuccessfulSync = null,
        )
        val provider = object : UsageProvider by RedirectProvider(LoopbackServer(0)) {
            override suspend fun fetchUsage(account: ProviderAccount, credentials: OAuthCredentials): UsageResult =
                throw ProviderException.Unexpected("HTTP 404", statusCode = 404)
        }
        val credentials = MemoryCredentialStore().apply {
            items[account.credentialReference] = OAuthCredentials("synthetic-access", null, null, null)
        }
        val outcome = SyncEngine(
            repository = UsageRepository(NoAccountDao(), NoSnapshotDao()),
            credentialStore = credentials,
            registry = ProviderRegistry(mapOf(ProviderId.CLAUDE to provider)),
            nowMs = { 0L },
        ).syncAccount(account)

        assertEquals("Refresh failed", outcome.message)
        assertEquals("Refresh failed", storedMessageText(app.resources, outcome.message.orEmpty()))
    }

    private class NoAccountDao : AccountDao {
        override fun observeAll(): Flow<List<AccountEntity>> = flowOf(emptyList())
        override suspend fun getAll(): List<AccountEntity> = emptyList()
        override suspend fun getById(localId: String): AccountEntity? = null
        override suspend fun getByExternalId(provider: String, externalAccountId: String) = null
        override suspend fun upsert(account: AccountEntity) = Unit
        override suspend fun deleteById(localId: String) = Unit
        override suspend fun markSynced(localId: String, timestamp: Long) = Unit
        override suspend fun setSortOrder(localId: String, order: Int) = Unit
        override suspend fun nextSortOrder(): Int = 0
    }

    private class NoSnapshotDao : SnapshotDaoWithHistory() {
        override fun observeAll(): Flow<List<UsageSnapshotEntity>> = flowOf(emptyList())
        override suspend fun getAll(): List<UsageSnapshotEntity> = emptyList()
        override suspend fun getForAccount(accountId: String): UsageSnapshotEntity? = null
        override suspend fun backgroundNotBefore(accountId: String): Long? = null
        override suspend fun upsert(snapshot: UsageSnapshotEntity) = Unit
        override suspend fun deleteForAccount(accountId: String) = Unit
    }
}
