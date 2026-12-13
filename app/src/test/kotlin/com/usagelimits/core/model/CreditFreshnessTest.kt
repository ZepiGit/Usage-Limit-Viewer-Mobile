package com.usagelimits.core.model

import com.usagelimits.core.credits.FakeCreditDao
import com.usagelimits.core.database.CreditRepository
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.Serializable
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class CreditFreshnessTest {
    @Serializable
    private data class VectorFile(val description: String, val vectors: List<Vector>)

    @Serializable
    private data class Vector(
        val name: String,
        val at: Long?,
        val amount: Int?,
        val limitUntil: Long?,
        val success: Long?,
        val balance: Int?,
        val cooldown: Long?,
    )

    @Test fun `observed and one-shot entries distinguish successful balances from attempts`() = runBlocking {
        val vectors = SharedVectors.parse(SharedVectors.file("credit-freshness.json").readText(), VectorFile.serializer()).vectors
        assertTrue(vectors.isNotEmpty())
        exercise(vectors, failedBalances = null)
        exercise(vectors, failedBalances = emptyList())
    }

    private suspend fun exercise(vectors: List<Vector>, failedBalances: List<CreditBalance>?) {
        val repository = CreditRepository(FakeCreditDao())
        repository.upsert(CreditAccount("a", CreditProviderId.DEEPSEEK, "Work", "credit:a"))
        for (step in vectors) {
            step.at?.let { at ->
                val balances = step.amount?.let { listOf(CreditBalance("USD", it.toBigDecimal())) } ?: failedBalances
                repository.record("a", balances, if (step.amount == null) "failed" else null, at, step.limitUntil)
            }
            val entry = repository.entriesOnce().single()
            assertEquals(step.name, step.at, entry.lastAttemptAt)
            assertEquals(step.name, step.success, entry.lastSuccessfulSync)
            assertEquals(step.name, step.cooldown, entry.backgroundNotBefore)
            assertEquals(step.name, step.balance?.toBigDecimal(), entry.snapshot?.balances?.singleOrNull()?.amount)
            assertEquals(step.name, entry, repository.observeEntries().first().single())
        }
    }
}
