package com.usagelimits.core.cliproxy

import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.compareUnicodeScalars
import com.usagelimits.core.model.maskEmail
import com.usagelimits.providers.shortDigest
import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder

/*
 * Which account of a CLIProxyAPI server is which account in the app.
 *
 * The rules are the shared Android/iOS contract in `shared/test-vectors/cliproxy-accounts.json`;
 * names in capitals below are the names used there. Nothing here reads a clock, a store or the
 * network.
 */

/** Who an account is. Null means unknown, and unknown never equals anything. */
@Serializable
internal data class CliProxyIdentity(
    @Serializable(with = ProviderIdSerializer::class) val provider: ProviderId,
    val email: String?,
    /** Claude account.uuid, Antigravity id, xAI user_id. Codex has none. */
    val stableId: String?,
    /** Codex chatgpt_account_id or Claude organization.uuid. */
    val workspace: String?,
) {
    /** These values, and those of [other] where this identity knows none. The email is trimmed. */
    fun filledFrom(other: CliProxyIdentity) = CliProxyIdentity(
        provider = provider,
        email = knownEmail(email) ?: knownEmail(other.email),
        stableId = stableId ?: other.stableId,
        workspace = workspace ?: other.workspace,
    )

    companion object {
        /**
         * What the external id of an unsigned row or a backup account says. Not for a direct Codex
         * row: its external id can be the token's `sub`, so its workspace comes from its attributes.
         */
        fun fromExternalId(provider: ProviderId, externalId: String): CliProxyIdentity {
            val plain = externalId.substringBefore('/')
            val isAddress = '@' in plain
            return CliProxyIdentity(
                provider = provider,
                email = plain.takeIf { isAddress },
                stableId = plain.takeIf { !isAddress && provider != ProviderId.CODEX },
                workspace = plain.takeIf { !isAddress && provider == ProviderId.CODEX },
            )
        }
    }
}

/**
 * One credential of the server. Straight from the list its [identity] holds only what the list
 * says; [CliProxyAccounts.identityOf] gives the one to group and reconcile with.
 */
internal data class CliProxyServerAccount(
    val id: String,
    val identity: CliProxyIdentity,
    val enabled: Boolean,
    val needsSignIn: Boolean,
    /** When the server last wrote the file, as text that is only compared; null is unknown. */
    val revision: String? = null,
    /** The Google project of an Antigravity credential. */
    val project: String? = null,
    /** See [CliProxyAccounts.isUnresolved]. */
    val unresolved: Boolean = false,
    /** See [CliProxyAccounts.isUnconfirmed]. */
    val unconfirmed: Boolean = false,
)

internal enum class CliProxyRowKind {
    /** Has a stored sign-in. */
    DIRECT,

    /** Came from the server. */
    SYNCED,

    /** Restored from a backup, without a stored sign-in. */
    UNSIGNED,
}

/** A stored account. For an unsigned row [identity] is [CliProxyIdentity.fromExternalId]. */
internal data class CliProxyRow(
    val localId: String,
    val kind: CliProxyRowKind,
    val externalId: String,
    val label: String?,
    val identity: CliProxyIdentity,
    val credentialIds: List<String>,
    val hidden: Boolean,
    val project: String? = null,
)

/** The record that keeps an account away which the user removed in the app. */
@Serializable
internal data class CliProxyRemoval(
    val id: String,
    val identity: CliProxyIdentity,
    val credentialIds: List<String>,
)

/** What the app knows about one credential from an earlier identity request. */
@Serializable
internal data class CliProxyRememberedIdentity(
    @Serializable(with = ProviderIdSerializer::class) val provider: ProviderId,
    val listedEmail: String?,
    val listedWorkspace: String?,
    val listedRevision: String? = null,
    val email: String?,
    val stableId: String?,
    val workspace: String?,
    val resolvedAtMs: Long,
)

