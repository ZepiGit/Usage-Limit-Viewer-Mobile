package com.usagelimits.core.database

import android.app.Application
import androidx.test.core.app.ApplicationProvider
import com.usagelimits.core.auth.OAuthCredentials
import com.usagelimits.core.credits.MemoryCredentialStore
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SharedVectors
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.model.UsageSample
import com.usagelimits.core.model.UsageSnapshot
import com.usagelimits.core.model.UsageTrends
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WindowCategory
import com.usagelimits.core.sync.RateLimitCooldown
import com.usagelimits.core.sync.SyncEngine
import com.usagelimits.providers.ProviderRegistry
import com.usagelimits.providers.scriptedHttp
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.Serializable
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(application = Application::class, sdk = [36])
@GraphicsMode(GraphicsMode.Mode.LEGACY)
class HistoryStorageTest {
    private val context: Application get() = ApplicationProvider.getApplicationContext()
    private lateinit var db: UsageLimitsDatabase
    private var now = 0L

    @Before fun open() {
        context.deleteDatabase("usage_limits.db")
        db = UsageLimitsDatabase.build(context)
    }

    @After fun close() {
        db.close()
        context.deleteDatabase("usage_limits.db")
    }

    @Test fun `a sync takes over the plan the provider names and keeps it when none is named`() = runBlocking {
        val repository = UsageRepository(db.accountDao(), db.usageSnapshotDao())
        val account = repository.upsertFromLogin(ProviderId.ZAI, "one", null, "Zoe", "Lite", emptyMap())
        val credentials = MemoryCredentialStore()
        credentials.save(account.credentialReference, OAuthCredentials("key", null, null, null))
        suspend fun sync(level: String): String? {
            val body = """{"code":200,"data":{"limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":12}]$level}}"""
            val engine = SyncEngine(repository, credentials, ProviderRegistry(scriptedHttp(200 to body)))
            assertTrue(engine.syncAccount(account).success)
            return repository.account(account.localId)?.plan
        }

        assertEquals("Max", sync(""","level":"max""""))
        assertEquals("Max", sync(""))
    }

    @Test fun `one changed reading converts one row and keeps the rest of the live cache`() = runBlocking {
        val ids = List(21) { "id-$it" }
        val caller = Thread.currentThread()
        val accounts = object : AccountDao by db.accountDao() {
            override fun observeAll() = flow {
                assertNotEquals(caller, Thread.currentThread())
                emit(ids.map { AccountEntity(it, "codex", it, null, null, null, it, 1, null) })
            }
        }
        val changes = Channel<List<UsageSnapshotEntity>>()
        val snapshots = object : UsageSnapshotDao by db.usageSnapshotDao() {
            override fun observeAll() = changes.receiveAsFlow()
        }
        val readings = ids.map { id ->
            val windows = (0..2).joinToString(prefix = "[", postfix = "]") {
                """{"id":"w$it","label":"Weekly","category":"WEEKLY","usedPercent":40.0}"""
            }
            UsageSnapshotEntity(id, 1, "OK", null, windows, "[]")
        }.toMutableList()
        val observed = Channel<List<AccountUsage>>()
        val job = launch { UsageRepository(accounts, snapshots).observeAccountUsage().collect { observed.send(it) } }
        try {
            changes.send(readings.toList())
            var previous = observed.receive()
            assertEquals(63, previous.sumOf { it.snapshot!!.windows.size })
            var conversions = 0
            for (i in ids.indices) {
                readings[i] = readings[i].copy(fetchedAt = 2)
                changes.send(readings.map { it.copy() })
                val next = observed.receive()
                conversions += ids.indices.count { previous[it] !== next[it] }
                assertEquals(2L, next[i].snapshot!!.fetchedAt)
                previous = next
            }
            assertEquals(21, conversions)
            assertEquals(ids, previous.map { it.account.localId })
            assertTrue(previous.all { it.snapshot!!.fetchedAt == 2L })
        } finally {
            job.cancelAndJoin()
        }
    }

    private fun repository(snapshots: UsageSnapshotDao = db.usageSnapshotDao()) = UsageRepository(
        db.accountDao(), snapshots, transactions = RoomTransactionRunner(db), nowMs = { now },
    )

    private suspend fun login(externalId: String = "a") = repository().upsertFromLogin(
        ProviderId.CODEX, externalId, null, null, null, emptyMap(),
    ).localId

    @Serializable
    private data class Table(val description: String, val samples: List<Sample>, val steps: List<Step>)

    @Serializable
    private data class Sample(val id: String, val atMs: Long, val resetMs: Long?, val used: Double)

    @Serializable
    private data class Window(val id: String, val resetMs: Long?, val used: Double?, val measured: Boolean) {
        fun window() = UsageWindow(id, id, WindowCategory.OTHER, used, null, resetMs, false, measured = measured)
    }

    @Serializable
    private data class Step(
        val name: String,
        val operation: String,
        val atMs: Long,
        val windows: List<Window>,
        val retryAfterMs: Long?,
        val measurementMs: Long?,
        val cooldownMs: Long?,
        val keep: List<Int>,
    )

    @Test fun `committed samples, attempts and cooldowns survive reopening Room`() = runBlocking {
        val table = SharedVectors.parse(SharedVectors.file("usage-history-storage.json").readText(), Table.serializer())
        assertTrue(table.steps.isNotEmpty())
        val id = login()
        for (step in table.steps) {
            now = step.atMs
            val deadline = step.retryAfterMs?.let { RateLimitCooldown.deadline(now, it) }
            if (step.operation == "failure") {
                repository().saveFailure(id, "Offline", now, backgroundNotBefore = deadline)
            } else {
                val status = if (step.operation == "login") {
                    assertEquals(id, login())
                    SnapshotStatus.OK
                } else SnapshotStatus.valueOf(step.operation.uppercase())
                repository().saveSnapshot(UsageSnapshot(id, now, status, step.windows.map(Window::window)), deadline)
            }
            db.close()
            db = UsageLimitsDatabase.build(context)
            val repo = repository()
            val usage = repo.accountUsageOnce().single()
            assertEquals(step.name, step.measurementMs, usage.measurementAt)
            assertEquals(step.name, step.measurementMs, usage.account.lastSuccessfulSync)
            assertEquals(step.name, step.atMs, usage.snapshot?.lastAttemptAt)
            assertEquals(step.name, step.cooldownMs, usage.backgroundNotBefore)
            val expected = step.keep.map { index ->
                val sample = table.samples[index]
                UsageSample(sample.id, sample.atMs, sample.resetMs, sample.used)
            }
            assertEquals(step.name, expected, repo.history(id))
            // A filtered read alone cannot tell whether old rows were actually removed.
            assertEquals(step.name, expected, db.usageSnapshotDao().history(id, Long.MIN_VALUE, Long.MAX_VALUE))
        }
    }

    @Test fun `Room prunes the oldest windows first and only within one account`() = runBlocking {
        val id = login()
        val other = login("other")
        val dao = db.usageSnapshotDao()
        fun sample(account: String, at: Long, window: String) = UsageSampleEntity(account, at, window, null, 50.0)
        dao.upsertSamples(listOf(
            sample(id, 1, "old"), sample(id, 2, "b"), sample(id, 2, "a"), sample(id, 3, "a"),
            sample(id, 4, "future"), sample(other, 1, "old"),
        ))
        dao.pruneSamples(id, cutoff = 2, now = 3, maxSamples = 2)
        assertEquals(listOf(UsageSample("b", 2, null, 50.0), UsageSample("a", 3, null, 50.0)), dao.history(id, 0, 4))
        assertEquals(listOf(UsageSample("old", 1, null, 50.0)), dao.history(other, 0, 4))
    }

    private fun reading(id: String, at: Long) = UsageSnapshot(
        id, at, SnapshotStatus.OK, listOf(UsageWindow("a", "A", WindowCategory.OTHER, 30.0, null, null, false)),
    )

    @Test fun `history ages without another sync and cannot cross a disconnect`() = runBlocking {
        val repo = repository()
        val id = login()
        val other = login("other")
        repo.saveSnapshot(reading(id, now), backgroundNotBefore = 900_000L)
        repo.saveSnapshot(reading(other, now))
        assertEquals(id, login())
        val original = listOf(UsageSample("a", now, null, 30.0))
        assertEquals(original, repo.history(id))
        assertEquals(900_000L, repo.backgroundNotBefore(id))
        now = UsageTrends.RETENTION_MS + 1
        assertTrue(repo.history(id).isEmpty())
        now = 0
        repo.deleteAccount(id)
        val replacement = login()
        assertNotEquals(id, replacement)
        repo.saveSnapshot(reading(id, now))
        assertTrue(repo.history(id).isEmpty())
        assertTrue(repo.history(replacement).isEmpty())
        assertNull(repo.backgroundNotBefore(replacement))
        assertEquals(original, repo.history(other))
    }

    @Test fun `a rejected sample rolls back the snapshot, success time and cooldown`() = runBlocking {
        val id = login()
        val repo = repository()
        repo.saveSnapshot(reading(id, now), backgroundNotBefore = 900_000L)
        val before = repo.accountUsageOnce()
        val samples = repo.history(id)
        val failing = object : UsageSnapshotDao by db.usageSnapshotDao() {
            override suspend fun upsertSamples(samples: List<UsageSampleEntity>) {
                db.usageSnapshotDao().upsertSamples(samples)
                error("sample commit refused")
            }
        }
        now = 1000
        try {
            repository(failing).saveSnapshot(reading(id, now))
            fail("the write must fail")
        } catch (expected: IllegalStateException) {
            assertEquals("sample commit refused", expected.message)
        }
        assertEquals(before, repo.accountUsageOnce())
        assertEquals(samples, repo.history(id))
    }
}
