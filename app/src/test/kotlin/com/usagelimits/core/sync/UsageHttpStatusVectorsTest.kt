package com.usagelimits.core.sync

import com.usagelimits.core.auth.OAuthCredentials
import com.usagelimits.core.credits.MemoryCredentialStore
import com.usagelimits.core.database.AccountDao
import com.usagelimits.core.database.AccountEntity
import com.usagelimits.core.database.UsageRepository
import com.usagelimits.core.database.SnapshotDaoWithHistory
import com.usagelimits.core.database.UsageSnapshotEntity
import com.usagelimits.core.model.ConnectionStatus
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SharedVectors
import com.usagelimits.core.network.HttpClient
import com.usagelimits.core.network.ProviderEndpoints.Xai
import com.usagelimits.core.network.ProviderException
import com.usagelimits.providers.ProviderRegistry
import com.usagelimits.providers.UsageProvider
import com.usagelimits.providers.ollama.OllamaProvider
import com.usagelimits.providers.xai.XaiProvider
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

/**
 * What a usage read does with 401, 403, 429 and 5xx, proven against the vector file
 * `UsageHTTPStatusVectorsTests.swift` reads too: the failure the client raises, how many renewals
 * the engine spends on it, and what the failed reading stores. It also pins which failure an xAI
 * read reports when both of its billing routes fail.
 */
class UsageHttpStatusVectorsTest {

    @Serializable
    private data class VectorFile(
        val description: String,
        val cases: List<Vector>,
        val xaiRoutes: List<XaiRoute>,
        val sequences: List<StatusSequence>,
    )

    @Serializable
    private data class Vector(
        val name: String,
        val status: Int,
        val kind: String,
        val renewals: Int,
        val reconnect: Boolean,
        val pauseSeconds: Long?,
        val message: Messages,
    )

    @Serializable
    private data class XaiRoute(val name: String, val credits: Int, val billing: Int, val kind: String)

    @Serializable
    private data class StatusSequence(
        val name: String,
        val statuses: List<Int>,
        val reconnect: Boolean,
        val message: Messages,
    )

    @Serializable
    private data class Messages(val android: String, val ios: String)

    private val now = 1_757_000_000_000L

    private val account = ProviderAccount(
        localId = "ollama-1",
        provider = ProviderId.OLLAMA,
        externalAccountId = "ext-ollama-1",
        email = null,
        displayName = null,
        plan = null,
        credentialReference = "ollama_1",
        createdAt = now,
        lastSuccessfulSync = null,
    )

    /** Every request, the balance endpoint included, is answered with [status]. */
    private fun http(status: Int) = HttpClient(OkHttpClient.Builder().addInterceptor { chain ->
        Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(status).message("scripted")
            .body("{}".toResponseBody(HttpClient.JSON_MEDIA_TYPE)).build()
    }.build())

    /** The real Ollama provider, counting the renewals the engine asks of it. */
    private class CountingRenewals(private val inner: UsageProvider) : UsageProvider by inner {
        var renewals = 0
        override suspend fun refresh(credentials: OAuthCredentials): OAuthCredentials {
            renewals++
            return inner.refresh(credentials)
        }
    }

    private inner class OneAccountDao : AccountDao {
        private val entity = AccountEntity(
            localId = account.localId, provider = account.provider.id, externalAccountId = account.externalAccountId,
            email = null, displayName = null, plan = null, credentialReference = account.credentialReference,
            createdAt = now, lastSuccessfulSync = null,
        )
        override fun observeAll(): Flow<List<AccountEntity>> = flowOf(listOf(entity))
        override suspend fun getAll(): List<AccountEntity> = listOf(entity)
        override suspend fun getById(localId: String): AccountEntity? = entity.takeIf { it.localId == localId }
        override suspend fun getByExternalId(provider: String, externalAccountId: String) = null
        override suspend fun upsert(account: AccountEntity) = Unit
        override suspend fun deleteById(localId: String) = Unit
        override suspend fun markSynced(localId: String, timestamp: Long) = Unit
        override suspend fun setSortOrder(localId: String, order: Int) = Unit
        override suspend fun nextSortOrder(): Int = 0
    }