/** Stores [ProviderId.id], which is the on-disk contract; the generated serializer stores the enum name. */
internal object ProviderIdSerializer : KSerializer<ProviderId> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("com.usagelimits.core.cliproxy.ProviderId", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: ProviderId) = encoder.encodeString(value.id)

    override fun deserialize(decoder: Decoder): ProviderId =
        ProviderId.fromId(decoder.decodeString()) ?: throw SerializationException("unknown provider")
}

internal enum class CliProxyGroupResult {
    ADDED,
    SYNCED,
    DIRECT,
    REMOVED,

    /** Unresolved, and it may be an account the app already has: nothing is added or read for it. */
    KEPT,
}

/** One account of the server, with every credential file that belongs to it. */
internal data class CliProxyGroupPlan(
    /** Sorted by UTF-8 bytes. */
    val credentialIds: List<String>,
    val useCredentialId: String,
    /**
     * For an added or synced group the values the row stores afterwards, for the others what the
     * server knows. A direct row is never changed.
     */
    val identity: CliProxyIdentity,
    val needsSignIn: Boolean,
    /** No usage may be read, because the used file can hold another account by now. */
    val unconfirmed: Boolean,
    /** The Google project to read the usage of, null when nobody knows one. */
    val project: String?,
    val result: CliProxyGroupResult,
    /** The matched row or removal record, null when added or kept. */
    val matchedId: String?,
)

internal data class CliProxyPlan(
    /** In order of their first credential id. */
    val groups: List<CliProxyGroupPlan>,
    /**
     * Every synced row that is hidden afterwards, also those that were hidden before. All other
     * synced rows are visible.
     */
    val hiddenLocalIds: List<String>,
    /** The records that stay, with the values a matched one took over. */
    val removals: List<CliProxyRemoval>,
)

internal object CliProxyAccounts {

    const val IDENTITY_LIFETIME_MS = 24 * 60 * 60 * 1000L

    /** Whether the identity request has to be sent for a credential as the list gives it. */
    fun shouldAskIdentity(
        listed: CliProxyServerAccount,
        remembered: CliProxyRememberedIdentity?,
        nowMs: Long,
    ): Boolean {
        if (!needsIdentity(listed)) return false
        return remembered == null || !isSameCredential(listed, remembered) ||
            listed.revision != remembered.listedRevision ||
            nowMs - remembered.resolvedAtMs !in 0 until IDENTITY_LIFETIME_MS
    }

    private fun needsIdentity(listed: CliProxyServerAccount): Boolean {
        if (!listed.enabled || listed.needsSignIn) return false
        return when (listed.identity.provider) {
            ProviderId.CLAUDE, ProviderId.ANTIGRAVITY, ProviderId.XAI -> true
            ProviderId.CODEX -> knownEmail(listed.identity.email) == null || listed.identity.workspace == null
            else -> false
        }
    }

    /**
     * Whether nobody can say which account this credential is. [remembered] is what is remembered
     * after the requests of this pass, so without an entry for it the request has failed.
     */
    fun isUnresolved(listed: CliProxyServerAccount, remembered: CliProxyRememberedIdentity?): Boolean =
        needsIdentity(listed) && (remembered == null || !isSameCredential(listed, remembered))

    /**
     * Whether the file was written again since [remembered], which is as for [isUnresolved], and
     * nobody could say whether it still holds the same account.
     */
    fun isUnconfirmed(listed: CliProxyServerAccount, remembered: CliProxyRememberedIdentity?): Boolean =
        needsIdentity(listed) && remembered != null && isSameCredential(listed, remembered) &&
            listed.revision != remembered.listedRevision

