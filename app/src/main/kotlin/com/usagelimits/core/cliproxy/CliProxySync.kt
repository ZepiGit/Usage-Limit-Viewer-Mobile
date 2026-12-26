package com.usagelimits.core.cliproxy

import android.util.Log
import com.usagelimits.core.auth.CredentialStore
import com.usagelimits.core.auth.OAuthCredentials
import com.usagelimits.core.database.AccountUsage
import com.usagelimits.core.database.TransactionRunner
import com.usagelimits.core.database.UsageRepository
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.maskEmail
import com.usagelimits.core.model.planLabel
import com.usagelimits.core.network.ProviderException
import com.usagelimits.core.settings.AppSettings
import com.usagelimits.core.sync.SyncEngine
import com.usagelimits.core.sync.SyncOutcome
import com.usagelimits.core.sync.SyncWorker
import com.usagelimits.providers.antigravity.AntigravityProvider
import com.usagelimits.providers.claude.ClaudeUsageParser
import com.usagelimits.providers.codex.CodexProvider
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.transformLatest
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ConcurrentLinkedQueue
import kotlin.coroutines.EmptyCoroutineContext

/** Address, key, gate and report, as [CliProxyClient] takes them. */
internal typealias CliProxyClientFactory = (
    CliProxyAddress, suspend () -> String?, suspend () -> Boolean, suspend (CliProxyOutcome) -> Unit,
) -> CliProxyClient

/**
 * Keeps the accounts of the connected CLIProxyAPI server in step with the app and reads their
 * limits. The rules it applies are in [CliProxyAccounts] and [CliProxyProtocol]; the only way to the
 * server is [CliProxyClient].
 *
 * Two locks: [passes] is held for a whole pass, so there is one list request at a time.
 * [CliProxyRows.exclusively] is held only while something is stored, so removing the server never
 * waits for it to answer. Removing it also ends whatever holds [passes] or waits for it.
 *
 * Locks are taken in this order and never the other way round: [passes], [CliProxyRows.exclusively],
 * the one of the notifications ([removeWithNotifications]), a database transaction. A delivery holds
 * the third and takes only the fourth; a pass publishes with the first and without the second.
 * The settings and [store] are written with any of these held, and such a write takes none of them.
 */