    private class RecordingSnapshotDao : SnapshotDaoWithHistory() {
        val written = mutableListOf<UsageSnapshotEntity>()
        override fun observeAll(): Flow<List<UsageSnapshotEntity>> = flowOf(written.toList())
        override suspend fun getAll(): List<UsageSnapshotEntity> = written.toList()
        override suspend fun getForAccount(accountId: String): UsageSnapshotEntity? = written.lastOrNull()
        override suspend fun backgroundNotBefore(accountId: String): Long? = written.lastOrNull()?.backgroundNotBefore
        override suspend fun upsert(snapshot: UsageSnapshotEntity) { written += snapshot }
        override suspend fun deleteForAccount(accountId: String) = Unit
    }

    private fun kind(failure: ProviderException): String = when (failure) {
        is ProviderException.Unauthorized -> "unauthorized"
        is ProviderException.Forbidden -> "forbidden"
        is ProviderException.RateLimited -> "rateLimited"
        is ProviderException.ServerError -> "unavailable"
        else -> failure::class.simpleName.orEmpty()
    }

    private fun parse(text: String): VectorFile {
        val vectors = SharedVectors.parse(text, VectorFile.serializer())
        require(vectors.cases.isNotEmpty()) { "the usage status vector file holds no cases" }
        require(vectors.xaiRoutes.isNotEmpty()) { "the usage status vector file holds no xAI route cases" }
        require(vectors.sequences.isNotEmpty()) { "the usage status vector file holds no sequences" }
        return vectors
    }

    private val file = SharedVectors.file("usage-http-status.json")

    // runTest, so the client's backoff between attempts at a 429 or a 5xx runs on virtual time.
    @Test
    fun `every status is classified, renewed and stored as both platforms agree`() = runTest {
        for (vector in parse(file.readText()).cases) {
            val provider = OllamaProvider(http(vector.status))
            val raised = try {
                provider.fetchUsage(account, OAuthCredentials("synthetic-ollama-key", null, null, null))
                null
            } catch (e: ProviderException) {
                e
            }
            assertEquals("${vector.name}: kind", vector.kind, raised?.let(::kind))

            val counting = CountingRenewals(provider)
            val snapshots = RecordingSnapshotDao()
            val credentials = MemoryCredentialStore().apply {
                items[account.credentialReference] = OAuthCredentials("synthetic-ollama-key", null, null, null)
            }
            SyncEngine(
                repository = UsageRepository(OneAccountDao(), snapshots),
                credentialStore = credentials,
                registry = ProviderRegistry(mapOf(ProviderId.OLLAMA to counting)),
                nowMs = { now },
            ).syncAccount(account)

            val stored = snapshots.written.last()
            assertEquals("${vector.name}: renewals", vector.renewals, counting.renewals)
            assertEquals("${vector.name}: pause", vector.pauseSeconds?.let { now + it * 1_000 }, stored.backgroundNotBefore)
            assertEquals("${vector.name}: message", vector.message.android, stored.errorMessage)
            assertEquals(
                "${vector.name}: reconnect",
                vector.reconnect,
                stored.connectionStatus == ConnectionStatus.RECONNECT_REQUIRED.name,
            )
        }
    }

    @Test
    fun `when both xAI billing routes fail the read reports the failure both platforms agree on`() = runTest {
        for (route in parse(file.readText()).xaiRoutes) {
            val http = HttpClient(OkHttpClient.Builder().addInterceptor { chain ->
                val status = when (chain.request().url.toString()) {
                    Xai.BILLING_CREDITS_URL -> route.credits
                    Xai.BILLING_URL -> route.billing
                    else -> error("unexpected request ${chain.request().url}")
                }
                Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(status).message("scripted")
                    .body("{}".toResponseBody(HttpClient.JSON_MEDIA_TYPE)).build()
            }.build())
            val raised = try {
                XaiProvider(http, nowMs = { now }).fetchUsage(
                    account.copy(provider = ProviderId.XAI), OAuthCredentials("synthetic-xai-token", null, null, null),
                )
                null
            } catch (e: ProviderException) {
                e
            }
            assertEquals(route.name, route.kind, raised?.let(::kind))
        }
    }