    /**
     * What to remember after an [answer] to the identity request, or null when the answer counts as
     * failed; then [previous] stays as it is, with its time.
     */
    fun remember(
        listed: CliProxyServerAccount,
        answer: CliProxyIdentity,
        previous: CliProxyRememberedIdentity?,
        nowMs: Long,
    ): CliProxyRememberedIdentity? {
        val provider = listed.identity.provider
        val listedEmail = knownEmail(listed.identity.email)
        val listedWorkspace = listedWorkspace(listed)
        val answeredEmail = knownEmail(answer.email)
        // The one with the same id fills what the answer leaves out.
        var same: CliProxyRememberedIdentity? = null
        if (provider == ProviderId.CODEX) {
            if (listedEmail == null && answeredEmail == null) return null
            if (listedWorkspace == null && answer.workspace == null) return null
        } else {
            if (answer.stableId == null) return null
            val known = previous?.takeIf { isSameCredential(listed, it) && it.stableId == answer.stableId }
            if (known?.listedRevision == listed.revision) {
                same = known
            } else if (provider == ProviderId.CLAUDE && known?.workspace != null && answer.workspace == null) {
                // The file can hold another organization of this account by now, and the entry of the
                // remembered one would take its usage.
                return null
            }
        }
        return CliProxyRememberedIdentity(
            provider = provider,
            listedEmail = listedEmail,
            listedWorkspace = listedWorkspace,
            listedRevision = listed.revision,
            email = answeredEmail ?: same?.email,
            stableId = answer.stableId.takeIf { provider != ProviderId.CODEX },
            workspace = when (provider) {
                ProviderId.CODEX, ProviderId.CLAUDE -> answer.workspace ?: same?.workspace
                else -> null
            },
            resolvedAtMs = nowMs,
        )
    }

    /** The identity a credential is grouped with. The age of [remembered] does not matter here. */
    fun identityOf(listed: CliProxyServerAccount, remembered: CliProxyRememberedIdentity?): CliProxyIdentity {
        val known = remembered?.takeIf { isSameCredential(listed, it) }
        return CliProxyIdentity(
            provider = listed.identity.provider,
            email = knownEmail(listed.identity.email) ?: knownEmail(known?.email),
            stableId = known?.stableId,
            workspace = listedWorkspace(listed) ?: known?.workspace,
        )
    }

    private fun listedWorkspace(listed: CliProxyServerAccount): String? =
        listed.identity.workspace.takeIf { listed.identity.provider == ProviderId.CODEX }

    /** Compares list entries, not identities, so here unknown equals unknown. */
    private fun isSameCredential(listed: CliProxyServerAccount, remembered: CliProxyRememberedIdentity): Boolean =
        listed.identity.provider == remembered.provider &&
            comparedEmail(listed.identity.email) == comparedEmail(remembered.listedEmail) &&
            listedWorkspace(listed) == remembered.listedWorkspace

    /**
     * The direct Claude rows whose organization has to be read with their own sign-in before
     * [reconcile]. One listed organization is enough, because it can be another one than the row's,
     * and [reconcile] would give it to the row by the equal account id.
     */
    fun rowsWithoutOrganization(accounts: List<CliProxyServerAccount>, rows: List<CliProxyRow>): List<CliProxyRow> {
        val listed = groupsOf(accounts).map { it.subject.identity }
            .filter { it.provider == ProviderId.CLAUDE && it.workspace != null }
            .mapNotNullTo(HashSet()) { it.stableId }
        return rows.filter { idWithoutOrganization(it) in listed }
    }

    /**
     * Whether a profile stored under [externalId] is about [row], so that its organization counts. A
     * profile without an account id has its address there.
     */
    fun isProfileOf(row: CliProxyRow, externalId: String): Boolean {
        val subject = subjectOf(row)
        if ('@' in externalId) return comparedEmail(externalId) == subject.email
        return externalId == subject.identity.stableId
    }