@OptIn(ExperimentalCoroutinesApi::class)
internal class CliProxySync(
    private val store: CliProxyStore,
    private val credentialStore: CredentialStore,
    private val repository: UsageRepository,
    private val rows: CliProxyRows,
    private val transactions: TransactionRunner,
    private val syncEngine: SyncEngine,
    /** Drops the pins, mutes and alert rules of accounts that are about to be deleted. */
    private val forgetAccounts: suspend (Set<String>) -> Unit,
    /**
     * Runs the second argument, which deletes the accounts and says whether it did, and takes what is
     * shown about them out of the notifications, with no delivery in between. Returns its result.
     */
    private val removeWithNotifications: suspend (Set<String>, suspend () -> Boolean) -> Boolean,
    private val publish: suspend () -> Unit,
    private val nowMs: () -> Long,
    private val newClient: CliProxyClientFactory,
) : CliProxyService {

    private val passes = Mutex()

    /** One for each caller of [alone]. */
    private val running = ConcurrentHashMap.newKeySet<Job>()

    /** Held while an outcome is compared with the last one and kept. */
    private val records = Mutex()

    private class UnstoredOutcome(val generation: String, val outcome: CliProxyOutcome, val at: Long)

    /** The last outcome when the device could not store it. It counts like a stored one. */
    private val unstored = MutableStateFlow<UnstoredOutcome?>(null)

    /** The generation whose key was missing or could not be decrypted when it was last needed. */
    private val withoutKey = MutableStateFlow<String?>(null)

    @Volatile
    private var orphanedKeyChecked = false

    /** Also set by a pass that sent nothing, which leaves no outcome, but not by a cancelled one. */
    @Volatile
    private var attemptedAt: Long? = null

    // State

    override val state: Flow<CliProxyState> = combine(
        store.documents.catch { emit(CliProxyDocument()) },
        repository.observeAllAccounts().catch { emit(emptyList()) },
        unstored,
        withoutKey,
    ) { document, accounts, _, _ -> document.withUnstored() to accounts }
        .transformLatest<_, CliProxyState> { (document, accounts) ->
            val keyUnavailable = document.generation != null && document.generation == withoutKey.value ||
                rows.references()?.contains(KEY_REFERENCE) == false
            emit(stateOf(document, accounts, keyUnavailable))
            // The end of a ban changes the state without any write.
            while (document.outcome == CliProxyOutcome.BANNED && !allows(document, CliProxyTrigger.AUTOMATIC)) {
                delay(MINUTE_MS - Math.floorMod(nowMs() - (document.checkedAt ?: 0L), MINUTE_MS))
                emit(stateOf(document, accounts, keyUnavailable))
            }
        }
        .distinctUntilChanged()

    private fun stateOf(
        document: CliProxyDocument,
        accounts: List<ProviderAccount>,
        keyUnavailable: Boolean,
    ): CliProxyState {
        if (document.address == null) return CliProxyState()
        val (synced, others) = accounts.partition { it.isCliProxy }
        val directById = others.associateBy { it.localId }
        val entries = buildList {
            for (account in synced) {
                val status = when {
                    account.isCliProxyHidden -> CliProxyAccountEntry.Status.HIDDEN
                    account.localId in document.needsSignIn -> CliProxyAccountEntry.Status.NEEDS_SIGN_IN
                    else -> CliProxyAccountEntry.Status.SYNCED
                }
                add(
                    CliProxyAccountEntry(account.localId, account.provider, masked(account.email), status) to
                        account.cliProxyIdentity(CliProxyRowKind.SYNCED),
                )
            }
            for (listed in document.direct) {
                val account = directById[listed.localId] ?: continue
                add(
                    CliProxyAccountEntry(
                        listed.id, listed.provider, listed.maskedEmail, CliProxyAccountEntry.Status.DIRECT,
                    ) to account.cliProxyIdentity(CliProxyRowKind.DIRECT),
                )
            }
            for (record in document.removals) {
                add(
                    CliProxyAccountEntry(
                        record.id, record.identity.provider, masked(record.identity.email),
                        CliProxyAccountEntry.Status.REMOVED,
                    ) to record.identity,
                )
            }
        }
        return CliProxyState(
            address = document.address,
            outcome = document.outcome,
            checkedAt = document.checkedAt,
            held = !allows(document, CliProxyTrigger.AUTOMATIC),
            keyUnavailable = keyUnavailable,
            accounts = withNameSuffixes(entries),
            unsupported = document.unsupported.toSortedMap().map { (type, count) -> CliProxyUnsupportedType(type, count) },
        )
    }

    // What the user does in Settings

    override suspend fun connect(address: String, key: String): CliProxyConnectResult {
        val target = when (val parsed = CliProxyAddress.parse(address)) {
            is CliProxyAddress.Parsed.Invalid -> return CliProxyConnectResult.InvalidAddress(parsed.error)
            is CliProxyAddress.Parsed.Valid -> parsed.address
        }
        val entered = key.trimmed()
        // No header can carry anything else.
        if (entered.any { it !in ' '..'~' }) return CliProxyConnectResult.KeyInvalid
        val unchanged = configured()?.address == target.base
        if (entered.isEmpty() && !unchanged) return CliProxyConnectResult.KeyMissing
        // The stored key typed again is a test of it, so that a rejection is stored and holds.
        val stored = if (unchanged) contained("reading the key") { storedKey(target) } else null
        if (entered.isEmpty() || entered == stored) {
            return test()
                ?: if (configured() == null) CliProxyConnectResult.Removed else CliProxyConnectResult.KeyMissing
        }
        return alone<CliProxyConnectResult> {
            // Nothing is reported: until it is saved, this is not the server the stored outcome is about.
            val list = newClient(target, { entered }, { true }, { }).listAccounts()
            if (list.entries == null) return@alone CliProxyConnectResult.Answered(list.outcome)
            val requests = currentCoroutineContext().job
            // From here on the accounts of the previous server must not stay under the new address,
            // also when the user leaves the page. Only the requests still end with the caller
            // or the removal of the server.
            withContext<CliProxyConnectResult>(NonCancellable) {
                if (!save(target, entered, list.outcome, requests)) return@withContext CliProxyConnectResult.StorageFailed
                // Null means that the state just stored could not be read back.
                passAndPublish(CliProxyTrigger.MANUAL, list, requests) ?: CliProxyConnectResult.AccountsNotStored
            }
        } ?: CliProxyConnectResult.Removed
    }

    /** Null when nothing was sent or the server was removed meanwhile. */
    override suspend fun test(): CliProxyConnectResult? {
        if (configured() == null) return null
        return alone { passAndPublish(CliProxyTrigger.TEST) }
    }

    /**
     * Runs [work] while no other one runs. Null also when [removeServer] ended it, which is no
     * failure; a cancellation of the caller is passed on.
     */
    private suspend fun <T : Any> alone(work: suspend () -> T?): T? {
        val task = Job(currentCoroutineContext().job)
        running.add(task)
        return try {
            withContext(task) { passes.withLock { work() } }
        } catch (_: CancellationException) {
            currentCoroutineContext().ensureActive()
            null
        } finally {
            running.remove(task)
            task.complete()
        }
    }

    private fun endRunning() = running.forEach { it.cancel() }

    override suspend fun removeServer() {
        // What they bring no longer counts, and a server that hangs must not hold up the next one.
        endRunning()
        contained("removing the server") {
            rows.exclusively {
                credentialStore.delete(KEY_REFERENCE)
                val synced = repository.allAccounts().filter { it.isCliProxy }.mapTo(LinkedHashSet()) { it.localId }
                if (synced.isNotEmpty()) {
                    removeWithNotifications(synced) {
                        // Before the rows, whose ids a second attempt could no longer find. Not before
                        // the lock: a delivery under way would announce accounts that were muted.
                        forgetAccounts(synced)
                        transactions.inTransaction { synced.forEach { repository.deleteAccount(it) } }
                        true
                    }
                }
                store.update { CliProxyDocument() }
                // Again, for what began before the server was gone. A connect that waits for this
                // lock must find itself ended, or it would store its server after the removal.
                endRunning()
            }
        }
        // Widgets are told, they do not observe: also when the user has left the screen.
        withContext(NonCancellable) { publish() }
    }

    override suspend fun restoreAccount(id: String): CliProxyConnectResult? {
        contained("restoring an account") {
            rows.exclusively {
                store.update { document -> document.copy(removals = document.removals.filterNot { it.id == id }) }
            }
        } ?: return null
        return alone { passAndPublish(CliProxyTrigger.MANUAL) }
    }

    /**
     * Deletes a synced account from the app and remembers that it stays away. Pins and mutes are the
     * caller's to release. False when the account is gone or was signed in directly meanwhile.
     */
    suspend fun removeAccount(localId: String): Boolean = rows.exclusively {
        removeWithNotifications(setOf(localId)) { deleteAccount(localId) }
    }

    private suspend fun deleteAccount(localId: String): Boolean =
        transactions.inTransaction {
            val removed = rows.read().firstOrNull { it.account.localId == localId && it.account.isCliProxy }
                ?: return@inTransaction false
            repository.deleteAccount(localId)
            // Last, because the transaction cannot take it back. If only this is stored, the next
            // complete list hides the row instead.
            store.update { document ->
                document.copy(
                    removals = document.removals +
                        CliProxyRemoval(UUID.randomUUID().toString(), removed.row.identity, removed.row.credentialIds),
                )
            }
            true
        }

    // Passes

    /** The server's part of a refresh. Empty without a server; the caller publishes. */
    suspend fun sync(automatic: Boolean): List<SyncOutcome> =
        refresh(if (automatic) CliProxyTrigger.AUTOMATIC else CliProxyTrigger.MANUAL, usageOf = null)

    /**
     * Brings the accounts in step with the server's list and stores which need a sign-in, but reads
     * no usage. Null unless the server itself failed.
     */
    suspend fun syncList(): SyncOutcome? = refresh(CliProxyTrigger.MANUAL, usageOf = emptySet()).firstOrNull()

    suspend fun syncAccount(localId: String): SyncOutcome {
        val outcomes = refresh(CliProxyTrigger.MANUAL, usageOf = setOf(localId))
        return outcomes.firstOrNull { it.accountId == localId } ?: outcomes.firstOrNull()
            ?: SyncOutcome(localId, success = false)
    }

    /**
     * Whether an automatic trigger that reads only when something is due has to run a pass. It does
     * not depend on there being accounts, because the first ones come with the list. An account that
     * was read, or could not be, has an attempt time of its own. The others are bounded by the age of
     * the last attempt: all of them when the server stopped that pass, else those without a file.
     */
    suspend fun isDue(accounts: List<AccountUsage>, syncIntervalMinutes: Int, now: Long): Boolean {
        val document = configured()?.withUnstored() ?: return false
        if (!allows(document, CliProxyTrigger.AUTOMATIC)) return false
        val last = listOfNotNull(document.checkedAt, attemptedAt).maxOrNull() ?: return true
        val interval = syncIntervalMinutes.coerceAtLeast(AppSettings.MIN_SYNC_INTERVAL_MINUTES) * MINUTE_MS
        if (now - last !in 0 until interval) return true
        val listed = document.outcome == CliProxyOutcome.COMPLETE || document.outcome == CliProxyOutcome.INCOMPLETE
        val stopped = !listed || document.generation == withoutKey.value
        val synced = accounts.filter { it.account.isCliProxy }.mapNotNull { usage ->
            if (!stopped && usage.account.localId !in document.unread) return@mapNotNull usage
            usage.snapshot?.let { usage.copy(snapshot = it.copy(lastAttemptAt = maxOf(it.lastAttemptAt, last))) }
        }
        return SyncWorker.cacheNeedsSync(synced, syncIntervalMinutes, now) { repository.backgroundNotBefore(it) }
    }

    /** Whether a refresh asks a server, so that it can take long. */
    suspend fun hasServer(): Boolean = configured() != null

    /** Reads the usage of [usageOf] only, null for all accounts. */
    private suspend fun refresh(trigger: CliProxyTrigger, usageOf: Set<String>?): List<SyncOutcome> = try {
        if (configured() == null) {
            forgetOrphanedKey()
            emptyList()
        } else {
            alone { newPass(trigger)?.execute(usageOf = usageOf) }.orEmpty()
        }
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        // The accounts signed in directly refresh alongside and must not fail with the server.
        Log.w(TAG, "refresh failed: ${e.javaClass.simpleName}")
        listOf(SyncOutcome(SERVER_ID, success = false))
    }

    /**
     * Deletes a key that was stored without its server, because the app ended in between or both
     * writes failed. Nothing in the app would show it. Once per process, and only when the state
     * could be read; the lock keeps out a connect that is storing.
     */
    private suspend fun forgetOrphanedKey() {
        if (orphanedKeyChecked) return
        contained("deleting a key without a server") {
            rows.exclusively {
                if (store.saysNoServer() && KEY_REFERENCE in credentialStore.references()) {
                    credentialStore.delete(KEY_REFERENCE)
                }
                orphanedKeyChecked = true
            }
        }
    }

    /**
     * Called with [passes] held. Returns how the list request ended and whether the device could store
     * its accounts, null when none was sent.
     * For [requests] see [Pass].
     */
    private suspend fun passAndPublish(
        trigger: CliProxyTrigger,
        listed: CliProxyList? = null,
        requests: Job? = null,
    ): CliProxyConnectResult? {
        val pass = contained("starting a pass") { newPass(trigger, requests) } ?: return null
        try {
            // Settings starts on Main. Acquire the pass lock first and keep the final publish on cancellation.
            withContext(Dispatchers.Default) { contained("a pass") { pass.execute(listed) } }
        } finally {
            if (pass.wrote) withContext(NonCancellable) { publish() }
        }
        if (pass.accountsNotStored) return CliProxyConnectResult.AccountsNotStored
        return pass.listOutcome?.let(CliProxyConnectResult::Answered)
    }

    private suspend fun newPass(trigger: CliProxyTrigger, requests: Job? = null): Pass? {
        val document = configured() ?: return null
        val address = CliProxyAddress.parse(document.address.orEmpty()) as? CliProxyAddress.Parsed.Valid ?: return null
        return Pass(address.address, document.generation ?: return null, trigger, requests)
    }

    /** The account a visible synced row stands for. Everything sent for it comes from [entry]. */
    private class Target(
        val localId: String,
        val entry: CliProxyListEntry.Supported,
        val needsSignIn: Boolean,
        /** See [CliProxyAccounts.isUnconfirmed]. */
        val unconfirmed: Boolean,
    )

    private class Resolved(val credentialId: String, val identity: CliProxyRememberedIdentity, val plan: String?)

    /**
     * One list request and what follows from it, for one [generation] of the server. With [requests]
     * the pass itself runs where it cannot be cancelled, and that job ends its requests only.
     */
    private inner class Pass(
        address: CliProxyAddress,
        private val generation: String,
        trigger: CliProxyTrigger,
        private val requests: Job?,
    ) {
        private val automatic = trigger == CliProxyTrigger.AUTOMATIC

        /** Only the list request of a test may pass a closed gate. */
        @Volatile
        private var gate = trigger

        /** The outcome that ended this pass. Requests that still wait are then not sent. */
        @Volatile
        private var stoppedBy: CliProxyOutcome? = null

        @Volatile
        private var halted = false

        /** Whether accounts were reconciled, so that there is something to publish. */
        var wrote = false
            private set

        /** Set as soon as the server answered, also if that could not be stored. */
        var listOutcome: CliProxyOutcome? = null
            private set

        /** Set when the accounts of a list, or the state stored with them, could not be written. */
        var accountsNotStored = false
            private set

        /** Why an identity request brought no answer, by credential id. */
        private val identityFailures = ConcurrentHashMap<String, Exception>()

        private val client = newClient(
            address,
            { storedKey(address).also { withoutKey.value = if (it == null) generation else null } },
            { stoppedBy == null && maySend(generation, gate) },
            { outcome ->
                if (outcome.stopsPass) stoppedBy = outcome
                record(generation, outcome)
            },
        )

        suspend fun execute(listed: CliProxyList? = null, usageOf: Set<String>? = null): List<SyncOutcome> {
            val list = listed ?: try {
                client.listAccounts()
            } catch (e: CliProxyRefusedException) {
                attemptedAt = nowMs()
                // In the background, a held server is not a reason to retry.
                if (automatic) return emptyList()
                if (e.reason == CliProxyRefusedException.Reason.KEY_UNAVAILABLE) {
                    return listOf(SyncOutcome(SERVER_ID, success = false, message = CLIPROXY_KEY_UNREADABLE))
                }
                val document = store.read().withUnstored()
                return failed(because = document.outcome.takeUnless { allows(document, CliProxyTrigger.MANUAL) })
            }
            attemptedAt = nowMs()
            listOutcome = list.outcome
            gate = CliProxyTrigger.AUTOMATIC
            val entries = list.entries ?: return failed()

            val supported = entries.filterIsInstance<CliProxyListEntry.Supported>()
            val known = contained("reading the identities") { store.read().remembered } ?: return notStored()
            val resolved = resolve(supported, known)
            val remembered = known + resolved.associate { it.credentialId to it.identity }
            // A cancelled request does not say that its answer stopped the pass.
            if (halted || stoppedBy != null) {
                contained("storing identities") {
                    store.update { if (it.generation == generation) it.copy(remembered = remembered) else it }
                }
                return failed()
            }
            val accounts = supported.map { entry ->
                val account = entry.listed()
                account.copy(
                    identity = CliProxyAccounts.identityOf(account, remembered[entry.id]),
                    unresolved = CliProxyAccounts.isUnresolved(account, remembered[entry.id]),
                    unconfirmed = CliProxyAccounts.isUnconfirmed(account, remembered[entry.id]),
                )
            }
            val targets = try {
                reconcile(
                    entries, accounts, list.outcome == CliProxyOutcome.COMPLETE, remembered,
                    resolved.associate { it.credentialId to it.plan }, organizations(accounts),
                )
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.w(TAG, "storing the accounts failed: ${e.javaClass.simpleName}")
                return notStored()
            } ?: return emptyList()
            wrote = true

            val outcomes = withContext(requests ?: EmptyCoroutineContext) {
                // A needed sign-in is known from the list and costs no request, so it is stored for all.
                targets.filter { usageOf == null || it.localId in usageOf || it.needsSignIn }
                    .map { async { read(it) } }.awaitAll()
            }.filterNotNull().filter { usageOf == null || it.accountId in usageOf }
            return when {
                halted -> outcomes + failed()
                // Without this, nothing would say why the one account was not read.
                list.outcome == CliProxyOutcome.INCOMPLETE &&
                    usageOf.orEmpty().any { id -> targets.none { it.localId == id } } -> failed()
                else -> outcomes
            }
        }

        private fun failed(because: CliProxyOutcome? = stoppedBy ?: listOutcome): List<SyncOutcome> =
            listOf(SyncOutcome(SERVER_ID, success = false, message = because?.message?.sentence))

        private fun notStored(): List<SyncOutcome> {
            accountsNotStored = true
            return listOf(
                SyncOutcome(SERVER_ID, success = false, message = CLIPROXY_ACCOUNTS_NOT_STORED, accountsNotStored = true),
            )
        }

        private fun reader(entry: CliProxyListEntry.Supported) =
            CliProxyReader(client, checkNotNull(entry.authIndex), entry.provider, nowMs)

        /** Runs [ask]. If [requests] ends meanwhile, what is not answered yet counts as failed. */
        private suspend fun asking(ask: suspend CoroutineScope.() -> Unit) {
            if (requests == null) return coroutineScope(ask)
            try {
                withContext(requests, ask)
            } catch (e: CancellationException) {
                if (requests.isActive) throw e
            }
        }

        /** The identities that had to be asked for and were answered. */
        private suspend fun resolve(
            supported: List<CliProxyListEntry.Supported>,
            known: Map<String, CliProxyRememberedIdentity>,
        ): List<Resolved> {
            val answered = ConcurrentLinkedQueue<Resolved>()
            asking {
                for (entry in supported) {
                    if (!CliProxyAccounts.shouldAskIdentity(entry.listed(), known[entry.id], nowMs())) continue
                    launch { resolve(entry, known[entry.id])?.let(answered::add) }
                }
            }
            return answered.toList()
        }

        private suspend fun resolve(
            entry: CliProxyListEntry.Supported,
            previous: CliProxyRememberedIdentity?,
        ): Resolved? {
            val answer = try {
                reader(entry).fetchIdentity(entry.workspace)
            } catch (e: CancellationException) {
                throw e
            } catch (_: CliProxyHaltException) {
                halted = true
                return null
            } catch (e: Exception) {
                // The account is then grouped with what is known about it.
                identityFailures[entry.id] = e
                return null
            }
            val identity = CliProxyIdentity(entry.provider, answer.email, answer.stableId, answer.workspace)
            val remembered = CliProxyAccounts.remember(entry.listed(), identity, previous, nowMs())
            if (remembered == null) {
                identityFailures[entry.id] = ProviderException.MalformedPayload("The identity answer names no account")
                return null
            }
            return Resolved(entry.id, remembered, answer.plan)
        }

        /** The organizations of the direct Claude rows that could be confused with a listed one. */
        private suspend fun organizations(accounts: List<CliProxyServerAccount>): Map<String, String> {
            val stored = rows.read()
            val asked = CliProxyAccounts.rowsWithoutOrganization(accounts, stored.map { it.row })
                .mapTo(HashSet()) { it.localId }
            val organizations = mutableMapOf<String, String>()
            asking {
                for (entry in stored) {
                    val account = entry.account
                    if (account.localId !in asked) continue
                    val profile = try {
                        syncEngine.readProfile(account)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Exception) {
                        continue
                    }
                    if (!CliProxyAccounts.isProfileOf(entry.row, profile.externalAccountId)) continue
                    profile.attributes[CliProxyAttributes.WORKSPACE]?.let { organizations[account.localId] = it }
                }
            }
            return organizations
        }

        /** Null when the server was changed or removed meanwhile; then nothing is written. */
        private suspend fun reconcile(
            entries: List<CliProxyListEntry>,
            accounts: List<CliProxyServerAccount>,
            complete: Boolean,
            remembered: Map<String, CliProxyRememberedIdentity>,
            plans: Map<String, String?>,
            organizations: Map<String, String>,
        ): List<Target>? = rows.exclusively {
            transactions.inTransaction {
                val document = store.read()
                if (document.generation != generation) return@inTransaction null

                for ((localId, organization) in organizations) {
                    val account = repository.account(localId) ?: continue
                    if (account.isCliProxy || CliProxyAttributes.WORKSPACE in account.attributes) continue
                    repository.saveAccount(
                        account.copy(attributes = account.attributes + (CliProxyAttributes.WORKSPACE to organization)),
                    )
                }

                val stored = rows.read()
                val plan = CliProxyAccounts.reconcile(accounts, complete, stored.map { it.row }, document.removals)
                val accountById = stored.associate { it.account.localId to it.account }
                val entryById = entries.filterIsInstance<CliProxyListEntry.Supported>().associateBy { it.id }

                val unresolved = accounts.filter { it.unresolved }.mapTo(HashSet()) { it.id }
                val targets = plan.groups
                    .filter { it.result == CliProxyGroupResult.ADDED || it.result == CliProxyGroupResult.SYNCED }
                    .map { group ->
                        val entry = entryById.getValue(group.useCredentialId)
                        // The file can hold another account by now, and then its plan is not the row's.
                        val label = if (group.unconfirmed) null else planOf(entry) ?: plans[entry.id]
                        val account = syncedAccount(group, entry, label, group.matchedId?.let(accountById::getValue), nowMs())
                        repository.saveAccount(account)
                        if (!group.needsSignIn && !group.unconfirmed && group.useCredentialId !in unresolved) {
                            // Its usage may not be read in this pass, and nothing else would take the hint back.
                            repository.clearNeededSignIn(account.localId, CliProxyMessage.SIGN_IN_REQUIRED.sentence)
                        }
                        Target(account.localId, entry, group.needsSignIn, group.unconfirmed)
                    }
                for (localId in plan.hiddenLocalIds) {
                    val account = accountById.getValue(localId)
                    if (account.isCliProxyHidden) continue
                    repository.saveAccount(
                        account.copy(attributes = account.attributes + (CliProxyAttributes.HIDDEN to "true")),
                    )
                }

                // Several groups can belong to one row, for example two organizations of an undecided one.
                val direct = plan.groups.filter { it.result == CliProxyGroupResult.DIRECT }
                    .distinctBy { it.matchedId }
                    .map { group ->
                        val row = accountById.getValue(checkNotNull(group.matchedId))
                        CliProxyDirectAccount(
                            id = "direct-${row.localId}",
                            localId = row.localId,
                            provider = row.provider,
                            maskedEmail = masked(group.identity.email) ?: masked(row.email),
                        )
                    }
                val directIds = direct.mapTo(HashSet()) { it.localId }
                val unsupported = entries.filterIsInstance<CliProxyListEntry.Unsupported>().filter { it.enabled }
                    .groupingBy { it.type }.eachCount()
                // Last, because the transaction cannot take it back.
                val listed = targets.mapTo(HashSet()) { it.localId }
                // Visible, but an incomplete list left it out or its file could not be told apart.
                val unread = accountById.values
                    .filter { it.isCliProxy && it.localId !in listed && it.localId !in plan.hiddenLocalIds }
                    .mapTo(HashSet()) { it.localId }
                // Nor does one whose file could not be identified. A hidden one can come back as such.
                val keepsStatus = unread + plan.hiddenLocalIds +
                    targets.filter { it.unconfirmed || it.entry.id in unresolved }.map { it.localId }
                store.update {
                    it.copy(
                        removals = plan.removals,
                        remembered = if (complete) remembered.filterKeys(entryById::containsKey) else remembered,
                        // An account that was not read keeps its status.
                        needsSignIn = it.needsSignIn.intersect(keepsStatus) +
                            targets.filter { target -> target.needsSignIn }.map { target -> target.localId },
                        unread = unread,
                        direct = if (complete) direct else it.direct.filter { old -> old.localId !in directIds } + direct,
                        unsupported = unsupported,
                    )
                }
                targets
            }
        }

        private suspend fun read(target: Target): SyncOutcome? {
            val account = repository.account(target.localId)?.takeIf { it.isCliProxy } ?: return null
            if (target.needsSignIn) {
                val message = CliProxyMessage.SIGN_IN_REQUIRED.sentence
                return syncEngine.recordSignInRequired(account, message, onlyIfCurrent(account.localId))
            }
            val notAsked = when {
                target.unconfirmed -> identityFailures.getValue(target.entry.id)
                account.provider == ProviderId.ANTIGRAVITY &&
                    AntigravityProvider.ATTR_PROJECT_ID !in account.attributes ->
                    ProviderException.CliProxyFailed(CliProxyMessage.PROJECT_MISSING.sentence)
                else -> null
            }
            if (notAsked != null) return syncEngine.recordNotAsked(account, notAsked, onlyIfCurrent(account.localId))
            return try {
                syncEngine.syncRelayed(account, automatic, onlyIfCurrent(account.localId)) {
                    reader(target.entry).fetchUsage(account)
                }
            } catch (_: CliProxyHaltException) {
                halted = true
                null
            }
        }

        /** An answer that arrives after a direct sign-in or a change of the server is not stored. */
        private fun onlyIfCurrent(localId: String): suspend (suspend () -> Unit) -> Unit = { write ->
            rows.exclusively {
                if (store.read().generation == generation && repository.account(localId)?.isCliProxy == true) write()
            }
        }
    }

    // The gate and what is stored

    private suspend fun configured(): CliProxyDocument? =
        contained("reading the server") { store.read() }?.takeIf { it.address != null }

    private suspend fun storedKey(address: CliProxyAddress): String? =
        credentialStore.load(KEY_REFERENCE)?.takeIf { it.providerData[KEY_ADDRESS] == address.base }?.accessToken

    private suspend fun maySend(generation: String, trigger: CliProxyTrigger): Boolean {
        val document = store.read().withUnstored()
        return document.generation == generation && allows(document, trigger)
    }

    /** With the outcome that could not be stored for this server, if there is one. */
    private fun CliProxyDocument.withUnstored(): CliProxyDocument {
        val last = unstored.value?.takeIf { it.generation == generation } ?: return this
        return copy(outcome = last.outcome, checkedAt = last.at)
    }

    /** [document] is one of [withUnstored]. */
    private fun allows(document: CliProxyDocument, trigger: CliProxyTrigger): Boolean =
        CliProxyProtocol.maySend(document.outcome, minutesSince(document), trigger)

    private fun minutesSince(document: CliProxyDocument): Long =
        document.checkedAt?.let { CliProxyProtocol.minutesSince(it, nowMs()) } ?: 0

    private suspend fun record(generation: String, outcome: CliProxyOutcome) = records.withLock {
        val at = nowMs()
        /** The document with the outcome that counts now. One of an older server changes nothing. */
        fun recorded(stored: CliProxyDocument): CliProxyDocument {
            val document = stored.withUnstored()
            val replaces = document.generation == generation &&
                CliProxyProtocol.replacesStored(document.outcome, minutesSince(document), outcome)
            return if (replaces) document.copy(outcome = outcome, checkedAt = at) else document
        }
        if (contained("storing an outcome") { store.update(::recorded) } != null) {
            unstored.value = null
            return@withLock
        }
        // The state may be unreadable too. The request was sent for this generation, so it counts.
        val last = recorded(contained("reading the last outcome") { store.read() } ?: CliProxyDocument(generation))
        val kept = last.outcome
        if (last.generation == generation && kept != null) {
            unstored.value = UnstoredOutcome(generation, kept, last.checkedAt ?: at)
        }
    }

    /**
     * The key is stored with the address it was entered for. Two stores cannot be written in one step,
     * and after a crash in between, the key must not go to the other address.
     *
     * Another server can use the same credential ids for other accounts, so a new address forgets
     * them all. The rows come before the state: a crash in between leaves the old address without
     * ids, which the next list brings back, and never the new address with old ones.
     *
     * Throws and stores nothing when [requests] has ended before it could begin.
     */
    private suspend fun save(address: CliProxyAddress, key: String, outcome: CliProxyOutcome, requests: Job): Boolean =
        rows.exclusively {
            requests.ensureActive()
            // Unknown is not absent: putting nothing back would delete the key of the server that stays.
            // The list tells the two apart.
            val stored = contained("reading the previous key") { listOfNotNull(credentialStore.load(KEY_REFERENCE)) }
                ?: return@exclusively false
            val previous = stored.firstOrNull()
            var forgotten = emptyList<ProviderAccount>()
            val saved = contained("saving the server") {
                credentialStore.save(
                    KEY_REFERENCE,
                    OAuthCredentials(
                        accessToken = key, refreshToken = null, idToken = null, expiresAt = null,
                        providerData = mapOf(KEY_ADDRESS to address.base),
                    ),
                )
                if (store.read().address != address.base) {
                    val synced = repository.allAccounts().filter { it.isCliProxy }
                    transactions.inTransaction {
                        for (account in synced) {
                            repository.saveAccount(account.copy(attributes = account.attributes - CliProxyAttributes.CREDENTIALS))
                        }
                    }
                    forgotten = synced
                }
                store.update { document ->
                    val next = document.copy(
                        generation = UUID.randomUUID().toString(), address = address.base,
                        outcome = outcome, checkedAt = nowMs(),
                    )
                    if (document.address == address.base) next else next.copy(
                        removals = document.removals.map { it.copy(credentialIds = emptyList()) },
                        remembered = emptyMap(), needsSignIn = emptySet(), unread = emptySet(),
                        direct = emptyList(), unsupported = emptyMap(),
                    )
                }
            } != null
            if (!saved) {
                contained("restoring the accounts") {
                    transactions.inTransaction { forgotten.forEach { repository.saveAccount(it) } }
                }
                contained("restoring the previous key") {
                    if (previous == null) credentialStore.delete(KEY_REFERENCE) else credentialStore.save(KEY_REFERENCE, previous)
                }
            }
            saved
        }

    /** Null after a failure of the device's storage. The type is logged, never the message. */
    private suspend fun <T : Any> contained(step: String, action: suspend () -> T?): T? = try {
        action()
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        Log.w(TAG, "$step failed: ${e.javaClass.simpleName}")
        null
    }

    companion object {
        /** Where the management key is in the credential store. */
        const val KEY_REFERENCE = "cliproxy-management-key"

        /** The account id of a [SyncOutcome] that is about the server. */
        const val SERVER_ID = "cliproxy"

        private const val KEY_ADDRESS = "address"

        private const val MINUTE_MS = 60_000L
        private const val TAG = "CliProxySync"
    }
}

