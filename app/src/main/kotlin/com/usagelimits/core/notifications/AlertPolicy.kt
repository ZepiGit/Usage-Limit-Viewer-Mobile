package com.usagelimits.core.notifications

import com.usagelimits.core.model.CreditEntry
import com.usagelimits.core.model.CreditSeverity
import com.usagelimits.core.model.CreditStatus
import com.usagelimits.core.model.Severity
import java.time.Instant
import java.time.ZoneId
import kotlinx.serialization.Serializable

/** Usage uses the stored IDs; prepaid accounts and providers use `credit:` followed by the ID. */
@Serializable
data class AlertPolicy(
    val quietHoursEnabled: Boolean = false,
    val quietStartMinute: Int = 22 * 60,
    val quietEndMinute: Int = 7 * 60,
    val notifyOnLowCredit: Boolean = false,
    val providerOverrides: Map<String, Boolean> = emptyMap(),
    val accountOverrides: Map<String, Boolean> = emptyMap(),
) {
    init {
        require(quietStartMinute in 0..1439 && quietEndMinute in 0..1439)
    }

    /** Wall-clock minutes, not elapsed time since midnight: a DST transition changes the latter. */
    fun isQuiet(nowMs: Long, zone: ZoneId = ZoneId.systemDefault()): Boolean {
        if (!quietHoursEnabled || quietStartMinute == quietEndMinute) return false
        val local = Instant.ofEpochMilli(nowMs).atZone(zone)
        val minute = local.hour * 60 + local.minute
        return if (quietStartMinute < quietEndMinute) minute in quietStartMinute until quietEndMinute
        else minute >= quietStartMinute || minute < quietEndMinute
    }

    internal fun allows(provider: String, account: String): Boolean =
        accountOverrides[account] ?: providerOverrides[provider] ?: true
}

@Serializable
data class CreditAlertState(val active: Boolean, val fetchedAt: Long, val accountCreatedAt: Long? = null)

object CreditAlertEvaluator {
    data class Outcome(val states: Map<String, CreditAlertState>, val alerts: List<CreditEntry>)

    /**
     * [entries] is the complete, successfully read register. Omitting a deleted account forgets
     * its episode. A missing measurement, unlike a missing account, keeps its previous state.
     * Balance labels can include running totals, so the episode belongs to the account, not a row.
     */
    fun evaluate(
        entries: List<CreditEntry>,
        policy: AlertPolicy,
        states: Map<String, CreditAlertState>,
        nowMs: Long,
        staleAfterMs: Long,
        zone: ZoneId = ZoneId.systemDefault(),
    ): Outcome {
        val next = mutableMapOf<String, CreditAlertState>()
        val alerts = mutableListOf<CreditEntry>()
        val enabled = policy.notifyOnLowCredit && !policy.isQuiet(nowMs, zone)
        for (entry in entries) {
            val createdAt = entry.account.createdAt
            val previous = (next[entry.id] ?: states[entry.id])?.takeIf {
                // Older ledgers lack the creation stamp. A reading before this account existed
                // belongs to a previous connection of the same key.
                if (it.accountCreatedAt == null) it.fetchedAt >= createdAt else it.accountCreatedAt == createdAt
            }
            if (previous != null) next[entry.id] = previous
            val snapshot = entry.snapshot ?: continue
            val fetchedAt = snapshot.fetchedAt
            if (snapshot.status != CreditStatus.OK || fetchedAt > nowMs ||
                CreditSeverity.aged(Severity.HEALTHY, fetchedAt, nowMs, staleAfterMs) == Severity.STALE
            ) continue
            // A stamp ahead of the clock predates a clock correction, not the current reading.
            if (previous != null && previous.fetchedAt <= nowMs && fetchedAt <= previous.fetchedAt) continue

            var measured = false
            val low = snapshot.balances.any { balance ->
                val reset = balance.resetsAt
                if (balance.unlimited || balance.label == "Unavailable" ||
                    (reset != null && reset > fetchedAt && reset <= nowMs)
                ) return@any false
                measured = true
                balance.amount < entry.account.lowThreshold(balance.currency)
            }
            if (!measured) continue
            // A suppressed crossing still starts its episode; enabling alerts must not replay it.
            next[entry.id] = CreditAlertState(low, fetchedAt, createdAt)
            if (low && previous?.active != true && enabled &&
                policy.allows("credit:${entry.account.provider.id}", "credit:${entry.id}")
            ) alerts += entry
        }
        return Outcome(next, alerts)
    }
}