    /**
     * GROUP, RECONCILE and UNRESOLVED. [accounts] carry the identities of [identityOf]. A direct
     * Claude row that still has no organization takes no part in the matching if the server lists
     * its account in several.
     */
    fun reconcile(
        accounts: List<CliProxyServerAccount>,
        complete: Boolean,
        rows: List<CliProxyRow>,
        removals: List<CliProxyRemoval>,
    ): CliProxyPlan {
        val groups = groupsOf(accounts)
        val plans = arrayOfNulls<CliProxyGroupPlan>(groups.size)

        /** Matches the groups that are still open and returns the group of each matched candidate id. */
        fun settle(
            candidates: List<CliProxySubject>,
            result: CliProxyGroupResult,
            tiers: List<CliProxyTier> = CliProxyTier.MATCH,
        ): Map<String, Group> {
            val open = groups.indices.filter { plans[it] == null }
            val partners = matchSubjects(open.map { groups[it].subject }, candidates, tiers)
            return buildMap {
                open.forEachIndexed { position, index ->
                    val candidate = partners[position]?.let(candidates::get) ?: return@forEachIndexed
                    plans[index] = groups[index].plan(result, candidate)
                    put(candidate.id, groups[index])
                }
            }
        }

        val ambiguous = ambiguousIn(groups, rows).map(::subjectOf)
            .sortedWith { a, b -> compareUnicodeScalars(a.id, b.id) }
        val ambiguousIds = ambiguous.mapTo(HashSet()) { it.id }
        val direct = rows.filter { it.kind == CliProxyRowKind.DIRECT && it.localId !in ambiguousIds }
        val directSubjects = direct.map(::subjectOf)
        val covered = settle(directSubjects, CliProxyGroupResult.DIRECT).values

        val records = removals.map { CliProxySubject(it.id, it.identity, it.credentialIds) }
        val recordGroups = HashMap<String, List<Group>>()
        settle(records, CliProxyGroupResult.REMOVED).forEach { (id, group) -> recordGroups[id] = listOf(group) }

        // A synced row that fits a group of a direct row is that account, so no other organization
        // of the same address may take it.
        val openKeys = groups.indices.filter { plans[it] == null }.mapNotNullTo(HashSet()) { groups[it].subject.key }
        val synced = rows.filter { it.kind == CliProxyRowKind.SYNCED }.map(::subjectOf).filter { row ->
            row.key in openKeys || covered.none { it.subject.mayBe(row) }
        }
        val shown = settle(synced, CliProxyGroupResult.SYNCED).keys.toMutableSet()

        val unsigned = rows.filter { it.kind == CliProxyRowKind.UNSIGNED }.map(::subjectOf)
        settle(
            unsigned,
            CliProxyGroupResult.SYNCED,
            // First, so that the row that names its organization leaves the other one to the plain row.
            CliProxyTier.RESTORED + CliProxyTier.MATCH,
        )

        val settled = groups.mapIndexed { index, group ->
            plans[index] ?: run {
                // One of these groups is the ambiguous row's own account. Which one is unknown,
                // so none is added.
                val owner = ambiguous.firstOrNull {
                    it.fits(group.subject, CliProxyTier.STABLE_ID) && !it.conflictsWith(group.subject)
                }
                group.plan(if (owner == null) CliProxyGroupResult.ADDED else CliProxyGroupResult.DIRECT, owner)
            }
        }

        // UNRESOLVED. Any of these could be an account the app has, so doubt adds and hides nothing.
        val unresolved = groupsByKey(accounts.filter { it.enabled && it.unresolved }).sortedWith(byFirstCredential)
        val hiddenIds = rows.filter { it.hidden }.mapTo(HashSet()) { it.localId }
        // Before any of the files below is given away, so that their order does not matter.
        val unfound = synced.filter { it.id !in shown && it.id !in hiddenIds }
        val found = unresolved.map { group ->
            val subject = group.subject
            val directRow = directSubjects.singleOrNull(subject::mayBe)
            val record = records.singleOrNull(subject::mayBe)
            // Given to one of these, the file would leave a synced row that may own it to be hidden.
            if ((directRow != null || record != null) &&
                unfound.any { subject.mayBe(it) || subject.mayBeUnnamed(it) }
            ) {
                return@map null
            }
            directRow?.let { return@map group.plan(CliProxyGroupResult.DIRECT, it) }
            record?.let {
                recordGroups[it.id] = recordGroups[it.id].orEmpty() + group
                return@map group.plan(CliProxyGroupResult.REMOVED, it)
            }
            synced.singleOrNull {
                it.id !in shown && subject.isFileOf(it) && !subject.conflictsWith(it)
            }?.let {
                shown += it.id
                return@map group.plan(CliProxyGroupResult.SYNCED, it)
            }
            null
        }
        // Only now, so that the order of the files does not decide what is still unmatched.
        val matched = (plans.asList() + found).mapNotNullTo(HashSet()) { it?.matchedId }
        val (hiddenRows, visibleRows) = rows.filter { it.kind == CliProxyRowKind.SYNCED }.partition { it.hidden }
        val visible = visibleRows.map(::subjectOf) + directSubjects + ambiguous + records
        val known = visible + hiddenRows.map(::subjectOf) + groups.map { it.subject }
        val open = visible.filter { it.id !in matched }
        val restored = unsigned.filter { it.id !in matched }
        val kept = mutableListOf<CliProxySubject>()
        val doubtful = unresolved.zip(found) { group, plan ->
            val subject = group.subject
            when {
                plan != null -> plan
                known.any(subject::isRelativeOf) || open.any(subject::mayBeUnnamed) || restored.any(subject::mayBeRestored) -> {
                    kept += subject
                    group.plan(CliProxyGroupResult.KEPT, null)
                }
                else -> group.plan(CliProxyGroupResult.ADDED, null)
            }
        }

        return CliProxyPlan(
            groups = (settled + doubtful)
                .sortedWith { a, b -> compareUnicodeScalars(a.credentialIds[0], b.credentialIds[0]) },
            hiddenLocalIds = rows
                .filter { it.kind == CliProxyRowKind.SYNCED && it.localId !in shown }
                .filter { row ->
                    if (row.hidden || !complete) return@filter row.hidden
                    val subject = subjectOf(row)
                    kept.none { it.isRelativeOf(subject) || it.mayBeUnnamed(subject) }
                }
                .map { it.localId }
                .sortedWith(::compareUnicodeScalars),
            removals = removals.zip(records).mapNotNull { (record, subject) ->
                // The user brought this account back by signing in to it.
                val owner = (groups + unresolved).filter { subject.mayBe(it.subject) }.singleOrNull()
                if (owner != null && owner in covered) return@mapNotNull null
                recordGroups[record.id].orEmpty().fold(record) { learned, group ->
                    learned.copy(
                        identity = learned.identity.filledFrom(group.subject.identity),
                        credentialIds = (learned.credentialIds + group.credentialIds).distinct()
                            .sortedWith(::compareUnicodeScalars),
                    )
                }
            },
        )
    }

