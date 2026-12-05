package com.usagelimits.core.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Age has to be part of the severity verdict.
 *
 * Without it, a snapshot that stopped refreshing keeps whatever pill it had when it last
 * succeeded, so day-old numbers still read "Healthy" — the exact failure this app exists to
 * prevent.
 */
class StalenessTest {

    private val fetchedAt = 1_757_000_000_000L

    private fun snapshot(usedPercent: Double) = UsageSnapshot(
        accountId = "acct",
        fetchedAt = fetchedAt,
        status = SnapshotStatus.OK,
        windows = listOf(
            UsageWindow(
                id = "w",
                label = "5h limit",
                category = WindowCategory.FIVE_HOUR,
                usedPercent = usedPercent,
                periodSeconds = 18_000,
                resetAt = null,
                exhausted = false,
            ),
        ),
    )

    @Test
    fun `fresh healthy snapshot stays healthy`() {
        val snapshot = snapshot(usedPercent = 10.0)
        assertEquals(Severity.HEALTHY, snapshot.severityAt(fetchedAt + 60_000))
        assertFalse(snapshot.isStaleAt(fetchedAt + 60_000))
    }

    @Test
    fun `healthy snapshot becomes stale once past the threshold`() {
        val snapshot = snapshot(usedPercent = 10.0)
        val past = fetchedAt + Severity.STALE_AFTER_MS
        assertEquals(Severity.STALE, snapshot.severityAt(past))
        assertTrue(snapshot.isStaleAt(past))
    }

    @Test
    fun `a day old snapshot never reports healthy`() {
        val snapshot = snapshot(usedPercent = 5.0)
        val dayLater = fetchedAt + 24L * 60 * 60 * 1000
        assertEquals(Severity.STALE, snapshot.severityAt(dayLater))
    }

    @Test
    fun `a window whose reset passed since the fetch no longer decides the verdict`() {
        // Exhausted at the fetch, reset since: "Out" would present the spent window as current.
        val spent = UsageWindow("5h", "5h limit", WindowCategory.FIVE_HOUR, 100.0, 18_000,
            resetAt = fetchedAt + 60_000, exhausted = true)
        val weekly = UsageWindow("wk", "Weekly", WindowCategory.WEEKLY, 30.0, 604_800,
            resetAt = fetchedAt + 86_400_000, exhausted = false)
        val snapshot = UsageSnapshot("acct", fetchedAt, SnapshotStatus.OK, listOf(spent, weekly))

        assertEquals(Severity.EXHAUSTED, snapshot.severityAt(fetchedAt + 30_000))
        assertEquals(Severity.HEALTHY, snapshot.severityAt(fetchedAt + 120_000))
        // Nothing left that has not reset: unknown until a fetch, never the old verdict.
        assertEquals(Severity.UNKNOWN,
            snapshot.copy(windows = listOf(spent)).severityAt(fetchedAt + 120_000))
    }

    @Test
    fun `error outranks staleness`() {
        // A failed refresh is more actionable than "possibly old", so it is not masked.
        val failed = UsageSnapshot(
            accountId = "acct",
            fetchedAt = fetchedAt,
            status = SnapshotStatus.FAILED,
            windows = emptyList(),
            errorMessage = "boom",
        )
        assertEquals(Severity.ERROR, failed.severityAt(fetchedAt + 10L * 24 * 60 * 60 * 1000))
    }

    @Test
    fun `provider reported credit count wins over the row count`() {
        // The list can be truncated or filtered while the count stays exact; gating the redeem
        // button on the rows would hide it from someone who actually holds credits.
        val snapshot = UsageSnapshot(
            accountId = "acct",
            fetchedAt = fetchedAt,
            status = SnapshotStatus.OK,
            windows = emptyList(),
            resetCredits = emptyList(),
            resetCreditCount = 2,
        )
        assertEquals(2, snapshot.spendableResetCreditsAt(fetchedAt))
    }

    @Test
    fun `credit count falls back to the row count when absent`() {
        val snapshot = UsageSnapshot(
            accountId = "acct",
            fetchedAt = fetchedAt,
            status = SnapshotStatus.OK,
            windows = emptyList(),
            resetCredits = listOf(ResetCredit("a", null, null, "available")),
            resetCreditCount = null,
        )
        assertEquals(1, snapshot.spendableResetCreditsAt(fetchedAt))
    }

    @Test
    fun `the stale threshold follows the sync interval`() {
        // The bug this exists for: the app offers a three-hour sync interval, and against a
        // fixed one-hour threshold every snapshot was older than an hour by the time the next
        // one arrived. Every account read STALE permanently — greyed out and ranked as "cannot
        // tell you" no matter how healthy it actually was.
        assertEquals(6 * 60 * 60_000L, Severity.staleAfterMs(180))
        assertEquals(2 * 60 * 60_000L, Severity.staleAfterMs(60))
    }

    @Test
    fun `a short interval still gets a fair chance to refresh`() {
        // Two fifteen-minute periods is half an hour, and Doze routinely defers background
        // work by more than that on a phone in a pocket. The floor keeps a perfectly healthy
        // account from being marked stale for a refresh the platform simply delayed.
        assertEquals(45 * 60_000L, Severity.staleAfterMs(15))
        assertEquals(45 * 60_000L, Severity.staleAfterMs(20))
    }

    @Test
    fun `an account is not stale within the interval it was given`() {
        val snapshot = UsageSnapshot(
            accountId = "acct",
            fetchedAt = fetchedAt,
            status = SnapshotStatus.OK,
            windows = listOf(
                UsageWindow(
                    id = "w",
                    label = "5h limit",
                    category = WindowCategory.FIVE_HOUR,
                    usedPercent = 10.0,
                    periodSeconds = 18_000,
                    resetAt = null,
                    exhausted = false,
                ),
            ),
        )

        // Two and a half hours old, on a three-hour interval: one refresh has not even come
        // due yet, so the numbers are exactly as fresh as the user asked for.
        val twoAndAHalfHoursLater = fetchedAt + 150 * 60_000L
        assertEquals(
            Severity.HEALTHY,
            snapshot.severityAt(twoAndAHalfHoursLater, Severity.staleAfterMs(180)),
        )
        // The default one-hour threshold treats this same age as stale.
        assertEquals(Severity.STALE, snapshot.severityAt(twoAndAHalfHoursLater))
    }

    @Test
    fun `credits that do not apply to the current limit are held but not spendable`() {
        // Production reports available_count and applicable_available_count side by side. A
        // user holding two credits that apply to nothing must still be told they hold two —
        // and must not be offered a button the provider would refuse.
        val snapshot = UsageSnapshot(
            accountId = "acct",
            fetchedAt = fetchedAt,
            status = SnapshotStatus.OK,
            windows = emptyList(),
            resetCredits = emptyList(),
            resetCreditCount = 2,
            applicableResetCreditCount = 0,
        )
        assertEquals(2, snapshot.heldResetCredits)
        assertEquals(0, snapshot.spendableResetCreditsAt(fetchedAt))
    }

    @Test
    fun `an unstated applicable count leaves the held count spendable`() {
        // Most providers never report the distinction, so absent must mean
        // "no distinction drawn", not "nothing can be spent".
        val snapshot = UsageSnapshot(
            accountId = "acct",
            fetchedAt = fetchedAt,
            status = SnapshotStatus.OK,
            windows = emptyList(),
            resetCredits = emptyList(),
            resetCreditCount = 2,
            applicableResetCreditCount = null,
        )
        assertEquals(2, snapshot.spendableResetCreditsAt(fetchedAt))
    }
}
