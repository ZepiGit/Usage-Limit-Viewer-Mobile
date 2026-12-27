package com.usagelimits.core.sync

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Resources
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import com.usagelimits.R
import com.usagelimits.core.database.AccountUsage
import com.usagelimits.core.database.DirectTransactionRunner
import com.usagelimits.core.database.TransactionRunner
import com.usagelimits.core.database.NotificationDao
import com.usagelimits.core.database.NotificationEventEntity
import com.usagelimits.core.database.NotificationStateEntity
import com.usagelimits.core.model.CreditEntry
import com.usagelimits.core.model.Severity
import com.usagelimits.core.model.creditAccountId
import com.usagelimits.core.model.creditPinId
import com.usagelimits.core.notifications.CreditAlertEvaluator
import com.usagelimits.core.notifications.CreditAlertState
import com.usagelimits.core.notifications.NotificationEvaluator
import com.usagelimits.core.settings.AppSettings
import com.usagelimits.core.settings.SettingsStore
import com.usagelimits.core.settings.settingsCorruptionHandler
import com.usagelimits.navigation.ExternalRequest
import com.usagelimits.ui.text.ResourceNotificationTexts
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.Json

// The Room usage ledger has a foreign key to usage accounts, not to prepaid accounts.
private val Context.creditAlertStore by preferencesDataStore(
    name = "credit_alerts",
    corruptionHandler = settingsCorruptionHandler,
)

/**
 * Turns a completed sync into at most one notification.
 *
 * Two rules keep this from becoming spam. Every finding across every account is folded into a
 * single grouped notification posted to a stable id, so a later sync replaces the previous one
 * instead of stacking. And edge-triggered alerts — crossing a threshold, a reset drawing near,
 * a credit about to lapse or a low balance — are claimed durably before posting, so a limit the
 * user has already been told about stays quiet on the next sync.
 *
 * Claiming before posting is deliberate. A database write cannot commit atomically with
 * `NotificationManager.notify`, so one of two failures has to be chosen: an alert lost to a
 * crash in the gap, or an alert repeated every fifteen minutes. The first is recoverable; the
 * second is what makes people switch notifications off.
 */