    /** The account id of a direct Claude row whose organization is unknown, else null. */
    private fun idWithoutOrganization(row: CliProxyRow): String? = row.identity.stableId.takeIf {
        row.kind == CliProxyRowKind.DIRECT && row.identity.provider == ProviderId.CLAUDE && row.identity.workspace == null
    }

    private fun ambiguousIn(groups: List<Group>, rows: List<CliProxyRow>): List<CliProxyRow> = rows.filter { row ->
        val stableId = idWithoutOrganization(row) ?: return@filter false
        groups.count {
            it.subject.identity.provider == ProviderId.CLAUDE && it.subject.identity.stableId == stableId
        } > 1
    }

    private val byFirstCredential =
        Comparator<Group> { a, b -> compareUnicodeScalars(a.members[0].id, b.members[0].id) }

    /** Credentials with the same KEY together, those without one alone. */
    private fun groupsByKey(accounts: List<CliProxyServerAccount>): List<Group> {
        val (keyed, single) = accounts.partition { keyOf(it.identity) != null }
        return keyed.groupBy { keyOf(it.identity) }.values.map(::Group) + single.map { Group(listOf(it)) }
    }

    /** GROUP, in order of the first credential id. */
    private fun groupsOf(accounts: List<CliProxyServerAccount>): List<Group> {
        var open = groupsByKey(accounts.filter { it.enabled && !it.unresolved })
        val merged = mutableListOf<Group>()
        for (tier in listOf(CliProxyTier.STABLE_ID, CliProxyTier.EMAIL)) {
            val partners = open.map { group ->
                open.indices.filter {
                    open[it] !== group && group.subject.fits(open[it].subject, tier) &&
                        !group.subject.conflictsWith(open[it].subject)
                }.singleOrNull()
            }
            val rest = mutableListOf<Group>()
            open.forEachIndexed { index, group ->
                val partner = partners[index]
                if (partner == null || partners[partner] != index) {
                    rest += group
                } else if (index < partner) {
                    merged += Group(group.members + open[partner].members)
                }
            }
            open = rest
        }
        return (merged + open).sortedWith(byFirstCredential)
    }

