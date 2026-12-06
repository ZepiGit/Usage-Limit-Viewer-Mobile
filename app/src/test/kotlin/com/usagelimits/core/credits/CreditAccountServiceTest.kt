package com.usagelimits.core.credits

import com.usagelimits.core.database.CreditRepository
import com.usagelimits.core.model.CreditAccount
import com.usagelimits.core.model.CreditBalance
import com.usagelimits.core.model.CreditSnapshot
import com.usagelimits.core.model.CreditProviderId
import com.usagelimits.core.model.ProviderRegion
import com.usagelimits.core.model.SharedVectors
import com.usagelimits.providers.credits.CreditError
import com.usagelimits.providers.credits.CreditRegistry
import com.usagelimits.providers.RecordedRequest
import com.usagelimits.providers.scriptedHttp
import com.usagelimits.core.auth.CredentialStore
import com.usagelimits.core.auth.OAuthCredentials
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import kotlinx.serialization.Serializable
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.math.BigDecimal

/** Adding proves the key first, keeps it in the credential store only, and removing deletes it. */
class CreditAccountServiceTest {

    @Serializable
    private data class ReaddVectorFile(val description: String, val schema: String, val cases: List<ReaddVector>)

    @Serializable
    private data class ReaddVector(
        val name: String,
        val provider: String,
        val key: String,
        val teamId: String,
        val initialLabel: String,
        val initialThreshold: String,
        val readdLabel: String,
        val readdThreshold: String?,
        val expectedLabel: String,
        val expectedThreshold: String,
    )

    private val now = 1_757_000_000_000L
    private val dao = FakeCreditDao()
    private val repository = CreditRepository(dao)
    private val store = MemoryCredentialStore()

    private fun service(vararg replies: Pair<Int, String>, seen: MutableList<RecordedRequest> = mutableListOf()) =
        CreditAccountService(repository, store, CreditRegistry(scriptedHttp(*replies, seen = seen))) { now }

    @Test fun `adding stores the key in the credential store under the account reference only`() = runBlocking {
        val added = service(200 to """{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"8.00"}]}""")
            .add(CreditProviderId.DEEPSEEK, "  ds-secret  ", label = " Work ")

        assertEquals("Work", added.label)
        assertTrue(added.id.startsWith("credit-deepseek-"))
        assertEquals("credit:${added.id}", added.credentialReference)
        assertEquals("ds-secret", store.items[added.credentialReference]!!.accessToken)
        // The key is in no Room row.
        val rows = dao.accounts.values.toString() + dao.snapshots.values.toString()
        assertFalse(rows.contains("ds-secret"))
        // The first read is stored, so the card is not empty before the first sync.
        assertEquals(0, BigDecimal(8).compareTo(repository.snapshot(added.id)!!.balances[0].amount))
    }

    @Test fun `a rejected key leaves no account and no key`() = runBlocking {
        try {
            service(401 to "{}").add(CreditProviderId.DEEPSEEK, "bad")
            fail("expected a rejection")
        } catch (e: CreditError.Rejected) {
            assertEquals(401, e.status)
        }
        assertTrue(repository.accounts().isEmpty())
        assertTrue(store.items.isEmpty())
    }

    /** Writes the key, then the caller is cancelled (Back) and the next suspension point notices. */
    private class CancelAfterSave(private val inner: MemoryCredentialStore, private val cancel: () -> Unit) :
        CredentialStore by inner {
        override suspend fun save(reference: String, credentials: OAuthCredentials) {
            inner.save(reference, credentials)
            cancel()
            yield()
        }
    }

    @Test fun `cancelling right after the key is saved neither strands the key nor loses the account`() = runBlocking {
        lateinit var job: Job
        val svc = CreditAccountService(
            repository, CancelAfterSave(store) { job.cancel() },
            CreditRegistry(scriptedHttp(200 to """{"data":{"available_balance":3}}""")),
        ) { now }
        job = launch(start = CoroutineStart.LAZY) { svc.add(CreditProviderId.MOONSHOT, "mk") }
        job.join()

        assertTrue(job.isCancelled)
        // Either both exist or neither: never a key that no account names.
        assertEquals(store.items.keys, repository.accounts().map { it.credentialReference }.toSet())
    }

