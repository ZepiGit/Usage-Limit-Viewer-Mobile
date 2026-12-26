package com.usagelimits.core.backup

import android.content.ContentResolver
import android.content.Context
import android.net.Uri
import androidx.room.withTransaction
import com.usagelimits.core.cliproxy.CliProxyBackupAccount
import com.usagelimits.core.cliproxy.CliProxyRestoreTarget
import com.usagelimits.core.cliproxy.CliProxyRows
import com.usagelimits.core.cliproxy.CliProxySignIn
import com.usagelimits.core.cliproxy.isCliProxy
import com.usagelimits.core.cliproxy.isCliProxyHidden
import com.usagelimits.core.database.CreditRepository
import com.usagelimits.core.database.UsageLimitsDatabase
import com.usagelimits.core.database.UsageRepository
import com.usagelimits.core.model.CreditAccount
import com.usagelimits.core.model.CreditProviderId
import com.usagelimits.core.model.ProviderRegion
import com.usagelimits.core.settings.AppSettings
import com.usagelimits.core.model.creditPinId
import com.usagelimits.core.settings.SettingsStore
import com.usagelimits.core.sync.Publication
import com.usagelimits.core.sync.SyncWorker
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withContext

/**
 * Called on the IO dispatcher. No operation can read a credential; [rows] only knows which accounts
 * have one.
 */
