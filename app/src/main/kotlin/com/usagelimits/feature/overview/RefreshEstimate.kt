package com.usagelimits.feature.overview

import com.usagelimits.core.settings.AppSettings
import com.usagelimits.core.sync.RateLimitCooldown

/** An interval estimate, not a WorkManager run time. Opening the app or a widget reset can trigger an earlier pass. */
internal class RefreshEstimate(lastAttemptAt: Long?, intervalMinutes: Int, notBefore: Long?, nowMs: Long) {
    val cooldownUntil = notBefore?.takeIf { RateLimitCooldown.shouldSkip(true, { nowMs }) { it } }
    val nextAt: Long?

    init {
        val interval = intervalMinutes.coerceAtLeast(AppSettings.MIN_SYNC_INTERVAL_MINUTES) * 60_000L
        val target = lastAttemptAt?.plus(interval) ?: nowMs
        nextAt = maxOf(target, cooldownUntil ?: nowMs).takeIf { it > nowMs }
    }
}
