package com.usagelimits.core.cliproxy

import com.usagelimits.core.model.MAX_PINNED_ACCOUNTS
import com.usagelimits.core.model.ProviderId
import com.usagelimits.providers.shortDigest

/** Where a direct sign-in is stored. The row is direct and visible afterwards. */
internal data class CliProxySignInPlacement(
    /** The row that becomes or stays direct, null for a new one. */
    val localId: String?,
    val externalId: String,
    /** The values of the row afterwards. */
    val identity: CliProxyIdentity,
    /**
     * Unsigned rows that are the same account. They are deleted; their pins, mutes and layouts point
     * to [localId] afterwards.
     */
    val deletedLocalIds: List<String>,
)

/** A usage account of a backup. */
internal data class CliProxyBackupAccount(val provider: ProviderId, val externalId: String, val label: String?)

/** Where a usage account of a backup goes. */
internal sealed interface CliProxyRestoreTarget {
    data class Existing(val localId: String) : CliProxyRestoreTarget

    /** A new row without a sign-in. */
    data object New : CliProxyRestoreTarget

    /** Another member of the same Codex workspace holds its external id, so there is no place for it. */
    data object LeftOut : CliProxyRestoreTarget
}

/** SIGN-IN and RESTORE of `shared/test-vectors/cliproxy-accounts.json`. */
internal object CliProxySignIn {

    /**
     * Which row a direct sign-in belongs to and the external id it is stored under. [externalId] is
     * the plain id the provider gives; when that is an address, the stableId of [signIn] is null.
     * Null means that no free external id can be formed: the sign-in fails and changes nothing.
     */
    fun place(signIn: CliProxyIdentity, externalId: String, rows: List<CliProxyRow>): CliProxySignInPlacement? {
        val subject = CliProxySubject(externalId, signIn, emptyList())
        val candidates = rows.filter { it.identity.provider == signIn.provider }
        val found = find(subject, externalId, candidates)
        var identity = signIn.filledFrom(found?.let { subjectOf(it).identity } ?: signIn)
        // A synced row can be another organization of the same address, and from now on the direct
        // sign-in decides. The read before the next reconcile finds out which one it is.
        if (found?.kind == CliProxyRowKind.SYNCED && signIn.provider == ProviderId.CLAUDE) {
            identity = identity.copy(workspace = signIn.workspace)
        }
        if (found != null && found.kind != CliProxyRowKind.SYNCED) {
            return CliProxySignInPlacement(found.localId, found.externalId, identity, emptyList())
        }

        val others = candidates.filter { it.localId != found?.localId }
        val otherId = (subject.ownDigest ?: subject.email?.let(::shortDigest))?.let { "$externalId/$it" }
        if (found != null && otherId != null) {
            val duplicates = others.filter { it.kind == CliProxyRowKind.UNSIGNED && it.externalId == otherId }
            if (duplicates.isNotEmpty()) {
                return CliProxySignInPlacement(found.localId, otherId, identity, duplicates.map { it.localId })
            }
        }
        val free = listOfNotNull(externalId, otherId).firstOrNull { id -> others.none { it.externalId == id } }
            ?: return null
        return CliProxySignInPlacement(found?.localId, free, identity, emptyList())
    }

    /**
     * Where each usage account of one backup goes, in the order of [accounts]. No row is given twice.
     */
    fun restoreTargets(accounts: List<CliProxyBackupAccount>, rows: List<CliProxyRow>): List<CliProxyRestoreTarget> {
        val targets = arrayOfNulls<CliProxyRestoreTarget>(accounts.size)
        val free = rows.toMutableList()
        val named = accounts.filter { it.provider == ProviderId.CODEX }.mapTo(HashSet()) { it.externalId }
        // Two members can have the same masked address, so a row another account names is not offered.
        fun CliProxyRow.isNamedByAnother(account: CliProxyBackupAccount): Boolean {
            if (account.provider != ProviderId.CODEX || '/' in account.externalId) return false
            return memberDigest(this)?.let { "${account.externalId}/$it" in named } == true
        }
        fun give(index: Int, row: CliProxyRow) {
            targets[index] = CliProxyRestoreTarget.Existing(row.localId)
            free.remove(row)
        }
        // First for all, so that no account takes the row another one names exactly.
        accounts.forEachIndexed { index, account ->
            free.firstOrNull { it.holdsIdOf(account) && !it.isOtherMemberThan(account) && !it.isNamedByAnother(account) }
                ?.let { give(index, it) }
        }
        // The one that says most about itself goes first, or another one could take its row.
        for (index in accounts.indices.sortedBy { restoreRank(accounts[it]) }) {
            if (targets[index] != null) continue
            val account = accounts[index]
            val open = free.filterNot { it.isNamedByAnother(account) }
            val row = sameAccountRow(account, open) ?: syncedRow(account, open)
            when {
                row != null -> give(index, row)
                rows.any { it.holdsIdOf(account) } -> targets[index] = CliProxyRestoreTarget.LeftOut
                else -> targets[index] = CliProxyRestoreTarget.New
            }
        }
        return targets.map { checkNotNull(it) }
    }

