package com.usagelimits.widget

import com.usagelimits.core.database.AccountUsage
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SharedVectors
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.model.UsageScope
import com.usagelimits.core.model.UsageSnapshot
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WidgetScope
import com.usagelimits.core.model.WindowCategory
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The Most Critical widget order, proven against the vector file the Swift suite reads too.
 *
 * Expected lists were written by hand from the rule in the file's description; the loader is
 * strict, as in `OverviewOrderVectorsTest`.
 */
class MostCriticalOrderVectorsTest {

    @Serializable
    private data class VectorFile(val description: String, val schema: String, val vectors: List<Vector>)

    @Serializable
    private data class Vector(val name: String, val now: Long, val accounts: List<Account>, val expected: List<String>)

    @Serializable
    private data class Account(val id: String, val createdAt: Long, val reading: Reading) {
        fun toUsage() = AccountUsage(
            ProviderAccount(
                localId = id, provider = ProviderId.CODEX, externalAccountId = "ext-$id", email = null,
                displayName = id, plan = null, credentialReference = "codex_$id", createdAt = createdAt,
                lastSuccessfulSync = reading.fetchedAt,
            ),
            UsageSnapshot(
                accountId = id, fetchedAt = reading.fetchedAt, status = reading.status.model,
                windows = reading.windows.map(Window::toUsageWindow),
            ),
        )
    }

    @Serializable
    private data class Reading(val fetchedAt: Long, val status: Status, val windows: List<Window>)

    @Serializable
    private data class Window(
        val id: String,
        val scope: Scope,
        val remainingPercent: Double?,
        val exhausted: Boolean,
        val resetAt: Long?,
    ) {
        fun toUsageWindow() = UsageWindow(
            id = id, label = id, category = WindowCategory.OTHER,
            usedPercent = remainingPercent?.let { 100.0 - it }, periodSeconds = null,
            resetAt = resetAt, exhausted = exhausted, scope = scope.model,
        )
    }

    @Serializable
    private enum class Status(val model: SnapshotStatus) {
        @SerialName("ok") OK(SnapshotStatus.OK),
        @SerialName("partial") PARTIAL(SnapshotStatus.PARTIAL),
        @SerialName("failed") FAILED(SnapshotStatus.FAILED),
    }

    @Serializable
    private enum class Scope(val model: UsageScope) {
        @SerialName("global") GLOBAL(UsageScope.GLOBAL),
        @SerialName("model") MODEL(UsageScope.MODEL),
        @SerialName("unknown") UNKNOWN(UsageScope.UNKNOWN),
    }

    private fun parse(text: String): List<Vector> {
        val vectors = SharedVectors.parse(text, VectorFile.serializer()).vectors
        require(vectors.isNotEmpty()) { "the most critical order vector file holds no vectors" }
        return vectors
    }

    private val file = SharedVectors.file("most-critical-order.json")

    @Test
    fun `the Most Critical widget shows every vector in the expected order`() {
        for (vector in parse(file.readText())) {
            val accounts = vector.accounts.map(Account::toUsage)
            val shown = WidgetDataBuilder.build(accounts, vector.now, WidgetScope.MOST_CRITICAL, null, null, accountsManuallyOrdered = false)
            assertEquals(vector.name, vector.expected, shown.accounts.map { it.accountId })
        }
    }

    @Test
    fun `the vector file covers every case the rule names`() {
        // A floor, not a count kept in step with the file: a truncated file cannot pass.
        assertTrue(parse(file.readText()).size >= 4)
    }

    @Test
    fun `a renamed key fails the suite instead of skipping the vector`() {
        val renamed = """
            {"description": "", "schema": "", "vectors": [{"name": "x", "now": 0, "expected": ["a"],
              "accounts": [{"id": "a", "createdAt": 0, "addedAt": 0,
                "reading": {"fetchedAt": 0, "status": "ok", "windows": []}}]}]}
        """.trimIndent()
        assertThrows(SerializationException::class.java) { parse(renamed) }
    }

    @Test
    fun `an empty vector list fails the suite`() {
        assertThrows(IllegalArgumentException::class.java) {
            parse("""{"description": "", "schema": "", "vectors": []}""")
        }
    }
}
