package com.usagelimits.core.notifications

import com.usagelimits.core.database.AccountUsage
import com.usagelimits.core.model.CreditAccount
import com.usagelimits.core.model.CreditBalance
import com.usagelimits.core.model.CreditEntry
import com.usagelimits.core.model.CreditProviderId
import com.usagelimits.core.model.CreditSnapshot
import com.usagelimits.core.model.CreditStatus
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SharedVectors
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.model.UsageSnapshot
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WindowCategory
import com.usagelimits.core.settings.AppSettings
import java.time.Instant
import java.time.ZoneId
import java.time.ZoneOffset
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class AlertPolicyTest {
    @Serializable
    private data class Vectors(
        val description: String,
        val usage: List<UsageCase>,
        val staleAfterSeconds: Long,
        val episodes: List<Episode>,
    )

    @Serializable
    private data class UsageCase(
        val name: String,
        val policy: AlertPolicy,
        val now: String,
        val zone: String,
        val muted: Boolean,
        val quiet: Boolean,
        val allowed: Boolean,
    )

    @Serializable
    private data class Episode(val name: String, val steps: List<Step>, val threshold: String? = null)

    @Serializable
    private data class Step(
        val now: Long,
        val balances: List<Balance>,
        val active: Boolean?,
        val alert: Boolean,
        val status: String = "ok",
        val age: Long = 0,
        val policy: AlertPolicy = AlertPolicy(notifyOnLowCredit = true),
    )

    @Serializable
    private data class Balance(
        val amount: String,
        val currency: String = "USD",
        val total: String? = null,
        val label: String? = null,
        val unlimited: Boolean = false,
        val resetsAt: Long? = null,
    ) {
        fun model() = CreditBalance(
            currency, amount.toBigDecimal(), total?.toBigDecimal(),
            label = label, unlimited = unlimited, resetsAt = resetsAt?.times(1_000),
        )
    }

    private fun vectors() = SharedVectors.parse(
        SharedVectors.file("alert-policy.json").readText(), Vectors.serializer(),
    )

    private fun usage(now: Long, used: Double = 85.0) = AccountUsage(
        account = ProviderAccount("a", ProviderId.XAI, "ext", null, "Personal", null, "ref", 0, now),
        snapshot = UsageSnapshot(
            accountId = "a", fetchedAt = now, status = SnapshotStatus.OK, resetCreditCount = 1,
            windows = listOf(UsageWindow("w", "Weekly", WindowCategory.WEEKLY, used, null, null, false)),
        ),
    )

    @Test
    fun `shared local time and override cases govern usage edges and standing findings`() {
        val cases = vectors().usage
        assertTrue(cases.isNotEmpty())
        for (case in cases) {
            val now = Instant.parse(case.now).toEpochMilli()
            val zone = ZoneId.of(case.zone)
            val settings = AppSettings(
                alertPolicy = case.policy, mutedAccountIds = if (case.muted) setOf("a") else emptySet(),
            )
            assertEquals(case.name, case.quiet, case.policy.isQuiet(now, zone))
            val result = NotificationEvaluator.evaluate(listOf(usage(now)), settings, emptyMap(), now, zone = zone)
            assertEquals(case.name, case.allowed, result.events.single().line.isNotEmpty())
            assertEquals(case.name, case.allowed, result.standingFindings.isNotEmpty())
            assertTrue(case.name, result.states.single().lowQuotaActive)
        }
    }

    @Test
    fun `quiet recovery rearms a new usage episode rather than replaying the old one`() {
        val settings = AppSettings(alertPolicy = AlertPolicy(quietHoursEnabled = true))
        val clock = ZoneOffset.UTC
        fun evaluate(now: Long, used: Double, states: Map<String, NotificationEvaluator.AccountState>) =
            NotificationEvaluator.evaluate(listOf(usage(now, used)), settings, states, now, zone = clock)
        val first = evaluate(0, 85.0, emptyMap())
        assertEquals("", first.events.single().line)
        val recovery = evaluate(60_000, 10.0, first.states.associateBy { it.accountId })
        assertFalse(recovery.states.single().lowQuotaActive)
        val next = evaluate(7 * 3_600_000L, 85.0, recovery.states.associateBy { it.accountId })
        assertTrue(next.events.single().line.isNotEmpty())
        assertFalse(first.events.single().key == next.events.single().key)
    }

    @Test
    fun `shared prepaid episodes alert only on fresh unsuppressed crossings`() {
        val vectors = vectors()
        assertTrue(vectors.episodes.isNotEmpty())
        for (episode in vectors.episodes) {
            assertTrue(episode.name, episode.steps.isNotEmpty())
            val account = CreditAccount(
                "a", CreditProviderId.XAI, "Personal", "ref",
                attributes = episode.threshold?.let { mapOf(CreditAccount.LOW_THRESHOLD_KEY to it) }.orEmpty(),
            )
            var states = emptyMap<String, CreditAlertState>()
            for ((index, step) in episode.steps.withIndex()) {
                val snapshot = if (step.status == "missing") null else CreditSnapshot(
                    account.id, step.balances.map { it.model() }, (step.now - step.age) * 1_000,
                    status = CreditStatus.valueOf(step.status.uppercase()),
                )
                val result = CreditAlertEvaluator.evaluate(
                    listOf(CreditEntry(account, snapshot)), step.policy, states, step.now * 1_000,
                    vectors.staleAfterSeconds * 1_000, ZoneOffset.UTC,
                )
                val context = "${episode.name}, step ${index + 1}"
                assertEquals(context, step.active, result.states[account.id]?.active)
                assertEquals(context, if (step.alert) listOf(account.id) else emptyList(), result.alerts.map { it.id })
                states = result.states
            }
        }
    }

    @Test
    fun `removing one account drops only its prepaid episode`() {
        val policy = AlertPolicy(notifyOnLowCredit = true)
        fun entry(id: String) = CreditEntry(
            CreditAccount(id, CreditProviderId.XAI, "Personal", "ref"),
            CreditSnapshot(id, listOf(CreditBalance("USD", 1.toBigDecimal())), 100),
        )
        val accounts = listOf(entry("a"), entry("b"))
        val first = CreditAlertEvaluator.evaluate(accounts, policy, emptyMap(), 100, 1_000)
        val removed = CreditAlertEvaluator.evaluate(accounts.drop(1), policy, first.states, 101, 1_000)
        val added = CreditAlertEvaluator.evaluate(accounts, policy, removed.states, 102, 1_000)
        assertEquals(listOf("a"), added.alerts.map { it.id })
    }

    @Test
    fun `decoding rejects invalid minutes rather than applying a broken schedule`() {
        for (text in listOf("""{"quietStartMinute":-1}""", """{"quietEndMinute":1440}""")) {
            assertThrows(IllegalArgumentException::class.java) { Json.decodeFromString(AlertPolicy.serializer(), text) }
        }
    }
}
