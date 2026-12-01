package com.usagelimits.providers

/** What a device poll does after HTTP 429: the interval from now on, and the one wait before the next poll. */
internal data class ThrottledWait(val intervalMs: Long, val waitMs: Long)

/**
 * The wait after a device token endpoint answers 429, with [remainingMs] left of the code's
 * lifetime.
 *
 * RFC 8628 has no status for a 429; it asks what `slow_down` asks, so the code stays valid and
 * the poll goes on. A Retry-After is honoured, never below the poll interval and never past the
 * code's expiry: an hour-long hint must not keep the sign-in screen waiting on a code that dies
 * in minutes. Without one, the interval grows by the five seconds `slow_down` adds, for every
 * later poll too (RFC 8628 §3.5). The Kit's `DeviceTokenPoll.throttledWait` follows the same
 * rule; `shared/test-vectors/device-poll-throttle.json` holds both to it.
 */
internal fun throttledWait(retryAfterMs: Long?, intervalMs: Long, remainingMs: Long): ThrottledWait {
    if (retryAfterMs == null) {
        val grown = Math.addExact(intervalMs, THROTTLE_STEP_MS)
        return ThrottledWait(intervalMs = grown, waitMs = grown)
    }
    return ThrottledWait(intervalMs = intervalMs, waitMs = maxOf(intervalMs, minOf(retryAfterMs, remainingMs)))
}

private const val THROTTLE_STEP_MS = 5_000L
