package com.usagelimits.feature.overview

import com.usagelimits.core.database.AccountUsage
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SharedVectors
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.model.UsageSnapshot
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WindowCategory
import kotlinx.serialization.Serializable
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class RefreshEstimateTest {
    @Serializable
    private data class File(
        val description: String,
        val readingRule: String,
        val readingNow: Long,
        val readingMinutes: Int,
        val readings: List<Reading>,
        val vectors: List<Vector>,
    )

    @Serializable
    private data class Reading(
        val name: String,
        val status: String,
        val lastSuccessfulSync: Long?,
        val fetchedAt: Long,
        val lastAttemptAt: Long,
        val hasWindow: Boolean,
        val resetCreditCount: Int?,
        val measurement: Long?,
        val next: Long,
    )

    @Test
    fun `failed attempts advance the estimate without inventing measurements`() {
        val text = SharedVectors.file("refresh-estimate.json").readText()
        val file = SharedVectors.parse(text, File.serializer())
        assertTrue(file.readings.isNotEmpty())
        val window = UsageWindow("week", "Week", WindowCategory.WEEKLY, 40.0, null, null, false)
        for (reading in file.readings) {
            val account = ProviderAccount(
                localId = "a", provider = ProviderId.CODEX, externalAccountId = "a", email = null,
                displayName = null, plan = null, credentialReference = "ref", createdAt = 0,
                lastSuccessfulSync = reading.lastSuccessfulSync?.times(1_000),
            )
            val snapshot = UsageSnapshot(
                accountId = account.localId, fetchedAt = reading.fetchedAt * 1_000,
                status = SnapshotStatus.valueOf(reading.status.uppercase()),
                windows = if (reading.hasWindow) listOf(window) else emptyList(),
                resetCreditCount = reading.resetCreditCount, lastAttemptAt = reading.lastAttemptAt * 1_000,
            )
            val usage = AccountUsage(account, snapshot)
            assertEquals(reading.name, reading.measurement?.times(1_000), usage.measurementAt)
            val estimate = RefreshEstimate(
                usage.snapshot?.lastAttemptAt, file.readingMinutes, usage.backgroundNotBefore, file.readingNow * 1_000,
            )
            assertEquals(reading.name, reading.next * 1_000, estimate.nextAt)
        }
    }

    @Serializable
    private data class Vector(
        val name: String,
        val now: Long,
        val attempt: Long?,
        val minutes: Int,
        val deadline: Long?,
        val next: Long?,
        val cooldown: Long?,
    )

    @Test
    fun `interval estimates respect the automatic cooldown and stop showing passed times`() {
        val text = SharedVectors.file("refresh-estimate.json").readText()
        val vectors = SharedVectors.parse(text, File.serializer()).vectors
        assertTrue(vectors.isNotEmpty())
        for (vector in vectors) {
            val estimate = RefreshEstimate(
                vector.attempt?.times(1_000), vector.minutes, vector.deadline?.times(1_000), vector.now * 1_000,
            )
            assertEquals(vector.name, vector.next?.times(1_000), estimate.nextAt)
            assertEquals(vector.name, vector.cooldown?.times(1_000), estimate.cooldownUntil)
        }
    }
}