    /** The enabled credentials of one account, never empty. */
    private class Group(accounts: List<CliProxyServerAccount>) {
        val members = accounts.sortedWith { a, b -> compareUnicodeScalars(a.id, b.id) }
        val credentialIds = members.map { it.id }
        private val use = members.firstOrNull { !it.needsSignIn && !it.unconfirmed }
            ?: members.firstOrNull { !it.needsSignIn } ?: members[0]
        private val project = use.project ?: members.firstNotNullOfOrNull { it.project }
        val subject = CliProxySubject(
            id = members[0].id,
            identity = members.fold(use.identity) { known, member -> known.filledFrom(member.identity) },
            credentialIds = credentialIds,
        )

        fun plan(result: CliProxyGroupResult, match: CliProxySubject?) = CliProxyGroupPlan(
            credentialIds = credentialIds,
            useCredentialId = use.id,
            identity = if (result == CliProxyGroupResult.SYNCED && match != null) {
                subject.identity.filledFrom(match.identity)
            } else {
                subject.identity
            },
            // The used credential needs a sign-in only when every one does.
            needsSignIn = use.needsSignIn,
            unconfirmed = use.unconfirmed,
            project = project ?: match?.project?.takeIf { result == CliProxyGroupResult.SYNCED },
            result = result,
            matchedId = match?.id,
        )
    }
}

/** The address as it is stored: trimmed, and null when nothing is left. */
private fun knownEmail(email: String?): String? = email?.trimmed()?.ifEmpty { null }

/** The address as it is compared. */
private fun comparedEmail(email: String?): String? = knownEmail(email)?.lowercase()

/** KEY. With a known [stableId] the [email] is left out; an unknown [workspace] is part of the key. */
internal data class CliProxyKey(
    val provider: ProviderId,
    val stableId: String?,
    val workspace: String?,
    val email: String?,
)

private fun keyOf(identity: CliProxyIdentity): CliProxyKey? {
    val email = if (identity.stableId == null) comparedEmail(identity.email) ?: return null else null
    return CliProxyKey(identity.provider, identity.stableId, identity.workspace, email)
}

internal enum class CliProxyTier {
    KEY,
    STABLE_ID,
    CREDENTIAL,
    EMAIL,

    /** The three extra tiers for unsigned rows; see [RESTORED]. */
    RESTORED_DIGEST,

    /** The digest of a Claude row that is stored under its address and so has no id to compare. */
    RESTORED_ADDRESS,
    RESTORED_MASK;

    companion object {
        /** The four MATCH tiers. */
        val MATCH = listOf(KEY, STABLE_ID, CREDENTIAL, EMAIL)

        /**
         * For unsigned rows before [MATCH]. The digest comes first, because two members of a Codex
         * workspace can have the same masked address, and because a Claude row with an id and one
         * with an address can name the same organization.
         */
        val RESTORED = listOf(RESTORED_DIGEST, RESTORED_ADDRESS, RESTORED_MASK)
    }
}

