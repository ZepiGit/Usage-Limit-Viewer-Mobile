package com.usagelimits.core.database

import com.usagelimits.core.model.UsageSample
import com.usagelimits.core.model.UsageTrends

/** Lets the sync fixtures keep their specific snapshot behaviour without needing Room. */
internal abstract class SnapshotDaoWithHistory : UsageSnapshotDao {
    private val byAccount = mutableMapOf<String, MutableList<UsageSample>>()

    override suspend fun history(accountId: String, cutoff: Long, now: Long): List<UsageSample> =
        byAccount[accountId].orEmpty().filter { it.fetchedAt in cutoff..now }

    override suspend fun upsertSamples(samples: List<UsageSampleEntity>) {
        for (sample in samples) {
            byAccount.getOrPut(sample.accountId) { mutableListOf() } +=
                UsageSample(sample.windowId, sample.fetchedAt, sample.resetAt, sample.usedPercent)
        }
    }

    override suspend fun pruneSamples(accountId: String, cutoff: Long, now: Long, maxSamples: Int) {
        val samples = byAccount[accountId] ?: return
        byAccount[accountId] = UsageTrends.retained(samples, now).toMutableList()
    }
}
