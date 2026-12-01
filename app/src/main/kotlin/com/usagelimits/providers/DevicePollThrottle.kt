package com.usagelimits.providers

/** What a device poll does after HTTP 429: the interval from now on, and the one wait before the next poll. */
internal data class ThrottledWait(val intervalMs: Long, val waitMs: Long)

/**
 * The wait after a device token endpoint answers 429, with [remainingMs] left of the code's
 * lifetime.
 *
 * RFC 8628 has no status for a 429; it asks what `slow_down` asks, so the code stays valid and
 * the poll goes on. A Retry-After is honoured, never below the poll interval. Without one, the
 * interval grows by the five seconds `slow_down` adds, for every later poll too (RFC 8628 §3.5).
 * Either way the wait stops at the code's expiry, and is zero once none is left, so the loop ends
 * as expired instead of showing a waiting sheet for a code that is already unusable. The Kit's
 * `DeviceTokenPoll.throttledWait` follows the same rule;
 * `shared/test-vectors/device-poll-throttle.json` holds both to it.
 */
internal fun throttledWait(retryAfterMs: Long?, intervalMs: Long, remainingMs: Long): ThrottledWait {
    val nextIntervalMs = if (retryAfterMs == null) Math.addExact(intervalMs, THROTTLE_STEP_MS) else intervalMs
    val wantedMs = if (retryAfterMs == null) nextIntervalMs else maxOf(intervalMs, retryAfterMs)
    return ThrottledWait(intervalMs = nextIntervalMs, waitMs = pollWaitMs(wantedMs, remainingMs))
}

/**
 * The wait before the next device poll: [intervalMs], cut to the [remainingMs] left of the
 * code's lifetime and zero once none is left. Every wait of every device poll goes through here
 * (pending, slow_down, a transient failure, a 429), so the sign-in ends as expired at the
 * code's expiry instead of one interval later.
 */
internal fun pollWaitMs(intervalMs: Long, remainingMs: Long): Long = minOf(intervalMs, maxOf(remainingMs, 0L))

private const val THROTTLE_STEP_MS = 5_000L