    @Test fun `a blank key is refused before any request`() = runBlocking {
        val seen = mutableListOf<RecordedRequest>()
        try {
            service(200 to "{}", seen = seen).add(CreditProviderId.DEEPSEEK, "   ")
            fail("expected NoKey")
        } catch (_: CreditError.NoKey) {
        }
        assertTrue(seen.isEmpty())
    }

    @Test fun `the same key pasted again updates the same account`() = runBlocking {
        val body = """{"data":{"available_balance":3}}"""
        val first = service(200 to body).add(CreditProviderId.MOONSHOT, "mk", region = ProviderRegion.CN)
        val second = service(200 to body).add(CreditProviderId.MOONSHOT, "mk", label = "Renamed", region = ProviderRegion.CN)
        assertEquals(first.id, second.id)
        assertEquals(1, repository.accounts().size)
        assertEquals("Renamed", repository.accounts().single().label)
        assertEquals("cn", repository.accounts().single().attributes["region"])
        // A different key is a different account.
        val other = service(200 to body).add(CreditProviderId.MOONSHOT, "mk2")
        assertTrue(other.id != first.id)
    }

    @Test fun `readding a key keeps blank fields and replaces typed fields`() = runBlocking {
        val vectors = SharedVectors.parse(
            SharedVectors.file("credit-account-readd.json").readText(),
            ReaddVectorFile.serializer(),
        ).cases
        assertTrue("the shared file has cases", vectors.isNotEmpty())
        for (vector in vectors) {
            val provider = CreditProviderId.entries.single { it.id == vector.provider }
            val first = service(200 to """{"total":{"val":"-1000"}}""").add(
                provider, vector.key, label = vector.initialLabel, teamId = vector.teamId,
                lowThreshold = BigDecimal(vector.initialThreshold),
            )
            val second = service(200 to """{"total":{"val":"-1000"}}""").add(
                provider, vector.key, label = vector.readdLabel, teamId = vector.teamId,
                lowThreshold = vector.readdThreshold?.let(::BigDecimal),
            )
            assertEquals(vector.name, first.id, second.id)
            val stored = repository.account(second.id)!!
            assertEquals(vector.name, vector.expectedLabel, stored.label)
            assertEquals(vector.name, vector.expectedThreshold, stored.attributes[CreditAccount.LOW_THRESHOLD_KEY])
        }
    }

    @Test fun `one organisation key added for two teams is two accounts and both survive`() = runBlocking {
        val body = """{"total":{"val":"-1000"}}"""
        val a = service(200 to body).add(CreditProviderId.XAI, "mk-org", label = "Team A", teamId = "team-a")
        val b = service(200 to body).add(CreditProviderId.XAI, "mk-org", label = "Team B", teamId = "team-b")

        assertTrue(a.id != b.id)
        assertEquals(mapOf("team-a" to "Team A", "team-b" to "Team B"), repository.accounts().associate { it.teamId to it.label })
        assertEquals("mk-org", store.items[a.credentialReference]!!.accessToken)
        assertEquals("mk-org", store.items[b.credentialReference]!!.accessToken)
        assertNotNull(repository.snapshot(a.id))
        assertNotNull(repository.snapshot(b.id))
    }

    @Test fun `the same key and team pasted again updates the one account`() = runBlocking {
        val body = """{"total":{"val":"-1000"}}"""
        val first = service(200 to body).add(CreditProviderId.XAI, "mk-org", teamId = "team-a")
        val second = service(200 to body).add(CreditProviderId.XAI, "mk-org", label = "Renamed", teamId = " team-a ")

        assertEquals(first.id, second.id)
        assertEquals(listOf("Renamed"), repository.accounts().map { it.label })
    }

