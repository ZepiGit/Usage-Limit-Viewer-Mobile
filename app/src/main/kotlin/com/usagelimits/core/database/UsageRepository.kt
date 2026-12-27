package com.usagelimits.core.database

import com.usagelimits.core.cliproxy.isCliProxy
import com.usagelimits.core.cliproxy.isCliProxyHidden
import com.usagelimits.core.model.ConnectionStatus
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.ResetCredit
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.model.UsageSample
import com.usagelimits.core.model.UsageSnapshot
import com.usagelimits.core.model.UsageTrends
import com.usagelimits.core.model.UsageSegment
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.UsageScope
import com.usagelimits.core.model.WindowCategory
import com.usagelimits.core.model.inOverviewOrder
import com.usagelimits.core.model.confirmedResetWindowIds
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.withContext
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.emitAll
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.retryWhen
import kotlinx.coroutines.flow.update
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.util.UUID

/** An account paired with its latest snapshot — what every screen and widget renders. */
data class AccountUsage(
    val account: ProviderAccount,
    val snapshot: UsageSnapshot?,
    val backgroundNotBefore: Long? = null,
) {
    /** A first failed attempt has a timestamp but has never produced a measurement. */
    val measurementAt: Long?
        get() {
            val reading = snapshot ?: return null
            if (reading.status != SnapshotStatus.FAILED) return reading.fetchedAt
            return account.lastSuccessfulSync ?: reading.takeIf {
                it.windows.isNotEmpty() || it.resetCredits.isNotEmpty() || it.resetCreditCount != null
            }?.fetchedAt
        }
}

/** A failed cache read keeps the last readable accounts until an explicit retry succeeds. */
data class AccountUsageRead(val accounts: List<AccountUsage>, val unreadable: Boolean = false)

/** Only ids shared by the draft and the visible rows can trade slots. New and returning rows stay put. */
internal inline fun <T : Any> List<T>.arrangedBy(ids: List<String>, visibleId: (T) -> String?): List<T> {
    val available = HashMap<String, Int>(size)
    forEachIndexed { index, row -> visibleId(row)?.let { available[it] = index } }
    val slots = BooleanArray(size)
    val moved = ids.mapNotNull { id -> available.remove(id)?.also { slots[it] = true } }
    var next = 0
    return mapIndexed { index, row -> if (slots[index]) get(moved[next++]) else row }
}

/** Room already supplies the stored order. Only automatic mode ranks by reading (ADR 0004). */
fun List<AccountUsage>.overviewOrder(manuallyOrdered: Boolean, nowMs: Long): List<AccountUsage> =
    if (manuallyOrdered) this else inOverviewOrder(nowMs, AccountUsage::account, AccountUsage::snapshot)

/**
 * Runs a block with the database's write serialisation held for its whole duration.
 *
 * Exists because several writes here are read-then-write: they check a row, then act on what
 * they read. Between those two statements the row can change, and every such pair in this file
 * had a way to go wrong — a snapshot written for an account deleted a moment earlier, a failure
 * blanking a success that landed in between, two logins minting two ids for one account.
 * Wrapping the pair makes the decision and the write one step.
 *
 * An interface rather than the database itself, so the unit tests can keep handing the
 * repository fake DAOs with no Room behind them.
 */
interface TransactionRunner {
    suspend fun <T> inTransaction(block: suspend () -> T): T
}

/**
 * Runs the block as-is.
 *
 * The default, and correct for the tests: a fake DAO pair has no shared connection to serialise
 * against, and no concurrency for a transaction to protect them from.
 */
object DirectTransactionRunner : TransactionRunner {
    override suspend fun <T> inTransaction(block: suspend () -> T): T = block()
}

/**
 * The app's single read/write surface over the local cache.
 *
 * Converts between Room entities and domain models, keeping JSON serialisation of the
 * normalised window list an implementation detail. Callers never see an entity.
 *
 * Accounts that a CLIProxyAPI server hides are left out of every read, except [allAccounts] and
 * [observeAllAccounts].
 */