    /** Lower goes first: a digest that names the organization or member, then an id, then only an address. */
    private fun restoreRank(account: CliProxyBackupAccount): Int {
        val hasDiscriminator = account.provider == ProviderId.CODEX || account.provider == ProviderId.CLAUDE
        return when {
            hasDiscriminator && hintIn(account.provider, account.externalId) != null -> 0
            !isAddress(account.externalId) -> 1
            else -> 2
        }
    }

    private fun CliProxyRow.holdsIdOf(account: CliProxyBackupAccount): Boolean =
        kind != CliProxyRowKind.SYNCED && identity.provider == account.provider && externalId == account.externalId

    /** Members of a Codex workspace share its id, and then only the address in the label tells them apart. */
    private fun CliProxyRow.isOtherMemberThan(account: CliProxyBackupAccount): Boolean =
        account.provider == ProviderId.CODEX && '/' !in account.externalId &&
            identity.workspace == account.externalId && contradictsMask(maskIn(account.label))

    private fun CliProxyRow.contradictsMask(mask: String?): Boolean {
        if (mask == null) return false
        val email = subjectOf(this).email
        val own = if (email != null) maskOf(email) else maskIn(label) ?: return false
        return own != mask
    }

    /** The direct or unsigned row of the same account under another external id. */
    private fun sameAccountRow(account: CliProxyBackupAccount, rows: List<CliProxyRow>): CliProxyRow? {
        if (account.provider == ProviderId.CODEX) return memberRow(account, rows)
        // The direct sign-in of the others compares the whole external id only, and so does a restore.
        if (account.provider !in cliProxyProviders) return null
        val digest = hintIn(account.provider, account.externalId)
        val candidates = rows.filter { row ->
            // The matching compares a digest with a known organization only.
            val otherDigest = digest != null && row.identity.workspace == null &&
                hintIn(account.provider, row.externalId).let { it != null && it != digest }
            row.kind != CliProxyRowKind.SYNCED && (isAddress(account.externalId) || isAddress(row.externalId)) && !otherDigest
        }
        return matchSubjects(
            listOf(backupSubject(account)), candidates.map(::subjectOf), listOf(CliProxyTier.STABLE_ID, CliProxyTier.EMAIL),
        ).single()?.let(candidates::get)
    }

    private fun memberRow(account: CliProxyBackupAccount, rows: List<CliProxyRow>): CliProxyRow? {
        val workspace = CliProxyIdentity.fromExternalId(account.provider, account.externalId).workspace ?: return null
        val digest = digestIn(account.externalId)
        val mask = maskIn(account.label)
        return rows.singleOrNull { row ->
            if (row.kind == CliProxyRowKind.SYNCED || row.identity.provider != account.provider) return@singleOrNull false
            if (row.identity.workspace != workspace || row.contradictsMask(mask)) return@singleOrNull false
            val ownDigest = memberDigest(row)
            if (digest != null && ownDigest != null) return@singleOrNull digest == ownDigest
            mask != null && mask == (maskOf(subjectOf(row).email) ?: maskIn(row.label))
        }
    }

    /** The digest that names the member of a Codex row, null when nothing says who it is. */
    private fun memberDigest(row: CliProxyRow): String? =
        subjectOf(row).email?.let(::shortDigest) ?: digestIn(row.externalId)

    private fun digestIn(externalId: String): String? = externalId.substringAfter('/', "").ifEmpty { null }

    private fun hintIn(provider: ProviderId, externalId: String): String? =
        digestIn(externalId).takeUnless { isDigestOfItsAddress(provider, externalId) }

    /** A backup account says as much about itself as the unsigned row it would become. */
    private fun backupSubject(account: CliProxyBackupAccount): CliProxySubject = subjectOf(
        CliProxyRow(
            localId = account.externalId,
            kind = CliProxyRowKind.UNSIGNED,
            externalId = account.externalId,
            label = account.label,
            identity = CliProxyIdentity.fromExternalId(account.provider, account.externalId),
            credentialIds = emptyList(),
            hidden = false,
        ),
    )

    private fun syncedRow(account: CliProxyBackupAccount, rows: List<CliProxyRow>): CliProxyRow? {
        val backup = backupSubject(account)
        val tiers = listOf(CliProxyTier.STABLE_ID, CliProxyTier.EMAIL) + CliProxyTier.RESTORED
        return rows.filter { it.kind == CliProxyRowKind.SYNCED }.singleOrNull { row ->
            val subject = subjectOf(row)
            !subject.conflictsWith(backup) && tiers.any { subject.fits(backup, it) }
        }
    }

