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
     * The row each usage account of one backup belongs to, or null for a new unsigned row, in the
     * order of [accounts]. No row is given twice.
     */
    fun restoreTargets(accounts: List<CliProxyBackupAccount>, rows: List<CliProxyRow>): List<String?> {
        val targets = arrayOfNulls<String>(accounts.size)
        val free = rows.toMutableList()
        // One that names its organization or member goes first, or a plain id could take its row.
        for (index in accounts.indices.sortedByDescending { '/' in accounts[it].externalId }) {
            val target = restoreTarget(accounts[index], free) ?: continue
            targets[index] = target
            free.removeAll { it.localId == target }
        }
        return targets.asList()
    }

    private fun restoreTarget(account: CliProxyBackupAccount, rows: List<CliProxyRow>): String? {
        val candidates = rows.filter { it.identity.provider == account.provider }
        candidates.firstOrNull { it.kind != CliProxyRowKind.SYNCED && it.externalId == account.externalId }
            ?.let { return it.localId }

        val backup = subjectOf(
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
        val tiers = listOf(CliProxyTier.STABLE_ID, CliProxyTier.EMAIL, CliProxyTier.RESTORED_HINT)
        return candidates.filter { it.kind == CliProxyRowKind.SYNCED }.map(::subjectOf)
            .singleOrNull { row -> !row.conflictsWith(backup) && tiers.any { row.fits(backup, it) } }
            ?.id
    }

    /** The first step that finds exactly one row decides. */
    private fun find(signIn: CliProxySubject, externalId: String, rows: List<CliProxyRow>): CliProxyRow? {
        // (a) The declaration order of the kinds is not the order of the steps.
        for (kind in listOf(CliProxyRowKind.DIRECT, CliProxyRowKind.UNSIGNED, CliProxyRowKind.SYNCED)) {
            rows.singleOrNull { it.kind == kind && signIn.fits(subjectOf(it), CliProxyTier.KEY) }?.let { return it }
        }

        val (synced, stored) = rows.partition { it.kind == CliProxyRowKind.SYNCED }
        // (b)
        signIn.ownDigest?.let { digest ->
            stored.singleOrNull { it.externalId == "$externalId/$digest" }?.let { return it }
        }
        // (c)
        stored.singleOrNull { it.externalId == externalId && takesPlainRow(signIn, subjectOf(it)) }?.let { return it }
        // (d)
        return matchSubjects(listOf(signIn), synced.map(::subjectOf), CliProxyTier.MATCH).single()?.let(synced::get)
    }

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