/** A group, row, record or sign-in as the matching sees it. */
internal class CliProxySubject(
    val id: String,
    val identity: CliProxyIdentity,
    credentialIds: List<String>,
    /** The hints of an unsigned row, null for everything else. */
    val hintedDigest: String? = null,
    /** The masked address in the label. In the matching it counts for Codex only. */
    val hintedMask: String? = null,
    val project: String? = null,
) {
    val key = keyOf(identity)
    val email = comparedEmail(identity.email)
    private val credentialIds = credentialIds.toSet()

    /**
     * The digest that tells accounts with the same plain external id apart, null when the value it
     * is made of is unknown or the provider has none.
     */
    val ownDigest: String? by lazy(LazyThreadSafetyMode.NONE) {
        when (identity.provider) {
            ProviderId.CODEX -> email
            ProviderId.CLAUDE -> identity.workspace
            else -> null
        }?.let(::shortDigest)
    }

    private val ownMask: String? by lazy(LazyThreadSafetyMode.NONE) { maskOf(identity.email) }

    /** CONFLICT, including the extra conflicts of an unsigned row on either side. */
    fun conflictsWith(other: CliProxySubject): Boolean {
        val mine = identity
        val theirs = other.identity
        return mine.provider != theirs.provider ||
            differ(mine.stableId, theirs.stableId) ||
            differ(mine.workspace, theirs.workspace) ||
            (differ(email, other.email) && (mine.stableId == null || theirs.stableId == null)) ||
            contradictsHintsOf(other) || other.contradictsHintsOf(this)
    }

    /** Whether [other] is a candidate in this tier. For the tiers of [CliProxyTier.RESTORED] it is the unsigned row. */
    fun fits(other: CliProxySubject, tier: CliProxyTier): Boolean = when (tier) {
        CliProxyTier.KEY -> same(key, other.key)
        CliProxyTier.STABLE_ID -> same(identity.stableId, other.identity.stableId)
        CliProxyTier.CREDENTIAL -> credentialIds.any { it in other.credentialIds }
        CliProxyTier.EMAIL -> same(email, other.email)
        CliProxyTier.RESTORED_DIGEST -> same(other.hintedDigest, ownDigest) && when (identity.provider) {
            ProviderId.CODEX -> same(identity.workspace, other.identity.workspace)
            ProviderId.CLAUDE -> same(identity.stableId, other.identity.stableId)
            else -> false
        }
        CliProxyTier.RESTORED_ADDRESS -> identity.provider == ProviderId.CLAUDE &&
            other.identity.stableId == null && same(email, other.email) && same(other.hintedDigest, ownDigest)
        CliProxyTier.RESTORED_MASK -> identity.provider == ProviderId.CODEX &&
            same(identity.workspace, other.identity.workspace) && same(other.hintedMask, ownMask)
    }

    /** Whether [other] fits in any MATCH tier and nothing speaks against it. */
    fun mayBe(other: CliProxySubject): Boolean =
        !conflictsWith(other) && CliProxyTier.MATCH.any { fits(other, it) }

    /** Whether both have an address or a credential in common, also if something speaks against it. */
    fun isRelativeOf(other: CliProxySubject): Boolean = identity.provider == other.identity.provider &&
        (fits(other, CliProxyTier.EMAIL) || fits(other, CliProxyTier.CREDENTIAL))

    /**
     * Whether this unresolved file is the one the synced [row] was read from. The name of a file is
     * not enough for a row known by an address or an id: another account can be stored under it.
     */
    fun isFileOf(row: CliProxySubject): Boolean = fits(row, CliProxyTier.CREDENTIAL) &&
        (fits(row, CliProxyTier.EMAIL) || (row.email == null && row.identity.stableId == null))

    /** Whether this unresolved file without an address could be the unmatched [other]. */
    fun mayBeUnnamed(other: CliProxySubject): Boolean = email == null && !conflictsWith(other)

    /** Whether this unresolved file could be the unmatched unsigned [row], which stores no address. */
    fun mayBeRestored(row: CliProxySubject): Boolean = !conflictsWith(row) && !contradictsMaskOf(row)

    private fun contradictsHintsOf(row: CliProxySubject): Boolean =
        (row.hintedDigest != null && differ(row.hintedDigest, ownDigest)) ||
            (row.identity.provider == ProviderId.CODEX && contradictsMaskOf(row))

    private fun contradictsMaskOf(row: CliProxySubject): Boolean =
        row.hintedMask != null && email != null && row.hintedMask != ownMask

    private fun same(a: Any?, b: Any?) = a != null && a == b

    private fun differ(a: String?, b: String?) = a != null && b != null && a != b
}

