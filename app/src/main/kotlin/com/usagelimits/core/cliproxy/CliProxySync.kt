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
import com.usagelimits.core.settings.AppSettings
import com.usagelimits.core.sync.SyncEngine
import com.usagelimits.core.sync.SyncOutcome
import com.usagelimits.core.sync.SyncWorker
import com.usagelimits.providers.antigravity.AntigravityProvider
import com.usagelimits.providers.claude.ClaudeUsageParser
import com.usagelimits.providers.codex.CodexProvider
import com.usagelimits.providers.shortDigest
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.transformLatest
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.util.UUID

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
 * waits for it to answer.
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
    private val publish: suspend () -> Unit,
    private val nowMs: () -> Long,
    private val newClient: CliProxyClientFactory,
) : CliProxyService {

    private val passes = Mutex()

    /** The generation whose rejected key or ban could not be stored, so that it still holds. */
    @Volatile
    private var unstoredHold: String? = null

    /** Also set by a pass that sent nothing, which leaves no outcome. */
    @Volatile
    private var attemptedAt: Long? = null

    // State

    override val state: Flow<CliProxyState> = combine(
        store.documents.catch { emit(CliProxyDocument()) },
        repository.observeAllAccounts().catch { emit(emptyList()) },
    ) { document, accounts -> document to accounts }
        .transformLatest<_, CliProxyState> { (document, accounts) ->
            emit(stateOf(document, accounts))
            // The end of a ban changes the state without any write.
            while (document.outcome == CliProxyOutcome.BANNED && !allows(document, CliProxyTrigger.AUTOMATIC)) {
                delay(MINUTE_MS - Math.floorMod(nowMs() - (document.checkedAt ?: 0L), MINUTE_MS))
                emit(stateOf(document, accounts))
            }
        }
        .distinctUntilChanged()

    private fun stateOf(document: CliProxyDocument, accounts: List<ProviderAccount>): CliProxyState {
        if (document.address == null) return CliProxyState()
        val (synced, others) = accounts.partition { it.isCliProxy }
        val directIds = others.mapTo(HashSet()) { it.localId }
        return CliProxyState(
            address = document.address,
            outcome = document.outcome,
            checkedAt = document.checkedAt,
            held = !allows(document, CliProxyTrigger.AUTOMATIC),
            accounts = buildList {
                for (account in synced) {
                    val status = when {
                        account.isCliProxyHidden -> CliProxyAccountEntry.Status.HIDDEN
                        account.localId in document.needsSignIn -> CliProxyAccountEntry.Status.NEEDS_SIGN_IN
                        else -> CliProxyAccountEntry.Status.SYNCED
                    }
                    add(CliProxyAccountEntry(account.localId, account.provider, masked(account.email), status))
                }
                for (account in document.direct) {
                    if (account.localId !in directIds) continue
                    add(
                        CliProxyAccountEntry(
                            account.id, account.provider, account.maskedEmail, CliProxyAccountEntry.Status.DIRECT,
                        ),
                    )
                }
                for (record in document.removals) {
                    add(
                        CliProxyAccountEntry(
                            record.id, record.identity.provider, masked(record.identity.email),
                            CliProxyAccountEntry.Status.REMOVED,
                        ),
                    )
                }
            },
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
        if (entered.any { it !in ' '..'~' }) return CliProxyConnectResult.KeyMissing
        val unchanged = configured()?.address == target.base
        if (entered.isEmpty() && !unchanged) return CliProxyConnectResult.KeyMissing
        // The stored key typed again is a test of it, so that a rejection is stored and holds.
        val stored = if (unchanged) contained("reading the key") { storedKey(target) } else null
        if (entered.isEmpty() || entered == stored) {
            return test()?.let(CliProxyConnectResult::Answered) ?: CliProxyConnectResult.KeyMissing
        }
        return passes.withLock {
            // Nothing is reported: until it is saved, this is not the server the stored outcome is about.
            val list = newClient(target, { entered }, { true }, { }).listAccounts()
            if (list.entries == null) return@withLock CliProxyConnectResult.Answered(list.outcome)
            if (!save(target, entered, list.outcome)) return@withLock CliProxyConnectResult.StorageFailed
            passAndPublish(CliProxyTrigger.MANUAL, list)
            CliProxyConnectResult.Answered(list.outcome)
        }
    }

    /** Null when nothing was sent. */
    override suspend fun test(): CliProxyOutcome? {
        if (configured() == null) return null
        return passes.withLock { passAndPublish(CliProxyTrigger.TEST) }
    }

    override suspend fun removeServer() {
        contained("removing the server") {
            rows.exclusively {
                credentialStore.delete(KEY_REFERENCE)
                val synced = repository.allAccounts().filter { it.isCliProxy }.mapTo(LinkedHashSet()) { it.localId }
                if (synced.isNotEmpty()) {
                    // Before the rows, whose ids a second attempt could no longer find.
                    forgetAccounts(synced)
                    transactions.inTransaction { synced.forEach { repository.deleteAccount(it) } }
                }
                store.update { CliProxyDocument() }
            }
        }
        // Widgets are told, they do not observe: also when the user has left the screen.
        withContext(NonCancellable) { publish() }
    }

    override suspend fun restoreAccount(id: String) {
        contained("restoring an account") {
            rows.exclusively {
                store.update { document -> document.copy(removals = document.removals.filterNot { it.id == id }) }
            }
        } ?: return
        passes.withLock { passAndPublish(CliProxyTrigger.MANUAL) }
    }

    /**
     * Deletes a synced account from the app and remembers that it stays away. Pins and mutes are the
     * caller's to release. False when the account is gone or was signed in directly meanwhile.
     */
    suspend fun removeAccount(localId: String): Boolean = rows.exclusively {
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
    }

    // Passes

    /** The server's part of a refresh. Empty without a server; the caller publishes. */
    suspend fun sync(automatic: Boolean): List<SyncOutcome> =
        refresh(if (automatic) CliProxyTrigger.AUTOMATIC else CliProxyTrigger.MANUAL, only = null)

    suspend fun syncAccount(localId: String): SyncOutcome {
        val outcomes = refresh(CliProxyTrigger.MANUAL, only = localId)
        return outcomes.firstOrNull { it.accountId == localId } ?: outcomes.firstOrNull()
            ?: SyncOutcome(localId, success = false, message = "Account not found")
    }

    /**
     * Whether an automatic trigger that reads only when something is due has to run a pass. It does
     * not depend on there being accounts, because the first ones come with the list. A pass the
     * server stopped changes no account, so the age of the last attempt bounds the synced ones.
     */
    suspend fun isDue(accounts: List<AccountUsage>, syncIntervalMinutes: Int, now: Long): Boolean {
        val document = configured() ?: return false
        if (!allows(document, CliProxyTrigger.AUTOMATIC)) return false
        val last = listOfNotNull(document.checkedAt, attemptedAt).maxOrNull() ?: return true
        val interval = syncIntervalMinutes.coerceAtLeast(AppSettings.MIN_SYNC_INTERVAL_MINUTES) * MINUTE_MS
        if (now - last !in 0 until interval) return true
        val synced = accounts.filter { it.account.isCliProxy }.mapNotNull { usage ->
            usage.snapshot?.let { usage.copy(snapshot = it.copy(lastAttemptAt = maxOf(it.lastAttemptAt, last))) }
        }
        return SyncWorker.cacheNeedsSync(synced, syncIntervalMinutes, now) { repository.backgroundNotBefore(it) }
    }

    private suspend fun refresh(trigger: CliProxyTrigger, only: String?): List<SyncOutcome> = try {
        if (configured() == null) {
            emptyList()
        } else {
            passes.withLock { newPass(trigger)?.execute(only = only) }.orEmpty()
        }
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        // The accounts signed in directly refresh alongside and must not fail with the server.
        Log.w(TAG, "refresh failed: ${e.javaClass.simpleName}")
        listOf(SyncOutcome(SERVER_ID, success = false))
    }

    /** Called with [passes] held. Returns the outcome of the list request, null when none was sent. */
    private suspend fun passAndPublish(trigger: CliProxyTrigger, listed: CliProxyList? = null): CliProxyOutcome? {
        val pass = contained("starting a pass") { newPass(trigger) } ?: return null
        try {
            contained("a pass") { pass.execute(listed) }
        } finally {
            if (pass.wrote) withContext(NonCancellable) { publish() }
        }
        return pass.listOutcome
    }

    private suspend fun newPass(trigger: CliProxyTrigger): Pass? {
        val document = configured() ?: return null
        val address = CliProxyAddress.parse(document.address.orEmpty()) as? CliProxyAddress.Parsed.Valid ?: return null
        return Pass(address.address, document.generation ?: return null, trigger)
    }

    /** The account a visible synced row stands for. Everything sent for it comes from [entry]. */
    private class Target(
        val localId: String,
        val entry: CliProxyListEntry.Supported,
        val needsSignIn: Boolean,
    )

    private class Resolved(val credentialId: String, val identity: CliProxyRememberedIdentity, val plan: String?)

    /** One list request and what follows from it, for one [generation] of the server. */
    private inner class Pass(address: CliProxyAddress, private val generation: String, trigger: CliProxyTrigger) {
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

        private val client = newClient(
            address,
            { storedKey(address) },
            { stoppedBy == null && maySend(generation, gate) },
            { outcome ->
                if (outcome.stopsPass) stoppedBy = outcome
                record(generation, outcome)
            },
        )

        suspend fun execute(listed: CliProxyList? = null, only: String? = null): List<SyncOutcome> {
            attemptedAt = nowMs()
            val list = listed ?: try {
                client.listAccounts()
            } catch (_: CliProxyRefusedException) {
                // In the background, a held server is not a reason to retry.
                if (automatic) return emptyList()
                val document = store.read()
                return failed(because = document.outcome.takeUnless { allows(document, CliProxyTrigger.MANUAL) })
            }
            listOutcome = list.outcome
            gate = CliProxyTrigger.AUTOMATIC
            val entries = list.entries ?: return failed()

            val supported = entries.filterIsInstance<CliProxyListEntry.Supported>()
            val known = store.read().remembered
            val resolved = resolve(supported, known)
            val remembered = known + resolved.associate { it.credentialId to it.identity }
            if (halted) {
                store.update { if (it.generation == generation) it.copy(remembered = remembered) else it }
                return failed()
            }
            val accounts = supported.map { entry ->
                val account = entry.listed()
                account.copy(identity = CliProxyAccounts.identityOf(account, remembered[entry.id]))
            }
            val targets = reconcile(
                entries, accounts, list.outcome == CliProxyOutcome.COMPLETE, remembered,
                resolved.associate { it.credentialId to it.plan }, organizations(accounts),
            ) ?: return emptyList()
            wrote = true

            val outcomes = coroutineScope {
                targets.filter { only == null || it.localId == only }.map { async { read(it) } }.awaitAll()
            }.filterNotNull()
            return if (halted) outcomes + failed() else outcomes
        }

        private fun failed(because: CliProxyOutcome? = stoppedBy ?: listOutcome): List<SyncOutcome> =
            listOf(SyncOutcome(SERVER_ID, success = false, message = because?.message?.sentence))

        private fun reader(entry: CliProxyListEntry.Supported) =
            CliProxyReader(client, checkNotNull(entry.authIndex), entry.provider, nowMs)

        /** The identities that had to be asked for and were answered. */
        private suspend fun resolve(
            supported: List<CliProxyListEntry.Supported>,
            known: Map<String, CliProxyRememberedIdentity>,
        ): List<Resolved> = coroutineScope {
            supported.filter { CliProxyAccounts.shouldAskIdentity(it.listed(), known[it.id], nowMs()) }
                .map { entry -> async { resolve(entry, known[entry.id]) } }
                .awaitAll()
                .filterNotNull()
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
            } catch (_: Exception) {
                // The account is then grouped with what is known about it.
                return null
            }
            val identity = CliProxyIdentity(entry.provider, answer.email, answer.stableId, answer.workspace)
            return CliProxyAccounts.remember(entry.listed(), identity, previous, nowMs())
                ?.let { Resolved(entry.id, it, answer.plan) }
        }

        /** The organizations of the direct Claude rows that cannot be told apart without them. */
        private suspend fun organizations(accounts: List<CliProxyServerAccount>): Map<String, String> {
            val stored = rows.read()
            val ambiguous = CliProxyAccounts.ambiguousClaudeRows(accounts, stored.map { it.row }).map { it.localId }
            return buildMap {
                for (account in stored.map { it.account }.filter { it.localId in ambiguous }) {
                    val profile = try {
                        syncEngine.readProfile(account)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Exception) {
                        continue
                    }
                    if (profile.externalAccountId != account.externalAccountId.substringBefore('/')) continue
                    profile.attributes[CliProxyAttributes.WORKSPACE]?.let { put(account.localId, it) }
                }
            }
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

                val targets = plan.groups
                    .filter { it.result == CliProxyGroupResult.ADDED || it.result == CliProxyGroupResult.SYNCED }
                    .map { group ->
                        val entry = entryById.getValue(group.useCredentialId)
                        val label = planOf(entry) ?: plans[entry.id]
                        val account = syncedAccount(group, entry, label, group.matchedId?.let(accountById::getValue), nowMs())
                        repository.saveAccount(account)
                        Target(account.localId, entry, group.needsSignIn)
                    }
                for (localId in plan.hiddenLocalIds) {
                    val account = accountById.getValue(localId)
                    if (account.isCliProxyHidden) continue
                    repository.saveAccount(
                        account.copy(attributes = account.attributes + (CliProxyAttributes.HIDDEN to "true")),
                    )
                }

                val direct = plan.groups.filter { it.result == CliProxyGroupResult.DIRECT }.map { group ->
                    val row = accountById.getValue(checkNotNull(group.matchedId))
                    // Not the credential id itself, which is a file name on the server.
                    CliProxyDirectAccount(
                        id = "direct-" + shortDigest(group.credentialIds.first()),
                        localId = row.localId,
                        provider = row.provider,
                        maskedEmail = masked(group.identity.email) ?: masked(row.email),
                    )
                }
                val unsupported = entries.filterIsInstance<CliProxyListEntry.Unsupported>().filter { it.enabled }
                    .groupingBy { it.type }.eachCount()
                // Last, because the transaction cannot take it back.
                val listed = targets.mapTo(HashSet()) { it.localId }
                store.update {
                    it.copy(
                        removals = plan.removals,
                        remembered = if (complete) remembered.filterKeys(entryById::containsKey) else remembered,
                        // An account that an incomplete list leaves out keeps its status.
                        needsSignIn = (if (complete) emptySet<String>() else it.needsSignIn - listed) +
                            targets.filter { target -> target.needsSignIn }.map { target -> target.localId },
                        direct = direct,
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
        val document = store.read()
        return document.generation == generation && allows(document, trigger)
    }

    private fun allows(document: CliProxyDocument, trigger: CliProxyTrigger): Boolean =
        (trigger == CliProxyTrigger.TEST || unstoredHold == null || unstoredHold != document.generation) &&
            CliProxyProtocol.maySend(document.outcome, minutesSince(document), trigger)

    private fun minutesSince(document: CliProxyDocument): Long =
        document.checkedAt?.let { CliProxyProtocol.minutesSince(it, nowMs()) } ?: 0

    private suspend fun record(generation: String, outcome: CliProxyOutcome) {
        val stored = contained("storing an outcome") {
            store.update { document ->
                val replaces = document.generation == generation &&
                    CliProxyProtocol.replacesStored(document.outcome, minutesSince(document), outcome)
                if (replaces) document.copy(outcome = outcome, checkedAt = nowMs()) else document
            }
        }
        if (outcome == CliProxyOutcome.COMPLETE || outcome == CliProxyOutcome.INCOMPLETE) {
            unstoredHold = null
        } else if (stored == null && !CliProxyProtocol.maySend(outcome, 0, CliProxyTrigger.AUTOMATIC)) {
            unstoredHold = generation
        }
    }

    /**
     * The key is stored with the address it was entered for. Two stores cannot be written in one step,
     * and after a crash in between, the key must not go to the other address.
     */
    private suspend fun save(address: CliProxyAddress, key: String, outcome: CliProxyOutcome): Boolean =
        rows.exclusively {
            val previous = contained("reading the previous key") { credentialStore.load(KEY_REFERENCE) }
            val saved = contained("saving the server") {
                credentialStore.save(
                    KEY_REFERENCE,
                    OAuthCredentials(
                        accessToken = key, refreshToken = null, idToken = null, expiresAt = null,
                        providerData = mapOf(KEY_ADDRESS to address.base),
                    ),
                )
                store.update { document ->
                    val next = document.copy(
                        generation = UUID.randomUUID().toString(), address = address.base,
                        outcome = outcome, checkedAt = nowMs(),
                    )
                    // Another server can use the same credential ids for other accounts.
                    if (document.address == address.base) next else next.copy(
                        remembered = emptyMap(), needsSignIn = emptySet(), direct = emptyList(),
                        unsupported = emptyMap(),
                    )
                }
            } != null
            if (!saved) {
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
    val project = entry.project ?: existing?.attributes?.get(AntigravityProvider.ATTR_PROJECT_ID)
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
            put(CliProxyAttributes.CREDENTIAL, entry.id)
            put(CliProxyAttributes.CREDENTIALS, encodeCredentialIds(group.credentialIds))
            entry.authIndex?.let { put(CliProxyAttributes.AUTH_INDEX, it) }
            identity.stableId?.let { put(CliProxyAttributes.STABLE_ID, it) }
            identity.workspace?.let {
                put(CliProxyAttributes.WORKSPACE, it)
                if (entry.provider == ProviderId.CODEX) put(CodexProvider.ATTR_ACCOUNT_ID, it)
            }
            if (entry.provider == ProviderId.ANTIGRAVITY && project != null) {
                put(AntigravityProvider.ATTR_PROJECT_ID, project)
            }
        },
    )
}