/** What the list itself says about a credential. */
private fun CliProxyListEntry.Supported.listed() = CliProxyServerAccount(
    id = id,
    identity = CliProxyIdentity(provider, email, stableId = null, workspace = workspace),
    enabled = enabled,
    needsSignIn = needsSignIn,
    revision = revision,
    project = project,
)

private fun planOf(entry: CliProxyListEntry.Supported): String? = when (entry.provider) {
    ProviderId.CODEX -> planLabel(entry.plan)
    ProviderId.CLAUDE -> ClaudeUsageParser.planFromTier(entry.plan)
    else -> null
}

/** Null also for an address without a masked form, which [maskEmail] would return as it is. */
private fun masked(email: String?): String? = email?.takeIf { it.indexOf('@') > 0 }?.let(::maskEmail)

private fun syncedAccount(
    group: CliProxyGroupPlan,
    entry: CliProxyListEntry.Supported,
    plan: String?,
    existing: ProviderAccount?,
    nowMs: Long,
): ProviderAccount {
    val identity = group.identity
    val providerName = entry.provider.displayName
    return ProviderAccount(
        localId = existing?.localId ?: UUID.randomUUID().toString(),
        provider = entry.provider,
        externalAccountId = existing?.takeIf { it.isCliProxy }?.externalAccountId ?: "cliproxy:${UUID.randomUUID()}",
        email = identity.email,
        // Without a name and an address the label would be the made-up external id.
        displayName = existing?.displayName?.takeUnless { it == providerName }
            ?: providerName.takeIf { identity.email == null },
        plan = plan ?: existing?.plan,
        credentialReference = CLIPROXY_NO_CREDENTIAL,
        createdAt = existing?.createdAt ?: nowMs,
        lastSuccessfulSync = existing?.lastSuccessfulSync,
        attributes = buildMap {
            put(CliProxyAttributes.SOURCE, CliProxyAttributes.SOURCE_CLIPROXY)
            put(CliProxyAttributes.CREDENTIALS, encodeCredentialIds(group.credentialIds))
            identity.stableId?.let { put(CliProxyAttributes.STABLE_ID, it) }
            identity.workspace?.let {
                put(CliProxyAttributes.WORKSPACE, it)
                if (entry.provider == ProviderId.CODEX) put(CodexProvider.ATTR_ACCOUNT_ID, it)
            }
            if (entry.provider == ProviderId.ANTIGRAVITY) {
                group.project?.let { put(AntigravityProvider.ATTR_PROJECT_ID, it) }
            }
        },
    )
}