    @Test fun `an account filed under the key alone before teams counted is still found`() = runBlocking {
        // The id every Android credit account had before: credit-<provider>-<first 8 bytes of
        // SHA-256("mk-org") in hex>, worked out with sha256sum.
        val legacy = "credit-xai-7679b174f7780b84"
        repository.upsert(
            CreditAccount(
                legacy, CreditProviderId.XAI, "Team A", "credit:$legacy",
                mapOf(CreditAccount.TEAM_ID_KEY to "team-a"), createdAt = 1L,
            ),
        )
        store.save("credit:$legacy", OAuthCredentials("mk-org", null, null, null))
        val body = """{"total":{"val":"-1000"}}"""

        val again = service(200 to body).add(CreditProviderId.XAI, "mk-org", label = "Renamed", teamId = "team-a")
        assertEquals(legacy, again.id)
        assertEquals(1L, again.createdAt)
        assertEquals("Renamed", again.label)

        val other = service(200 to body).add(CreditProviderId.XAI, "mk-org", teamId = "team-b")
        assertTrue(other.id != legacy)
        assertEquals(mapOf(legacy to "team-a", other.id to "team-b"), repository.accounts().associate { it.id to it.teamId })
        assertEquals(setOf("credit:$legacy", other.credentialReference), store.items.keys)
    }

    /** An account from before regions and teams counted, filed under the bare key id with its own read balance. */
    private suspend fun seedOlder(id: String, provider: CreditProviderId, key: String, attributes: Map<String, String>) {
        repository.upsert(
            CreditAccount(id, provider, "Older", "credit:$id", attributes, createdAt = 1L),
            CreditSnapshot(id, listOf(CreditBalance("CNY", BigDecimal("40"))), fetchedAt = 1L),
        )
        store.save("credit:$id", OAuthCredentials(key, null, null, null))
    }

    @Test fun `an older China account under the bare id survives the same key added for international`() = runBlocking {
        // credit-moonshot-<first 8 bytes of SHA-256("ms-key") in hex>, worked out with sha256sum.
        val older = "credit-moonshot-9854d87e646df67a"
        seedOlder(older, CreditProviderId.MOONSHOT, "ms-key", mapOf(CreditAccount.REGION_KEY to "cn"))
        val accountBefore = repository.account(older)
        val snapshotBefore = repository.snapshot(older)

        val added = service(200 to """{"data":{"available_balance":3}}""").add(CreditProviderId.MOONSHOT, "ms-key")

        assertEquals("$older-unscoped", added.id)
        assertEquals("intl", added.attributes[CreditAccount.REGION_KEY])
        assertEquals(listOf(older, added.id), repository.accounts().map { it.id })
        assertEquals(accountBefore, repository.account(older))
        assertEquals(snapshotBefore, repository.snapshot(older))
        assertEquals(setOf("credit:$older", "credit:${added.id}"), store.items.keys)
    }

    @Test fun `an older team account under the bare id survives the same key added without a team`() = runBlocking {
        // credit-vercel-<first 8 bytes of SHA-256("vck-abc") in hex>, worked out with sha256sum.
        val older = "credit-vercel-5617ee4b0b97141e"
        seedOlder(older, CreditProviderId.VERCEL_AI_GATEWAY, "vck-abc", mapOf(CreditAccount.TEAM_ID_KEY to "team/1"))
        val accountBefore = repository.account(older)
        val snapshotBefore = repository.snapshot(older)

        val added = service(200 to """{"balance":"95.50","total_used":"4.50"}""")
            .add(CreditProviderId.VERCEL_AI_GATEWAY, "vck-abc")

        assertEquals("$older-unscoped", added.id)
        assertNull(added.teamId)
        assertEquals(listOf(older, added.id), repository.accounts().map { it.id })
        assertEquals(accountBefore, repository.account(older))
        assertEquals(snapshotBefore, repository.snapshot(older))
    }

