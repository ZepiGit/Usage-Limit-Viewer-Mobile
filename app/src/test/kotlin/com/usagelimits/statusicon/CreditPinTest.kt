package com.usagelimits.statusicon

import com.usagelimits.core.model.CreditAccount
import com.usagelimits.core.model.CreditBalance
import com.usagelimits.core.model.CreditEntry
import com.usagelimits.core.model.CreditPin
import com.usagelimits.core.model.CreditProviderId
import com.usagelimits.core.model.CreditSnapshot
import com.usagelimits.core.model.CreditStatus
import com.usagelimits.core.model.SharedVectors
import com.usagelimits.core.model.pinnedAccountIds
import kotlinx.serialization.Serializable
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class CreditPinTest {
    @Serializable
    private data class VectorFile(val description: String, val vectors: List<Vector>)

    @Serializable
    private data class Vector(
        val name: String,
        val nowMs: Long,
        val staleAfterMs: Long,
        val fetchedAt: Long?,
        val resetsAt: Long?,
        val amount: String?,
        val label: String?,
        val unlimited: Boolean,
        val failed: Boolean,
        val expected: String,
    )

    @Test fun `pinned credit states match the shared lock screen vectors`() {
        val vectors = SharedVectors.parse(SharedVectors.file("credit-pin-status.json").readText(), VectorFile.serializer()).vectors
        assertTrue(vectors.isNotEmpty())
        val account = CreditAccount("a", CreditProviderId.OPENROUTER, "Studio", "ref")
        for (vector in vectors) {
            val snapshot = vector.fetchedAt?.let { fetched ->
                val balance = vector.amount?.let {
                    CreditBalance("USD", it.toBigDecimal(), label = vector.label, unlimited = vector.unlimited, resetsAt = vector.resetsAt)
                }
                CreditSnapshot(account.id, listOfNotNull(balance), fetched,
                    status = if (vector.failed) CreditStatus.FAILED else CreditStatus.OK)
            }
            val pin = CreditPin(CreditEntry(account, snapshot), vector.nowMs, vector.staleAfterMs)
            assertEquals(vector.name, vector.expected, pin.status.name.lowercase())
        }
    }

    @Test fun `only existing scoped credit ids fill slots left after pinned usage accounts`() {
        val stored = listOf("credit:missing", "credit:c", "a", "credit:b", "credit:b", "credit:a", "b")
        assertEquals(listOf("a", "credit:a", "credit:b"), pinnedAccountIds(
            enabled = true, pinned = stored, usageAccountIds = listOf("a"), creditAccountIds = listOf("a", "b", "c"),
        ))
        assertEquals(emptyList<String>(), pinnedAccountIds(false, stored, listOf("a"), listOf("a", "b", "c")))
        assertEquals(emptyList<String>(), pinnedAccountIds(true, listOf("b"), emptyList(), listOf("b")))
    }
}