class NotificationPublisher(
    private val context: Context,
    private val settingsStore: SettingsStore,
    private val notificationDao: NotificationDao,
    private val now: () -> Long = System::currentTimeMillis,
    /**
     * Serialises the read-evaluate-write below against every other publisher and every delete.
     *
     * Pass-through by default, for tests with a fake DAO and nothing to protect it from. The
     * app wires the Room runner, for two failures that only a transaction closes:
     *
     * Two publishers can run at once — the periodic worker and a pull-to-refresh land in the
     * same window routinely. Each read the state table, evaluated, and wrote back. P1 reads an
     * account mid-episode and pauses; P2 reads the same state, sees a fresh dip, REUSES the
     * episode number P1 is about to end, and its warning key collides with one the ledger has
     * already spent — so the new dip is never announced. P1 then writes its stale state over
     * P2's, rolling `lastProcessedFetchedAt` backwards. Inside one transaction the second
     * publisher reads what the first wrote.
     *
     * And the account list arrives from a read moments earlier; see `existingAccountIds`.
     */
    private val transactions: TransactionRunner = DirectTransactionRunner,
    private val creditStore: DataStore<Preferences> = context.applicationContext.creditAlertStore,
) {

    /**
     * One publication at a time, from its cache read through its post.
     *
     * The transaction orders the claims, but not the posts after it: a publisher resumes from
     * its commit whenever its dispatcher lets it. Unserialised, an older publication that resumes
     * late posts its findings over the newer one's under the single [NOTIFICATION_ID]: the newer
     * alert leaves the shade with its key already spent, so no later sync announces it again,
     * and the older standing fingerprint is the one stored. The cache read is inside the lock
     * for the same reason: a reading taken before it can be older than one a publication ahead
     * of it already posted. Serialised, the newest reading posts last and its fingerprint is
     * kept. The lock wraps the transaction; no transaction stays open across `notify`. A removal of
     * synced accounts takes it with `CliProxyRows.exclusively` held, so nothing may ask for that
     * lock while holding this one.
     */
    private val serial = Mutex()

    /** The original usage-only entry point remains for callers that do not have balances. */
    suspend fun publishFor(readAccounts: suspend () -> List<AccountUsage>) =
        publishFor(readCredits = null, readAccounts = readAccounts)

    /** Read both registers only once this publication's turn has come. */
    suspend fun publishFor(
        readCredits: (suspend () -> List<CreditEntry>)? = null,
        readAccounts: suspend () -> List<AccountUsage>,
    ) = serial.withLock {
        val accounts = readAccounts()
        // A failed read is not an empty register. Pruning against it would re-arm every dip.
        val credits = readCredits?.let { read -> creditOperation("read balances") { read() } }
        publish(accounts, credits)
    }

    /**
     * A captured balance must finish posting before its row disappears. Only remove the account
     * under this lock; pin release and its publication belong to the caller, after unlocking.
     */
    internal suspend fun removeCredit(id: String, remove: suspend (String) -> Unit) {
        serial.withLock {
            remove(id)
            // A failed removal keeps the episode. If cleanup is interrupted, the next claim
            // also checks the creation time so a replacement cannot inherit this account's dip.
            creditOperation("forget balance") {
                creditStore.edit { prefs ->
                    val previous = creditStates(prefs)
                    if (id in previous) prefs[CREDIT_STATES] = json.encodeToString(CREDIT_SERIALIZER, previous - id)
                }
            }
        }
    }

    /**
     * Runs [delete], which says whether it deleted [accountIds], then takes the lines about them out of
     * the notification and forgets them. One step for deliveries: one that is under way ends first, and
     * one in between would no longer read the accounts but still compare with their lines.
     */
    internal suspend fun removeAccounts(accountIds: Set<String>, delete: suspend () -> Boolean): Boolean =
        serial.withLock {
            val deleted = delete()
            if (deleted) {
                try {
                    withdrawRemoved(accountIds)
                } catch (error: Exception) {
                    // The accounts are gone, whatever is still shown about them.
                    Log.w("NotificationPublisher", "Could not withdraw removed accounts", error)
                }
            }
            deleted
        }

    private fun withdrawRemoved(accountIds: Set<String>) {
        withdraw(accountIds)
        val standing = standingLines(standingPrefs.getString(STANDING_LINES, null))
        if (standing.keys.none { it in accountIds }) return
        // The lines of the other accounts stay in the fingerprint, or they would be posted once more.
        val left = standing - accountIds
        standingPrefs.edit()
            .putString(STANDING_FINGERPRINT, fingerprint(left.values.flatten()))
            .putString(STANDING_LINES, json.encodeToString(STANDING_SERIALIZER, left))
            .apply()
    }

    private suspend fun publish(accounts: List<AccountUsage>, credits: List<CreditEntry>?) {
        val settings = settingsStore.settings.first()
        val nowMs = now()
        // Read per run, not held: the language can change between syncs, and a line is composed
        // in whichever one is current when it is posted.
        val texts = ResourceNotificationTexts(context.resources)

        val (outcome, claimed, live) = transactions.inTransaction {
            // Only accounts that still exist, decided INSIDE the transaction, so a delete
            // cannot slip in between the check and the writes it protects.
            val live = notificationDao.existingAccountIds().toHashSet()

            val outcome = NotificationEvaluator.evaluate(
                accounts = accounts.filter { it.account.localId in live },
                settings = settings,
                states = notificationDao.allStates().associate {
                    it.accountId to NotificationEvaluator.AccountState(
                        accountId = it.accountId,
                        lowQuotaEpisode = it.lowQuotaEpisode,
                        lowQuotaActive = it.lowQuotaActive,
                        lastProcessedFetchedAt = it.lastProcessedFetchedAt,
                        windows = decodeWindows(it.windowsJson),
                    )
                },
                nowMs = nowMs,
                texts = texts,
            )

            // Claim first, and advance state, whether or not anything can be posted. Skipping
            // this when permission is missing would replay every threshold the account ever
            // crossed the moment permission was granted.
            val claimed = outcome.events.filter { event ->
                notificationDao.claim(
                    NotificationEventEntity(
                        eventKey = event.key,
                        accountId = event.accountId,
                        consumedAt = nowMs,
                    ),
                ) != -1L
            }

            notificationDao.upsertStates(
                // Carried-over state for an account that no longer exists is dropped here for
                // the same foreign-key reason, rather than written and rejected.
                outcome.states.filter { it.accountId in live }.map {
                    NotificationStateEntity(
                        accountId = it.accountId,
                        lowQuotaEpisode = it.lowQuotaEpisode,
                        lowQuotaActive = it.lowQuotaActive,
                        lastProcessedFetchedAt = it.lastProcessedFetchedAt,
                        windowsJson = json.encodeToString(WINDOWS_SERIALIZER, it.windows),
                    )
                },
            )
            notificationDao.pruneEventsBefore(nowMs - EVENT_RETENTION_MS)
            Triple(outcome, claimed, live)
        }

        val lowBalances = credits?.let {
            creditOperation("claim balance alerts") { claimCredits(it, settings, nowMs) }
        }.orEmpty()
        // A stored account that was not read is hidden.
        val hidden = live - accounts.mapTo(HashSet()) { it.account.localId }
        // Also during quiet hours, because it says nothing new.
        withdraw(hidden)
        if (!hasPermission() || settings.alertPolicy.isQuiet(nowMs)) return

        // Newly claimed events lead: the six-line cap must not push a fresh escalation below a
        // standing fact the user has already seen.
        val alerts = buildList {
            for (event in claimed) if (event.line.isNotBlank()) add(PostedLine(event.accountId, event.line, isAlert = true))
            for (entry in lowBalances) {
                val line = context.getString(R.string.notification_low_prepaid_balance, entry.account.label)
                add(PostedLine(creditPinId(entry.id), line, isAlert = true))
            }
        }

        // A standing fact — "1 reset credit available" — is re-derived every sync. Posting it
        // again every thirty minutes meant a notification the user had DISMISSED came back,
        // silently, for ever, and the only way to be rid of it was the toggle that turns the
        // feature off — which is the outcome the feature exists to avoid. It is re-posted only
        // when it changes; the fingerprint of what was last posted is what says whether it did.
        val lastStanding = standingPrefs.getString(STANDING_FINGERPRINT, null)
        // What was said about a hidden account stays remembered, or its return would say it again.
        val kept = standingLines(standingPrefs.getString(STANDING_LINES, null)).filterKeys { it in hidden }
        val keptLines = kept.values.flatten()
        val standingNow = fingerprint(outcome.standingFindings + keptLines)
        fun rememberStanding() {
            val lines = kept + outcome.standing.groupBy({ it.accountId }, { it.line })
            standingPrefs.edit()
                .putString(STANDING_FINGERPRINT, standingNow)
                .putString(STANDING_LINES, json.encodeToString(STANDING_SERIALIZER, lines))
                .apply()
        }
        // A cleared condition can alert again on its return. Never erase an unread alert.
        if (outcome.standing.isEmpty() && standingNow != lastStanding) rememberStanding()
        if (!shouldPost(alerts.map { it.line }, outcome.standingFindings, lastStanding, keptLines)) return

        // Either ledger write can straddle the start of quiet hours.
        if (settings.alertPolicy.isQuiet(now())) return
        // A refresh that only restates standing facts replaces the notification silently.
        // setOnlyAlertOnce cannot do this job: it would also mute a genuine escalation from
        // 18 % to 8 % while the earlier notification is still on screen.
        // It takes the place of everything shown, so it repeats the alerts that are still unread.
        val leading = alerts.ifEmpty { shownLines().filter { it.isAlert && (it.isCredit || it.accountId in live) } }
        val posted = post(leading + outcome.standing.map { PostedLine(it.accountId, it.line) }, silent = alerts.isEmpty())
        // Permission can be revoked after hasPermission(); claimed events stay consumed.
        if (!posted) return
        if (outcome.standing.isNotEmpty() && standingNow != lastStanding) rememberStanding()
    }

    /**
     * Takes the lines about accounts that are hidden or removed out of the notification that is still
     * shown. One that was dismissed does not come back, and the lines of other accounts stay.
     */
    private fun withdraw(gone: Set<String>) {
        if (gone.isEmpty()) return
        val shown = postedLines(standingPrefs.getString(POSTED_LINES, null))
        val left = shown.filterNot { it.accountId in gone }
        if (left.size == shown.size) return
        val active = isShown()
        if (active && left.isNotEmpty()) {
            post(left, silent = true)
            return
        }
        rememberPosted(left)
        if (active) context.getSystemService(NotificationManager::class.java)?.cancel(NOTIFICATION_ID)
    }

    private fun isShown(): Boolean =
        context.getSystemService(NotificationManager::class.java)?.activeNotifications.orEmpty().any { it.id == NOTIFICATION_ID }

    /** The lines of the notification while it is in the shade. */
    private fun shownLines(): List<PostedLine> =
        if (isShown()) postedLines(standingPrefs.getString(POSTED_LINES, null)) else emptyList()

    /** False when Android does not allow it. */
    private fun post(findings: List<PostedLine>, silent: Boolean): Boolean {
        ensureChannel()

        val title = when {
            findings.size == 1 -> findings.first().line
            findings.none { it.isCredit } -> titleForCount(context.resources, findings.size)
            else -> context.resources.getQuantityString(R.plurals.notification_combined_title, findings.size, findings.size)
        }
        val style = NotificationCompat.InboxStyle().also { style ->
            findings.take(MAX_LINES).forEach { style.addLine(it.line) }
            if (findings.size > MAX_LINES) {
                style.setSummaryText(overflowSummary(context.resources, findings.size - MAX_LINES))
            }
        }

        val target = ExternalRequest.openOverview(context).addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP)
        findings.singleOrNull()?.takeIf { it.isCredit }?.let {
            target.putExtra(ExternalRequest.EXTRA_ACCOUNT_ID, it.accountId)
        }
        val intent = android.app.PendingIntent.getActivity(
            context,
            0,
            target,
            android.app.PendingIntent.FLAG_UPDATE_CURRENT or android.app.PendingIntent.FLAG_IMMUTABLE,
        )

        val notification = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(title)
            .setStyle(style)
            .setContentIntent(intent)
            .setAutoCancel(true)
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            .setSilent(silent)
            .build()

        // First, so that a crash in between cannot leave a notification with the lines of an older one.
        rememberPosted(findings)
        return try {
            NotificationManagerCompat.from(context).notify(NOTIFICATION_ID, notification)
            true
        } catch (_: SecurityException) {
            false
        }
    }

    private fun rememberPosted(lines: List<PostedLine>) = standingPrefs.edit()
        .putString(POSTED_LINES, json.encodeToString(ListSerializer(PostedLine.serializer()), lines))
        .apply()

    private suspend fun claimCredits(entries: List<CreditEntry>, settings: AppSettings, nowMs: Long): List<CreditEntry> {
        var alerts = emptyList<CreditEntry>()
        // DataStore serializes the read/evaluate/write and returns only after a successful commit.
        creditStore.edit { prefs ->
            val previous = creditStates(prefs)
            val outcome = CreditAlertEvaluator.evaluate(
                entries, settings.alertPolicy, previous, nowMs, Severity.staleAfterMs(settings.syncIntervalMinutes),
            )
            if (previous != outcome.states) {
                prefs[CREDIT_STATES] = json.encodeToString(CREDIT_SERIALIZER, outcome.states)
            }
            alerts = outcome.alerts
        }
        return alerts
    }

    private fun creditStates(prefs: Preferences): Map<String, CreditAlertState> {
        val raw = prefs[CREDIT_STATES] ?: return emptyMap()
        return try {
            json.decodeFromString(CREDIT_SERIALIZER, raw)
        } catch (_: SerializationException) {
            // As with an unreadable usage state, the next valid measurement starts afresh.
            emptyMap()
        }
    }

    /** Failure of the separate credit store must not cost an already-claimed usage alert. */
    private suspend fun <T> creditOperation(step: String, action: suspend () -> T): T? = try {
        action()
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (error: Exception) {
        Log.w("NotificationPublisher", "Could not $step", error)
        null
    }

    private fun ensureChannel() {
        val channel = NotificationChannel(
            CHANNEL_ID,
            context.getString(R.string.notification_channel_name),
            NotificationManager.IMPORTANCE_DEFAULT,
        ).apply {
            description = context.getString(R.string.notification_channel_description)
        }
        context.getSystemService(NotificationManager::class.java)?.createNotificationChannel(channel)
    }

    private fun hasPermission(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return true
        return ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
    }

    private val json = Json { ignoreUnknownKeys = true }

    private val standingPrefs get() = context.getSharedPreferences(STANDING_PREFS, Context.MODE_PRIVATE)

    /**
     * One line of the notification. [accountId] is a usage account id or a [creditPinId]. [isAlert] is
     * false for a standing finding, and for every line stored before the two were told apart.
     */
    @Serializable
    private data class PostedLine(val accountId: String, val line: String, val isAlert: Boolean = false) {
        val isCredit get() = creditAccountId(accountId) != null
    }

    /** Lines that cannot be read are forgotten; at worst the notification stays as it is. */
    private fun postedLines(raw: String?): List<PostedLine> =
        raw?.let { runCatching { json.decodeFromString(ListSerializer(PostedLine.serializer()), it) }.getOrNull() }.orEmpty()

    /** A map that cannot be read is an empty map: every window starts its own episode afresh. */
    private fun decodeWindows(raw: String?): Map<String, NotificationEvaluator.WindowState> =
        raw?.let { runCatching { json.decodeFromString(WINDOWS_SERIALIZER, it) }.getOrNull() }.orEmpty()

    /** Lines that cannot be read are forgotten; at worst a finding is posted once more. */
    private fun standingLines(raw: String?): Map<String, List<String>> =
        raw?.let { runCatching { json.decodeFromString(STANDING_SERIALIZER, it) }.getOrNull() }.orEmpty()

    companion object {
        private val STANDING_SERIALIZER = MapSerializer(String.serializer(), ListSerializer(String.serializer()))
        private val CREDIT_STATES = stringPreferencesKey("episodes")
        private val CREDIT_SERIALIZER = MapSerializer(String.serializer(), CreditAlertState.serializer())
        private val WINDOWS_SERIALIZER = MapSerializer(String.serializer(), NotificationEvaluator.WindowState.serializer())
        internal const val STANDING_PREFS = "usage_limits_notifications"
        internal const val STANDING_FINGERPRINT = "standing_fingerprint"

        /** The lines behind [STANDING_FINGERPRINT], by account. */
        private const val STANDING_LINES = "standing_lines"

        /** The lines of the notification posted last, with their accounts. */
        private const val POSTED_LINES = "posted_lines"

        /** Order-independent identity of a set of standing lines; empty set is the empty string. */
        fun fingerprint(standing: List<String>): String = standing.sorted().joinToString("\u0000")

        /**
         * Whether this refresh has anything to say to the shade.
         *
         * A new alert always posts. With no new alert, standing findings post only if they
         * differ from what was last posted — a dismissed one must not come back unchanged —
         * and a refresh with nothing at all says nothing, leaving whatever is in the shade.
         * [kept] are the earlier lines of hidden accounts, which are part of the fingerprint.
         */
        fun shouldPost(
            alerts: List<String>,
            standing: List<String>,
            lastStandingFingerprint: String?,
            kept: List<String> = emptyList(),
        ): Boolean =
            alerts.isNotEmpty() || (standing.isNotEmpty() && fingerprint(standing + kept) != lastStandingFingerprint)

        /** The title over several findings; one finding is its own title. Counts come from the caller. */
        fun titleForCount(resources: Resources, count: Int): String =
            resources.getQuantityString(R.plurals.notification_title_count, count, count)

        /** The inbox summary for the lines cut off by [MAX_LINES]. */
        fun overflowSummary(resources: Resources, hidden: Int): String =
            resources.getString(R.string.notification_more, hidden)

        const val CHANNEL_ID = "usage_alerts"

        /** Fixed, so each sync replaces the previous alert rather than adding to a pile. */
        const val NOTIFICATION_ID = 1001
        const val MAX_LINES = 6

        /**
         * How long a consumed event is remembered.
         *
         * Long enough that a monthly window's reset timestamp is still known when the next
         * month's schedule is published, so the same reset cannot be announced twice.
         */
        const val EVENT_RETENTION_MS = 90L * 24 * 60 * 60 * 1000
    }
}