/**
 * Whether the digest in [externalId] only repeats its address. A Claude sign-in without an
 * organization is stored that way when the plain address is taken, so it names no organization.
 */
internal fun isDigestOfItsAddress(provider: ProviderId, externalId: String): Boolean {
    val plain = externalId.substringBefore('/')
    if (provider != ProviderId.CLAUDE || '@' !in plain || plain.length == externalId.length) return false
    return comparedEmail(plain)?.let(::shortDigest) == externalId.substring(plain.length + 1)
}

/** A row with what its external id and label say about it (rowRule, unsignedRule). */
internal fun subjectOf(row: CliProxyRow): CliProxySubject {
    if (row.kind == CliProxyRowKind.SYNCED) {
        return CliProxySubject(row.localId, row.identity, row.credentialIds, project = row.project)
    }
    val slash = row.externalId.indexOf('/')
    val plain = if (slash < 0) row.externalId else row.externalId.substring(0, slash)
    val unsigned = row.kind == CliProxyRowKind.UNSIGNED
    return CliProxySubject(
        id = row.localId,
        identity = if ('@' in plain) {
            row.identity.copy(email = knownEmail(row.identity.email) ?: plain)
        } else {
            row.identity
        },
        credentialIds = row.credentialIds,
        hintedDigest = if (unsigned && slash >= 0 && !isDigestOfItsAddress(row.identity.provider, row.externalId)) {
            row.externalId.substring(slash + 1)
        } else {
            null
        },
        hintedMask = if (unsigned) maskIn(row.label) else null,
        project = row.project,
    )
}

/**
 * The masked form of an address, as it is compared. [maskEmail] neither trims nor says that an
 * address has none, so both happen here.
 */
internal fun maskOf(email: String?): String? =
    knownEmail(email)?.takeIf { it.indexOf('@') > 0 }?.let(::maskEmail)?.lowercase()

/** A label of the form `a***@example.test`, as it is compared. The first character is a code point. */
internal fun maskIn(label: String?): String? {
    val text = label?.trimmed()
    if (text.isNullOrEmpty() || text[0] == '@') return null
    val marker = "***@"
    val initialEnd = text.offsetByCodePoints(0, 1)
    if (!text.startsWith(marker, initialEnd) || text.length == initialEnd + marker.length) return null
    return text.lowercase()
}

/** MATCH: for each entry of [left] the index of its partner in [right], or null. */
internal fun matchSubjects(
    left: List<CliProxySubject>,
    right: List<CliProxySubject>,
    tiers: List<CliProxyTier>,
): List<Int?> {
    val partners = arrayOfNulls<Int>(left.size)
    val taken = BooleanArray(right.size)
    for (tier in tiers) {
        val candidates = left.mapIndexed { index, entry ->
            if (partners[index] != null) {
                emptyList<Int>()
            } else {
                right.indices.filter { !taken[it] && entry.fits(right[it], tier) && !entry.conflictsWith(right[it]) }
            }
        }
        val suitors = IntArray(right.size)
        for (fitting in candidates) for (index in fitting) suitors[index]++
        // All pairs of a tier are decided on the counts above, before any is taken.
        candidates.forEachIndexed { index, fitting ->
            val partner = fitting.singleOrNull() ?: return@forEachIndexed
            if (suitors[partner] == 1) {
                partners[index] = partner
                taken[partner] = true
            }
        }
    }
    return partners.asList()
}