internal class AndroidBackup(
    private val context: Context,
    private val database: UsageLimitsDatabase,
    private val settings: SettingsStore,
    private val publication: Publication,
    private val usage: UsageRepository,
    private val credits: CreditRepository,
    private val rows: CliProxyRows,
) {
    suspend fun export(password: String): ByteArray {
        val slots = widgetSlots(context)
        val document = database.withTransaction {
            // Connecting the server again brings its accounts back.
            val accounts = usage.accounts().filterNot { it.isCliProxy }
            val references = accounts.indices.associate { accounts[it].localId to usageRef(it) }
            val widgets = BackupWidget.capture(database.widgetConfigDao().getAll(), slots, references)
            BackupDocument.capture(accounts, credits.accounts(), settings.settings.first(), widgets)
        }
        val plain = document.encode()
        return try {
            BackupCipher.encrypt(plain, password)
        } finally {
            plain.fill(0)
        }
    }

    fun write(uri: Uri, encrypted: ByteArray) {
        require(uri.scheme == ContentResolver.SCHEME_CONTENT)
        checkNotNull(context.contentResolver.openOutputStream(uri, "wt")).use { it.write(encrypted) }
    }

    fun open(uri: Uri, password: String): BackupDocument {
        require(uri.scheme == ContentResolver.SCHEME_CONTENT)
        val file = checkNotNull(context.contentResolver.openInputStream(uri)).use(BackupCipher::read)
        val plain = BackupCipher.decrypt(file, password)
        return try {
            BackupDocument.decode(plain)
        } finally {
            plain.fill(0)
        }
    }

    suspend fun restore(document: BackupDocument): RestoreResult {
        val placements = widgetSlots(context)
        val result = applyDocument(document, placements)
        return withContext(NonCancellable) {
            publication.presentationChanged()
            try {
                SyncWorker.scheduleBackgroundSync(context, settings.settings)
                result
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Startup reconciles the interval again. The restore itself already committed.
                result.copy(scheduleFailed = true)
            }
        }
    }

    internal suspend fun applyDocument(document: BackupDocument, placements: Map<String, List<Int>>): RestoreResult {
        document.validate()
        return rows.exclusively {
            var previous: AppSettings? = null
            try {
                database.withTransaction {
                    val ids = mutableMapOf<String, String>()
                    var added = 0
                    var leftOut = 0
                    // Hidden accounts too, so that none is added a second time.
                    val stored = rows.read()
                    val existing = stored.associate { it.account.localId to it.account }
                    val targets = CliProxySignIn.restoreTargets(
                        document.usage.map { CliProxyBackupAccount(it.providerId, it.externalId, it.label) },
                        stored.map { it.row },
                    )
                    document.usage.forEachIndexed { index, row ->
                        val target = targets[index]
                        if (target == CliProxyRestoreTarget.LeftOut) {
                            // Without an entry in ids its pins, mutes, rules and layouts are dropped too.
                            leftOut++
                            return@forEachIndexed
                        }
                        val match = (target as? CliProxyRestoreTarget.Existing)?.let { existing.getValue(it.localId) }
                        val account = if (match != null) {
                            require(match.backupRegion()?.id == row.region)
                            match
                        } else {
                            added++
                            // As on login, Room assigns a new local identity and an unused reference.
                            usage.upsertFromLogin(
                                row.providerId, row.externalId, email = null, displayName = row.label, plan = null,
                                attributes = row.regionValue?.let { mapOf(ProviderRegion.KEY to it.id) }.orEmpty(),
                            )
                        }
                        ids[usageRef(index)] = account.localId
                    }
                    val localCredits = credits.accounts().associateBy { BackupCredit(it).identity }
                    document.credits.forEachIndexed { index, row ->
                        val match = localCredits[row.identity]
                        val id = if (match != null) {
                            require(match.provider == row.providerId && match.region == row.regionValue && match.teamId == row.teamId)
                            credits.update(match.id, row.label, row.threshold?.toBigDecimal())
                            match.id
                        } else {
                            added++
                            addCredit(row)
                        }
                        ids[creditRef(index)] = creditPinId(id)
                    }
                    val now = System.currentTimeMillis()
                    val (hidden, visible) = existing.values.filter { it.isCliProxy }.partition { it.isCliProxyHidden }
                    val hiddenIds = hidden.mapTo(HashSet()) { it.localId }
                    val syncedIds = visible.mapTo(HashSet()) { it.localId }
                    var skipped = 0
                    val widgets = database.widgetConfigDao()
                    for (widget in document.widgets) {
                        val id = placements[widget.kind]?.getOrNull(widget.slot)
                        if (id == null) skipped++
                        else widget.restore(id, ids, now, widgets.get(id), syncedIds + hiddenIds)?.let { widgets.upsert(it) }
                    }
                    val current = settings.settings.first()
                    previous = current
                    // DataStore's single atomic edit is last: a failed edit rolls back all Room writes.
                    settings.restore(document.settings.restore(ids, current, synced = syncedIds, hidden = hiddenIds))
                    RestoreResult(added, skipped, leftOutAccounts = leftOut)
                }
            } catch (error: Exception) {
                // Room can still fail while committing after DataStore has returned.
                previous?.let { settings.restore(it) }
                throw error
            }
        }
    }

    /** Adds only metadata. The random reference cannot be loaded, forcing reauthentication. */
    private suspend fun addCredit(row: BackupCredit): String {
        val scoped = row.identity
        val id = if (database.creditDao().getAccount(scoped) == null) scoped else {
            // A pre-scope account can still hold the bare key id for a different region or team.
            require(scoped == CreditAccount.idFor(row.providerId, row.keyDigest))
            CreditAccount.unscopedIdFor(scoped).also { require(database.creditDao().getAccount(it) == null) }
        }
        val attributes = buildMap {
            if (row.providerId.hasRegion) put(CreditAccount.REGION_KEY, row.regionValue.id)
            row.teamId?.let { put(CreditAccount.TEAM_ID_KEY, it) }
            row.threshold?.let { put(CreditAccount.LOW_THRESHOLD_KEY, it) }
        }
        credits.upsert(CreditAccount(
            id, row.providerId, row.label, credentialReference = "credit:restored:${UUID.randomUUID()}",
            attributes = attributes, createdAt = System.currentTimeMillis(),
        ))
        return id
    }
}

internal data class RestoreResult(
    val newAccounts: Int,
    val skippedWidgets: Int,
    val scheduleFailed: Boolean = false,
    /** Accounts whose id another member of the same Codex workspace holds here. */
    val leftOutAccounts: Int = 0,
)