    // runTest, so the client's backoff between attempts at a 5xx runs on virtual time.
    @Test
    fun `successive failures leave the connection state both platforms agree on`() = runTest {
        for (sequence in parse(file.readText()).sequences) {
            // One stored row and one credential across the syncs, as on a device.
            val snapshots = RecordingSnapshotDao()
            val credentials = MemoryCredentialStore().apply {
                items[account.credentialReference] = OAuthCredentials("synthetic-ollama-key", null, null, null)
            }
            for (status in sequence.statuses) {
                SyncEngine(
                    repository = UsageRepository(OneAccountDao(), snapshots),
                    credentialStore = credentials,
                    registry = ProviderRegistry(mapOf(ProviderId.OLLAMA to OllamaProvider(http(status)))),
                    nowMs = { now },
                ).syncAccount(account)
            }

            val stored = snapshots.written.last()
            assertEquals("${sequence.name}: message", sequence.message.android, stored.errorMessage)
            assertEquals(
                "${sequence.name}: reconnect",
                sequence.reconnect,
                stored.connectionStatus == ConnectionStatus.RECONNECT_REQUIRED.name,
            )
        }
    }

    /** Ollama reads, with a renewal that asks a token endpoint answering every request with 403. */
    private class RefusedRenewal(private val inner: UsageProvider, private val token: HttpClient) : UsageProvider by inner {
        override suspend fun refresh(credentials: OAuthCredentials): OAuthCredentials {
            token.request(url = "https://auth.example.invalid/oauth/token")
            error("the token endpoint answered")
        }
    }

    // Not a vector case: Ollama renews nothing on either platform, and iOS reads a token
    // endpoint's 403 as a rejected credential before it reaches the stored state.
    @Test
    fun `a renewal refused with 403 keeps the reconnect a lost sign-in asked for`() = runTest {
        val snapshots = RecordingSnapshotDao()
        val credentials = MemoryCredentialStore().apply {
            items[account.credentialReference] = OAuthCredentials("synthetic-ollama-key", null, null, null)
        }
        suspend fun sync(provider: UsageProvider) = SyncEngine(
            repository = UsageRepository(OneAccountDao(), snapshots),
            credentialStore = credentials,
            registry = ProviderRegistry(mapOf(ProviderId.OLLAMA to provider)),
            nowMs = { now },
        ).syncAccount(account)

        sync(OllamaProvider(http(401)))
        assertEquals(ConnectionStatus.RECONNECT_REQUIRED.name, snapshots.written.last().connectionStatus)

        // The read is rejected again, and the renewal it starts is refused: the grant is still
        // dead, so the account still offers Reconnect.
        sync(RefusedRenewal(OllamaProvider(http(401)), http(403)))
        assertEquals(ConnectionStatus.RECONNECT_REQUIRED.name, snapshots.written.last().connectionStatus)
    }

    @Test
    fun `an unknown key fails the suite instead of skipping the case`() {
        val renamed = """
            {"description": "", "cases": [{"name": "x", "status": 403, "kind": "forbidden", "renewals": 0,
              "reconnect": false, "pauseSeconds": null, "message": {"android": "a", "ios": "a"}, "retries": 0}],
             "xaiRoutes": [{"name": "x", "credits": 503, "billing": 403, "kind": "forbidden"}],
             "sequences": [{"name": "x", "statuses": [401, 403], "reconnect": false, "message": {"android": "a", "ios": "a"}}]}
        """.trimIndent()

        assertThrows(SerializationException::class.java) { parse(renamed) }
    }

    @Test
    fun `an empty file or an empty case list fails the suite`() {
        assertThrows(SerializationException::class.java) { parse("") }
        assertThrows(IllegalArgumentException::class.java) {
            parse("""{"description": "", "cases": [], "xaiRoutes": [], "sequences": []}""")
        }
    }
}