    @Test fun `the account that could not take the bare id is found again, also once the older one is gone`() = runBlocking {
        val older = "credit-moonshot-9854d87e646df67a"
        seedOlder(older, CreditProviderId.MOONSHOT, "ms-key", mapOf(CreditAccount.REGION_KEY to "cn"))
        val accountBefore = repository.account(older)
        val body = """{"data":{"available_balance":3}}"""
        val first = service(200 to body).add(CreditProviderId.MOONSHOT, "ms-key")

        val again = service(200 to body).add(CreditProviderId.MOONSHOT, "ms-key", label = "Renamed")
        assertEquals(first.id, again.id)
        assertEquals(listOf(older to "Older", first.id to "Renamed"), repository.accounts().map { it.id to it.label })
        assertEquals(accountBefore, repository.account(older))

        service().remove(older)
        val afterRemoval = service(200 to body).add(CreditProviderId.MOONSHOT, "ms-key", label = "Alone")
        assertEquals(first.id, afterRemoval.id)
        assertEquals(listOf(first.id to "Alone"), repository.accounts().map { it.id to it.label })
    }

    @Test fun `an xai team id is resolved at add time and stored`() = runBlocking {
        val added = service(
            200 to """{"scope":"SCOPE_TEAM","scopeId":"team-9"}""",
            200 to """{"total":{"val":"-1000"}}""",
        ).add(CreditProviderId.XAI, "mk")
        assertEquals("team-9", added.teamId)

        // A typed id wins and skips the validation call.
        val seen = mutableListOf<RecordedRequest>()
        val typed = service(200 to """{"total":{"val":"-1000"}}""", seen = seen)
            .add(CreditProviderId.XAI, "mk2", teamId = " typed ")
        assertEquals("typed", typed.teamId)
        assertEquals(1, seen.size)

        // An organisation key with no typed id fails while the user is on the form.
        try {
            service(200 to """{"scope":"SCOPE_ORGANIZATION","scopeId":"o"}""").add(CreditProviderId.XAI, "mk3")
            fail("expected TeamIdRequired")
        } catch (_: CreditError.TeamIdRequired) {
        }
        assertEquals(2, repository.accounts().size)
    }

    @Test fun `a vercel account without a team id asks no other host and stores none`() = runBlocking {
        val seen = mutableListOf<RecordedRequest>()
        val added = service(200 to """{"balance":"95.50","total_used":"4.50"}""", seen = seen)
            .add(CreditProviderId.VERCEL_AI_GATEWAY, "vck-abc")

        assertNull(added.teamId)
        // The key itself names the team: no validation call, and certainly not one to x.ai.
        assertEquals(listOf("https://ai-gateway.vercel.sh/v1/credits"), seen.map { it.request.url.toString() })
        assertEquals("Bearer vck-abc", seen[0].request.header("Authorization"))
        assertEquals(0, BigDecimal("95.50").compareTo(repository.snapshot(added.id)!!.balances[0].amount))
    }

    @Test fun `a typed vercel team id is stored and sent as a query parameter`() = runBlocking {
        val seen = mutableListOf<RecordedRequest>()
        val added = service(200 to """{"balance":"95.50","total_used":"4.50"}""", seen = seen)
            .add(CreditProviderId.VERCEL_AI_GATEWAY, "vck-abc", teamId = " team/1 ")

        assertEquals("team/1", added.teamId)
        assertEquals(
            listOf("https://ai-gateway.vercel.sh/v1/credits?teamId=team%2F1"),
            seen.map { it.request.url.toString() },
        )
    }

    @Test fun `editing the threshold keeps the balance and removing deletes the key first`() = runBlocking {
        val added = service(200 to """{"credits":{"current_balance":8,"currency":"USD"}}""").add(CreditProviderId.FAL, "fk")
        val svc = service()
        svc.update(added.id, "Fal", BigDecimal(20))
        assertEquals("Fal", repository.account(added.id)!!.label)
        assertEquals(0, BigDecimal(20).compareTo(repository.account(added.id)!!.lowThreshold("USD")))
        assertNotNull(repository.snapshot(added.id))

        svc.remove(added.id)
        assertNull(repository.account(added.id))
        assertNull(store.load(added.credentialReference))
        assertTrue(dao.snapshots.isEmpty())
    }
}