class UsageRepository(
    private val accountDao: AccountDao,
    private val snapshotDao: UsageSnapshotDao,
    private val json: Json = Json { ignoreUnknownKeys = true },
    private val transactions: TransactionRunner = DirectTransactionRunner,
    /** Dates new accounts (ADR 0004) and bounds on-demand history reads. */
    private val nowMs: () -> Long = System::currentTimeMillis,
    private val computation: CoroutineDispatcher = Dispatchers.Default,
) {

    // Persisted shapes. Kept separate from the domain models so a UI-facing change (adding a
    // computed property, renaming a label) cannot silently alter the on-disk format.

    @Serializable
    private data class StoredWindow(
        val id: String,
        val label: String,
        val category: String,
        val usedPercent: Double? = null,
        val periodSeconds: Long? = null,
        val resetAt: Long? = null,
        val exhausted: Boolean = false,
        val group: String? = null,
        val scope: String? = null,
        val segments: List<StoredSegment> = emptyList(),
        val measured: Boolean = true,
    )

    @Serializable
    private data class StoredSegment(val label: String, val usedPercent: Double)

    @Serializable
    private data class StoredCredit(
        val id: String,
        val grantedAt: Long? = null,
        val expiresAt: Long? = null,
        val status: String,
    )

    @Serializable
    private data class StoredAttributes(val values: Map<String, String> = emptyMap())

    fun observeAccountUsage(): Flow<List<AccountUsage>> = flow {
        // Room invalidates both tables on a save. Retain only the last generation, per collector:
        // a new reading for one account must not parse every other account's JSON again.
        var previous = emptyMap<String, Decoded>()
        emitAll(combine(accountDao.observeAll(), snapshotDao.observeAll()) { accounts, snapshots ->
            val byAccount = snapshots.associateBy { it.accountId }
            val next = HashMap<String, Decoded>(accounts.size)
            accounts.mapNotNull { account ->
                val id = account.localId
                val reading = byAccount[id]
                val old = previous[id]
                val decoded = if (old != null && old.account == account && old.reading == reading) old
                    else Decoded(account, reading, accountUsage(account, reading))
                next[id] = decoded
                decoded.usage
            }.also { previous = next }
        })
    }.flowOn(computation)

    private class Decoded(val account: AccountEntity, val reading: UsageSnapshotEntity?, val usage: AccountUsage?)

    private fun accountUsage(entity: AccountEntity, reading: UsageSnapshotEntity?): AccountUsage? {
        val account = entity.toDomain()?.takeUnless { it.isCliProxyHidden } ?: return null
        return AccountUsage(account, reading?.toDomain(account.provider), reading?.backgroundNotBefore)
    }

    private val readRetries = MutableStateFlow(0L)

    /** Only the account cache is caught here, never settings, credits or a downstream consumer. */
    fun observeAccountUsageRead(): Flow<AccountUsageRead> {
        var known = emptyList<AccountUsage>()
        return flow {
            emitAll(observeAccountUsage().map { accounts ->
                known = accounts
                AccountUsageRead(accounts)
            })
        }.retryWhen { cause, _ ->
            if (cause is CancellationException || cause !is Exception) throw cause
            val generation = readRetries.value
            emit(AccountUsageRead(known, unreadable = true))
            readRetries.first { it != generation }
            true
        }
    }

    fun retryAccountRead() { readRetries.update { it + 1 } }

    suspend fun accounts(): List<ProviderAccount> = allAccounts().filterNot { it.isCliProxyHidden }

    /** Hidden accounts too, for matching accounts, pins and restoring a backup. */
    suspend fun allAccounts(): List<ProviderAccount> = withContext(computation) {
        accountDao.getAll().mapNotNull { it.toDomain() }
    }

    /** [allAccounts], observed. */
    fun observeAllAccounts(): Flow<List<ProviderAccount>> =
        accountDao.observeAll().map { rows -> rows.mapNotNull { it.toDomain() } }.flowOn(computation)

    suspend fun account(localId: String): ProviderAccount? = withContext(computation) {
        accountDao.getById(localId)?.toDomain()?.takeUnless { it.isCliProxyHidden }
    }

    suspend fun snapshot(accountId: String): UsageSnapshot? = withContext(computation) {
        snapshotDao.getForAccount(accountId)?.toDomain(accountDao.getById(accountId)?.toDomain()?.provider)
    }

    internal suspend fun backgroundNotBefore(accountId: String): Long? =
        snapshotDao.backgroundNotBefore(accountId)

    /** Snapshot of the whole cache, for widget rendering off the main thread. */
    suspend fun accountUsageOnce(): List<AccountUsage> = withContext(computation) {
        val snapshots = snapshotDao.getAll().associateBy { it.accountId }
        accountDao.getAll().mapNotNull { accountUsage(it, snapshots[it.localId]) }
    }

    /** Read only the requested account, including when it has not synced for several days. */
    suspend fun history(accountId: String): List<UsageSample> {
        val now = nowMs()
        return snapshotDao.history(accountId, now - UsageTrends.RETENTION_MS, now)
    }

    private suspend fun pruneHistory(accountId: String, now: Long) {
        snapshotDao.pruneSamples(accountId, now - UsageTrends.RETENTION_MS, now, UsageTrends.MAX_SAMPLES)
    }

    /**
     * Creates or updates an account from a completed login.
     *
     * Identity is provider + external account id, so re-authenticating an existing account
     * refreshes it in place — including its local id, which widgets may already reference —
     * instead of producing a second entry.
     */
    suspend fun upsertFromLogin(
        provider: ProviderId,
        externalAccountId: String,
        email: String?,
        displayName: String?,
        plan: String?,
        attributes: Map<String, String>,
    ): ProviderAccount = transactions.inTransaction {
        // Read and write together. Two concurrent logins for the same external account could
        // otherwise both miss this lookup, both mint a local id, and the second insert would
        // meet the unique index on (provider, externalAccountId).
        val existing = accountDao.getByExternalId(provider.id, externalAccountId)
        val localId = existing?.localId ?: UUID.randomUUID().toString()
        val entity = AccountEntity(
            localId = localId,
            provider = provider.id,
            externalAccountId = externalAccountId,
            email = email,
            displayName = displayName,
            plan = plan,
            // Reference stays stable across re-auth so the stored credential is replaced,
            // not orphaned alongside a new one.
            credentialReference = existing?.credentialReference ?: "${provider.id}_$localId",
            createdAt = existing?.createdAt ?: nowMs(),
            lastSuccessfulSync = existing?.lastSuccessfulSync,
            attributesJson = json.encodeToString(
                StoredAttributes.serializer(),
                StoredAttributes(attributes),
            ),
            // A new account joins the end of the list, not the front of it.
            sortOrder = existing?.sortOrder ?: accountDao.nextSortOrder(),
            pendingResetConfirmationAt = existing?.pendingResetConfirmationAt,
        )
        accountDao.upsert(entity)
        // Built from a known ProviderId a moment ago, so this cannot be null.
        checkNotNull(entity.toDomain())
    }

    /**
     * Writes the row of [account] as it is. Its place in the list and pending confirmation stay.
     *
     * When an account changes between its own sign-in and the one on a CLIProxyAPI server, its last
     * reading stays, but not what it says about the connection: that was the other sign-in, and the
     * one that counts now has not been tried yet.
     */
    internal suspend fun saveAccount(account: ProviderAccount) = transactions.inTransaction {
        val existing = accountDao.getById(account.localId)
        accountDao.upsert(
            AccountEntity(
                localId = account.localId,
                provider = account.provider.id,
                externalAccountId = account.externalAccountId,
                email = account.email,
                displayName = account.displayName,
                plan = account.plan,
                credentialReference = account.credentialReference,
                createdAt = account.createdAt,
                // A sync can move this after the caller read the account.
                lastSuccessfulSync = existing?.lastSuccessfulSync ?: account.lastSuccessfulSync,
                attributesJson = json.encodeToString(
                    StoredAttributes.serializer(), StoredAttributes(account.attributes),
                ),
                sortOrder = existing?.sortOrder ?: accountDao.nextSortOrder(),
                pendingResetConfirmationAt = existing?.pendingResetConfirmationAt,
            ),
        )
        if (existing != null && existing.isSynced() != account.isCliProxy) {
            snapshotDao.getForAccount(account.localId)?.let {
                snapshotDao.upsert(it.copy(connectionStatus = ConnectionStatus.UNKNOWN.name, errorMessage = null))
            }
        }
    }

    /**
     * Takes back that an account needs a new sign-in, without a new reading: the connection is unknown
     * until the next one. The stored message goes only if it is [sentence], which asks for the sign-in.
     */
    internal suspend fun clearNeededSignIn(accountId: String, sentence: String) = transactions.inTransaction {
        val stored = snapshotDao.getForAccount(accountId) ?: return@inTransaction
        if (stored.toDomain().connectionStatus != ConnectionStatus.RECONNECT_REQUIRED) return@inTransaction
        snapshotDao.upsert(
            stored.copy(
                connectionStatus = ConnectionStatus.UNKNOWN.name,
                errorMessage = stored.errorMessage.takeUnless { it == sentence },
            ),
        )
    }

    /** Reconcile a drop against the rows present at commit, not those seen when the drag began. */
    suspend fun reorderAccounts(idsInOrder: List<String>) = transactions.inTransaction {
        val stored = accountDao.getAll()
        val ordered = stored.arrangedBy(idsInOrder) { row ->
            row.localId.takeUnless { row.toDomain()?.isCliProxyHidden == true }
        }
        ordered.forEachIndexed { index, row ->
            if (row.sortOrder != index) accountDao.setSortOrder(row.localId, index)
        }
    }

    /**
     * Removes an account and everything hanging off it.
     *
     * The snapshot delete is redundant — the foreign key cascades — but it is explicit and
     * costs nothing, and both statements are in one transaction so a failure between them
     * cannot leave the account gone and its snapshot behind.
     */
    suspend fun deleteAccount(localId: String) = transactions.inTransaction {
        snapshotDao.deleteForAccount(localId)
        accountDao.deleteById(localId)
    }

    /**
     * Records a reading and any new automatic pause together.
     *
     * No-ops when the account is gone. `usage_snapshots.accountId` is a foreign key onto
     * `accounts`, so writing a snapshot for a row the user removed while the fetch was in
     * flight raises SQLITE_CONSTRAINT_FOREIGNKEY — which Room rethrows, which escapes the
     * sync pass, cancels the sibling accounts' writes and reaches the uncaught handler.
     * An account that no longer exists has no usage worth recording.
     *
     * [direct] says that the account's own sign-in was used. Such a reading is dropped when the
     * account has become a synced one meanwhile. A known [plan] replaces the account's.
     */
    suspend fun saveSnapshot(
        snapshot: UsageSnapshot,
        backgroundNotBefore: Long? = null,
        direct: Boolean = false,
        plan: String? = null,
    ) = transactions.inTransaction {
        // The guard and the write are one step. Apart, the account could be deleted in the gap
        // between them and the insert would raise the very constraint violation the guard
        // exists to prevent — the failure the paragraph above describes, still reachable.
        val account = accountDao.getById(snapshot.accountId)
        if (account != null && !(direct && account.isSynced())) {
            val confirmsReset = account.provider == ProviderId.CLAUDE.id && account.pendingResetConfirmationAt == null &&
                snapshot.confirmedResetWindowIds(snapshotDao.getForAccount(snapshot.accountId)?.toDomain(ProviderId.CLAUDE)).isNotEmpty()
            val updated = account.copy(
                plan = plan ?: account.plan,
                pendingResetConfirmationAt = if (confirmsReset) snapshot.fetchedAt else account.pendingResetConfirmationAt,
            )
            if (updated != account) accountDao.upsert(updated)
            snapshotDao.upsert(
                UsageSnapshotEntity(
                    accountId = snapshot.accountId,
                    fetchedAt = snapshot.fetchedAt,
                    status = snapshot.status.name,
                    errorMessage = snapshot.errorMessage,
                    windowsJson = json.encodeToString(
                        kotlinx.serialization.builtins.ListSerializer(StoredWindow.serializer()),
                        snapshot.windows.map { it.toStored() },
                    ),
                    resetCreditsJson = json.encodeToString(
                        kotlinx.serialization.builtins.ListSerializer(StoredCredit.serializer()),
                        snapshot.resetCredits.map { it.toStored() },
                    ),
                    resetCreditCount = snapshot.resetCreditCount,
                    applicableResetCreditCount = snapshot.applicableResetCreditCount,
                    connectionStatus = snapshot.connectionStatus.name,
                    lastAttemptAt = snapshot.lastAttemptAt,
                    backgroundNotBefore = backgroundNotBefore ?: if (snapshot.status == SnapshotStatus.FAILED) {
                        snapshotDao.backgroundNotBefore(snapshot.accountId)
                    } else null,
                ),
            )
            if (snapshot.status != SnapshotStatus.FAILED) {
                accountDao.markSynced(snapshot.accountId, snapshot.fetchedAt)
                val samples = UsageTrends.samples(snapshot)
                if (samples.isNotEmpty()) {
                    snapshotDao.upsertSamples(samples.map {
                        UsageSampleEntity(snapshot.accountId, it.fetchedAt, it.windowId, it.resetAt, it.usedPercent)
                    })
                }
            }
            val attempt = if (snapshot.status == SnapshotStatus.FAILED) snapshot.lastAttemptAt else snapshot.fetchedAt
            pruneHistory(snapshot.accountId, attempt)
        }
    }

    /** Claims and clears together, ordered against every snapshot commit and account removal. */
    suspend fun claimPendingResetConfirmations(): Set<String> = transactions.inTransaction {
        val pending = accountDao.getAll().filter { it.pendingResetConfirmationAt != null }
        for (account in pending) accountDao.upsert(account.copy(pendingResetConfirmationAt = null))
        // That of a hidden account is dropped: when the account returns, its reset is old news.
        pending.filter { it.toDomain()?.isCliProxyHidden != true }.mapTo(linkedSetOf()) { it.localId }
    }

    private fun AccountEntity.isSynced(): Boolean = toDomain()?.isCliProxy == true

    /**
     * Records a failed sync while preserving the previous numbers.
     *
     * The UI keeps showing the last known usage with a staleness note, which is far more
     * useful than blanking a card because one refresh failed.
     *
     * No-ops for a removed account, for the same foreign-key reason as [saveSnapshot].
     */
    suspend fun saveFailure(
        accountId: String,
        message: String,
        nowMs: Long,
        requiresReauthentication: Boolean = false,
        backgroundNotBefore: Long? = null,
        /**
         * The provider refused the read (HTTP 403), which shows it accepted the sign-in: a
         * reconnect an earlier failure asked for no longer holds. Same rule as iOS.
         */
        accessDenied: Boolean = false,
        /** As for [saveSnapshot]. */
        direct: Boolean = false,
    ) =
        transactions.inTransaction {
            // Reading the previous row and replacing it must be one step. Between them a
            // concurrent successful sync can land, and this would then overwrite fresh
            // numbers with a FAILED row carrying the values it read before they arrived —
            // the card flipping from just-refreshed back to blank.
            val account = accountDao.getById(accountId)
            if (account != null && !(direct && account.isSynced())) {
                val previous = snapshotDao.getForAccount(accountId)
                snapshotDao.upsert(
                    UsageSnapshotEntity(
                        accountId = accountId,
                        // Keep the original fetch time: the data is as old as it was, and
                        // the failure is carried separately.
                        fetchedAt = previous?.fetchedAt ?: nowMs,
                        lastAttemptAt = nowMs,
                        status = SnapshotStatus.FAILED.name,
                        errorMessage = message,
                        windowsJson = previous?.windowsJson ?: "[]",
                        resetCreditsJson = previous?.resetCreditsJson ?: "[]",
                        resetCreditCount = previous?.resetCreditCount,
                        applicableResetCreditCount = previous?.applicableResetCreditCount,
                        backgroundNotBefore = backgroundNotBefore ?: previous?.backgroundNotBefore,
                        connectionStatus = when {
                            requiresReauthentication -> ConnectionStatus.RECONNECT_REQUIRED
                            accessDenied && previous?.toDomain()?.connectionStatus == ConnectionStatus.RECONNECT_REQUIRED ->
                                ConnectionStatus.UNKNOWN
                            else -> previous?.toDomain()?.connectionStatus ?: ConnectionStatus.UNKNOWN
                        }.name,
                    ),
                )
                pruneHistory(accountId, nowMs)
            }
        }

    /**
     * Null for an unsupported provider: routing its credentials to another provider is unsafe.
     * The account stays hidden until a build can interpret its provider.
     */
    private fun AccountEntity.toDomain(): ProviderAccount? {
        val providerId = ProviderId.fromId(provider) ?: return null
        return ProviderAccount(
        localId = localId,
        provider = providerId,
        externalAccountId = externalAccountId,
        email = email,
        displayName = displayName,
        plan = plan,
        credentialReference = credentialReference,
        createdAt = createdAt,
        lastSuccessfulSync = lastSuccessfulSync,
        attributes = runCatching {
            json.decodeFromString(StoredAttributes.serializer(), attributesJson).values
        }.getOrDefault(emptyMap()),
        )
    }

    private fun UsageSnapshotEntity.toDomain(provider: ProviderId? = null): UsageSnapshot = UsageSnapshot(
        accountId = accountId,
        fetchedAt = fetchedAt,
        lastAttemptAt = lastAttemptAt ?: fetchedAt,
        status = runCatching { SnapshotStatus.valueOf(status) }.getOrDefault(SnapshotStatus.FAILED),
        windows = runCatching {
            val storedWindows = json.decodeFromString(
                kotlinx.serialization.builtins.ListSerializer(StoredWindow.serializer()),
                windowsJson,
            )
            // Before scope was stored, xAI emitted on-demand only for a positive cap.
            // Its presence proves monthly and on-demand were alternative billing pools.
            val hasLegacyXaiOnDemand = provider == ProviderId.XAI && storedWindows.any {
                it.id == "xai-on-demand" && it.scope == null
            }
            storedWindows.map { it.toDomain(provider, hasLegacyXaiOnDemand) }.let { windows ->
                if (provider == ProviderId.XAI) {
                    com.usagelimits.providers.xai.XaiBillingParser.merge(windows, emptyList())
                } else windows
            }
        }.getOrDefault(emptyList()),
        resetCredits = runCatching {
            json.decodeFromString(
                kotlinx.serialization.builtins.ListSerializer(StoredCredit.serializer()),
                resetCreditsJson,
            ).map { it.toDomain() }
        }.getOrDefault(emptyList()),
        resetCreditCount = resetCreditCount,
        applicableResetCreditCount = applicableResetCreditCount,
        errorMessage = errorMessage,
        connectionStatus = ConnectionStatus.fromStored(connectionStatus,
            runCatching { SnapshotStatus.valueOf(status) }.getOrDefault(SnapshotStatus.FAILED), errorMessage),
    )

    private fun UsageWindow.toStored() = StoredWindow(
        id = id,
        label = label,
        category = category.name,
        usedPercent = usedPercent,
        periodSeconds = periodSeconds,
        resetAt = resetAt,
        exhausted = exhausted,
        group = group,
        scope = scope.name,
        segments = segments.map { StoredSegment(it.label, it.usedPercent) },
        measured = measured,
    )

    private fun StoredWindow.toDomain(provider: ProviderId?, hasLegacyXaiOnDemand: Boolean) = UsageWindow(
        segments = segments.map { UsageSegment(it.label, it.usedPercent) },
        measured = measured,
        id = id,
        label = label,
        category = runCatching { WindowCategory.valueOf(category) }
            .getOrDefault(WindowCategory.OTHER),
        usedPercent = usedPercent,
        periodSeconds = periodSeconds,
        resetAt = resetAt,
        exhausted = exhausted,
        group = group,
        scope = scope?.let { stored ->
            runCatching { UsageScope.valueOf(stored) }.getOrDefault(UsageScope.UNKNOWN)
        } ?: when {
            provider == ProviderId.XAI && id == "xai-on-demand" -> UsageScope.MODEL
            provider == ProviderId.XAI && id == "xai-monthly" && hasLegacyXaiOnDemand -> UsageScope.MODEL
            provider == ProviderId.ANTIGRAVITY -> UsageScope.MODEL
            provider == ProviderId.CODEX && (id.startsWith("code-review-") || id.startsWith("additional-")) -> UsageScope.MODEL
            provider != ProviderId.CLAUDE -> UsageScope.GLOBAL
            id == "five-hour" || id == "seven-day" -> UsageScope.GLOBAL
            id.startsWith("seven-day-") -> UsageScope.MODEL
            else -> UsageScope.UNKNOWN
        },
    )

    private fun ResetCredit.toStored() = StoredCredit(id, grantedAt, expiresAt, status)

    private fun StoredCredit.toDomain() = ResetCredit(id, grantedAt, expiresAt, status)
}