    /** The first step that finds exactly one row decides. */
    private fun find(signIn: CliProxySubject, externalId: String, rows: List<CliProxyRow>): CliProxyRow? {
        val (synced, stored) = rows.partition { it.kind == CliProxyRowKind.SYNCED }
        var doubt = false

        /** DOUBT. Storing the sign-in in the wrong one of two accounts of an address would mix their usage. */
        fun unlessInDoubt(row: CliProxyRow): CliProxyRow? {
            val subject = subjectOf(row)
            val couldBeOther = rows.any {
                if (it === row) return@any false
                val other = subjectOf(it)
                signIn.fits(other, CliProxyTier.EMAIL) && !signIn.conflictsWith(other) && other.conflictsWith(subject)
            }
            if (couldBeOther) doubt = true
            return row.takeUnless { couldBeOther }
        }
        // Without an account id only the address speaks for a row. Codex rows are told apart by theirs.
        val byAddress = signIn.identity.stableId == null && signIn.identity.provider != ProviderId.CODEX

        // (a)
        fun rowByKey(kind: CliProxyRowKind, alsoUnderId: Boolean = false): CliProxyRow? =
            rows.singleOrNull { it.kind == kind && signIn.fits(keySubject(signIn, it, alsoUnderId), CliProxyTier.KEY) }
                ?.let { if (byAddress && kind != CliProxyRowKind.SYNCED) unlessInDoubt(it) else it }
        rowByKey(CliProxyRowKind.DIRECT)?.let { return it }
        // Only now, or two direct rows of one account would both fit and the sign-in would add a third.
        if (byAddress && signIn.identity.workspace != null) {
            rowByKey(CliProxyRowKind.DIRECT, alsoUnderId = true)?.let { return it }
        }
        rowByKey(CliProxyRowKind.UNSIGNED)?.let { return it }
        rowByKey(CliProxyRowKind.SYNCED)?.let { return it }

        // (b)
        signIn.ownDigest?.let { digest ->
            stored.singleOrNull { it.externalId == "$externalId/$digest" }?.let { return it }
        }
        // (c)
        stored.singleOrNull { it.externalId == externalId && takesPlainRow(signIn, subjectOf(it)) }
            ?.let { if (byAddress) unlessInDoubt(it) else it }
            ?.let { return it }
        // (d) A profile can lack its account id once and name it another time.
        if (signIn.identity.provider != ProviderId.CODEX) {
            val underAddress = stored.filter { isAddress(externalId) || isAddress(it.externalId) }
            val subjects = underAddress.map(::subjectOf)
            fun match(tier: CliProxyTier) = matchSubjects(listOf(signIn), subjects, listOf(tier)).single()
            match(CliProxyTier.STABLE_ID)?.let { return underAddress[it] }
            // The id says more than an address, so an unsigned row leaves the sign-in to the synced one (e) finds.
            val idIsSynced =
                matchSubjects(listOf(signIn), synced.map(::subjectOf), listOf(CliProxyTier.STABLE_ID)).single() != null
            fun rowByAddress(tier: CliProxyTier) = match(tier)?.let(underAddress::get)
                ?.takeUnless { idIsSynced && it.kind == CliProxyRowKind.UNSIGNED }
            rowByAddress(CliProxyTier.RESTORED_ADDRESS)?.let { return it }
            rowByAddress(CliProxyTier.EMAIL)?.let(::unlessInDoubt)?.let { return it }
        }
        // (e)
        val tiers = if (doubt) CliProxyTier.MATCH - CliProxyTier.EMAIL else CliProxyTier.MATCH
        return matchSubjects(listOf(signIn), synced.map(::subjectOf), tiers).single()?.let(synced::get)
    }

    /**
     * A sign-in that names no account id must still find the direct row that has one: one stored under
     * its address, and with [alsoUnderId] any. For the latter the sign-in must know its workspace,
     * because the address can belong to several.
     */
    private fun keySubject(signIn: CliProxySubject, row: CliProxyRow, alsoUnderId: Boolean): CliProxySubject {
        val withoutId = signIn.identity.stableId == null && row.kind == CliProxyRowKind.DIRECT &&
            (alsoUnderId || isAddress(row.externalId))
        if (!withoutId) return subjectOf(row)
        return subjectOf(row.copy(identity = row.identity.copy(stableId = null)))
    }

    private fun isAddress(externalId: String): Boolean = '@' in externalId.substringBefore('/')

    private fun takesPlainRow(signIn: CliProxySubject, row: CliProxySubject): Boolean {
        // Without an address nothing says which member of the workspace signed in.
        val memberUnknown = signIn.identity.provider == ProviderId.CODEX && signIn.email == null
        if (memberUnknown && (row.email != null || row.hintedMask != null || row.hintedDigest != null)) return false
        return !signIn.conflictsWith(row)
    }
}

/**
 * PINS of `shared/test-vectors/cliproxy-accounts.json`: the list to store, or null when the pin is
 * refused and the stored list stays as it is. A null [pin] only drops the pins of accounts that are
 * gone. [visible] and [hidden] hold pin ids, so credit accounts go into [visible] with their prefix.
 */
internal fun pinsToStore(stored: List<String>, visible: Set<String>, hidden: Set<String>, pin: String?): List<String>? {
    val present = stored.filter { it in visible || it in hidden }
    return when {
        pin == null -> present
        pin !in visible -> null
        pin in stored -> stored
        stored.toSet().count { it in visible } >= MAX_PINNED_ACCOUNTS -> null
        else -> present + pin
    }
}
