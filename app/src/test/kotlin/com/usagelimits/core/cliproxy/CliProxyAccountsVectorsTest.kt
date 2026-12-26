package com.usagelimits.core.cliproxy

import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SharedVectors
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * The account rules of a CLIProxyAPI server, proven against the vector file the Swift suite reads
 * too. An unknown key fails, and a missing one unless it is optional, so a renamed key cannot skip a case.
 */
class CliProxyAccountsVectorsTest {

    @Serializable
    private data class VectorFile(
        val description: String,
        val identityRule: String,
        val keyRule: String,
        val conflictRule: String,
        val matchRule: String,
        val rowRule: String,
        val unsignedRule: String,
        val identitiesRule: String,
        val legacyClaudeRule: String,
        val groupRule: String,
        val reconcileRule: String,
        val unresolvedRule: String,
        val hidingRule: String,
        val removedRule: String,
        val signInRule: String,
        val externalIdRule: String,
        val restoreRule: String,
        val pinsRule: String,
        val namesRule: String,
        val schema: String,
        val identities: List<IdentityCase>,
        val reconcile: List<ReconcileCase>,
        val signIn: List<SignInCase>,
        val restore: List<RestoreCase>,
        val restoreAll: List<RestoreAllCase>,
        val pins: List<PinsCase>,
        val names: List<NamesCase>,
        val organizationReads: List<OrganizationReadCase>,
    )

    @Serializable
    private data class IdentityCase(
        val name: String,
        val credential: Credential,
        val remembered: Remembered?,
        val ask: Boolean,
        val answer: Values?,
        val stored: Boolean?,
        val identity: Values,
        val unresolved: Boolean = false,
        val unconfirmed: Boolean = false,
    )

    @Serializable
    private data class Credential(
        val id: String,
        val provider: String,
        val email: String?,
        val workspace: String?,
        val needsSignIn: Boolean,
        val revision: String?,
    )

    @Serializable
    private data class Remembered(
        val provider: String,
        val listedEmail: String?,
        val listedWorkspace: String?,
        val listedRevision: String?,
        val email: String?,
        val stableId: String?,
        val workspace: String?,
        val hoursAgo: Int,
    )

    @Serializable
    private data class Values(val email: String?, val stableId: String?, val workspace: String?) {
        constructor(identity: CliProxyIdentity) : this(identity.email, identity.stableId, identity.workspace)

        fun toIdentity(provider: String) = CliProxyIdentity(providerOf(provider), email, stableId, workspace)
    }

    @Serializable
    private data class Server(
        val id: String,
        val provider: String,
        val email: String?,
        val stableId: String?,
        val workspace: String?,
        val enabled: Boolean,
        val needsSignIn: Boolean,
        val unresolved: Boolean = false,
        val unconfirmed: Boolean = false,
        val project: String? = null,
    ) {
        fun toAccount() = CliProxyServerAccount(
            id, CliProxyIdentity(providerOf(provider), email, stableId, workspace), enabled, needsSignIn,
            project = project, unresolved = unresolved, unconfirmed = unconfirmed,
        )
    }

    @Serializable
    private data class Row(
        val id: String,
        val kind: Kind,
        val provider: String,
        val email: String?,
        val stableId: String?,
        val workspace: String?,
        val credentialIds: List<String>,
        val hidden: Boolean,
        val externalId: String,
        val label: String?,
        val project: String? = null,
    ) {
        fun toRow() = CliProxyRow(
            id, kind.model, externalId, label,
            CliProxyIdentity(providerOf(provider), email, stableId, workspace), credentialIds, hidden, project,
        )
    }

    @Serializable
    private enum class Kind(val model: CliProxyRowKind) {
        @SerialName("direct") DIRECT(CliProxyRowKind.DIRECT),
        @SerialName("synced") SYNCED(CliProxyRowKind.SYNCED),
        @SerialName("unsigned") UNSIGNED(CliProxyRowKind.UNSIGNED),
    }

    @Serializable
    private data class Removed(
        val id: String,
        val provider: String,
        val email: String?,
        val stableId: String?,
        val workspace: String?,
        val credentialIds: List<String>,
    ) {
        fun toRemoval() =
            CliProxyRemoval(id, CliProxyIdentity(providerOf(provider), email, stableId, workspace), credentialIds)
    }

    @Serializable
    private data class Group(
        val credentials: List<String>,
        val use: String,
        val result: Result,
        val row: String?,
        val needsSignIn: Boolean,
        val unconfirmed: Boolean = false,
        val project: String? = null,
        val identity: Values? = null,
    )

    @Serializable
    private enum class Result(val model: CliProxyGroupResult) {
        @SerialName("added") ADDED(CliProxyGroupResult.ADDED),
        @SerialName("synced") SYNCED(CliProxyGroupResult.SYNCED),
        @SerialName("direct") DIRECT(CliProxyGroupResult.DIRECT),
        @SerialName("removed") REMOVED(CliProxyGroupResult.REMOVED),
        @SerialName("kept") KEPT(CliProxyGroupResult.KEPT),
    }

    @Serializable
    private data class ReconcileCase(
        val name: String,
        val complete: Boolean,
        val server: List<Server>,
        val rows: List<Row>,
        val removed: List<Removed>,
        val groups: List<Group>,
        val hidden: List<String>,
        val removedAfter: List<String>,
        val removedRecordsAfter: List<Removed>? = null,
    )

    @Serializable
    private data class OrganizationReadCase(
        val name: String,
        val server: List<Server>,
        val rows: List<Row>,
        val read: List<String>,
    )

    @Serializable
    private data class SignInCase(
        val name: String,
        val provider: String,
        val externalId: String,
        val email: String?,
        val stableId: String?,
        val workspace: String?,
        val rows: List<Row>,
        val row: String?,
        val storedExternalId: String?,
        val kind: Kind?,
        val hidden: Boolean?,
        val identity: Values?,
        val deleted: List<String>,
        val error: Boolean,
    )

    @Serializable
    private data class RestoreCase(val name: String, val backup: Backup, val rows: List<Row>, val row: String?, val leftOut: Boolean)

    @Serializable
    private data class RestoreAllCase(
        val name: String,
        val backups: List<Backup>,
        val rows: List<Row>,
        val expected: List<String?>,
        val leftOut: List<Int>,
    )

    @Serializable
    private data class Backup(val provider: String, val externalId: String, val label: String?) {
        fun toAccount() = CliProxyBackupAccount(providerOf(provider), externalId, label)
    }

    @Serializable
    private data class PinsCase(
        val name: String,
        val stored: List<String>,
        val visible: List<String>,
        val hidden: List<String>,
        val pin: String?,
        val expected: List<String>?,
    )

    @Serializable
    private data class NamesCase(val name: String, val entries: List<NamedEntry>, val suffixes: List<String?>)

    @Serializable
    private data class NamedEntry(
        val provider: String,
        val maskedEmail: String?,
        val workspace: String?,
        val stableId: String?,
    )

    private val vectors = SharedVectors.parse(
        SharedVectors.file("cliproxy-accounts.json").readText(),
        VectorFile.serializer(),
    )

    private fun <T> List<T>.notEmpty(section: String): List<T> {
        require(isNotEmpty()) { "the section $section holds no cases" }
        return this
    }

    @Test
    fun `identities of credentials`() {
        vectors.identities.filter { it.unconfirmed }.notEmpty("unconfirmed identities")
        val now = 1_800_000_000_000L
        for (case in vectors.identities.notEmpty("identities")) {
            val credential = case.credential
            val listed = CliProxyServerAccount(
                credential.id,
                CliProxyIdentity(providerOf(credential.provider), credential.email, null, credential.workspace),
                enabled = true,
                needsSignIn = credential.needsSignIn,
                revision = credential.revision,
            )
            val remembered = case.remembered?.let {
                CliProxyRememberedIdentity(
                    providerOf(it.provider), it.listedEmail, it.listedWorkspace, it.listedRevision, it.email, it.stableId,
                    it.workspace,
                    resolvedAtMs = now - it.hoursAgo * 3_600_000L,
                )
            }

            assertEquals(case.name, case.ask, CliProxyAccounts.shouldAskIdentity(listed, remembered, now))
            val answered = case.answer?.let {
                CliProxyAccounts.remember(listed, it.toIdentity(credential.provider), remembered, now)
            }
            assertEquals("${case.name}: stored", case.stored, if (case.ask) answered != null else null)
            if (answered != null) assertEquals("${case.name}: stored time", now, answered.resolvedAtMs)
            val identity = CliProxyAccounts.identityOf(listed, answered ?: remembered)
            assertEquals(case.name, case.identity, Values(identity))
            assertEquals("${case.name}: unresolved", case.unresolved, CliProxyAccounts.isUnresolved(listed, answered ?: remembered))
            assertEquals("${case.name}: unconfirmed", case.unconfirmed, CliProxyAccounts.isUnconfirmed(listed, answered ?: remembered))
        }
    }

    @Test
    fun `reconciling the server list, in any order`() {
        val cases = vectors.reconcile.notEmpty("reconcile")
        // These keys are optional, so a renamed one would go unnoticed.
        cases.flatMap { it.groups }.mapNotNull { it.identity }.notEmpty("groups with an identity")
        cases.flatMap { it.server }.filter { it.unresolved }.notEmpty("unresolved credentials")
        cases.flatMap { it.server }.filter { it.unconfirmed }.notEmpty("unconfirmed credentials")
        cases.flatMap { it.groups }.filter { it.unconfirmed }.notEmpty("unconfirmed groups")
        cases.flatMap { it.groups }.mapNotNull { it.project }.notEmpty("groups with a project")
        cases.mapNotNull { it.removedRecordsAfter }.notEmpty("removedRecordsAfter")
        for (case in cases) {
            val server = case.server.map { it.toAccount() }
            val rows = case.rows.map { it.toRow() }
            val removals = case.removed.map { it.toRemoval() }

            val plan = CliProxyAccounts.reconcile(server, case.complete, rows, removals)
            assertEquals(
                case.name,
                case.groups.map { listOf(it.credentials, it.use, it.result.model, it.row, it.needsSignIn) },
                plan.groups.map { listOf(it.credentialIds, it.useCredentialId, it.result, it.matchedId, it.needsSignIn) },
            )
            case.groups.zip(plan.groups).forEach { (expected, group) ->
                assertEquals("${case.name}: unconfirmed", expected.unconfirmed, group.unconfirmed)
                assertEquals("${case.name}: project", expected.project, group.project)
                expected.identity?.let { assertEquals("${case.name}: identity", it, Values(group.identity)) }
            }
            assertEquals("${case.name}: hidden", case.hidden, plan.hiddenLocalIds)
            assertEquals("${case.name}: removed", case.removedAfter, plan.removals.map { it.id })
            case.removedRecordsAfter?.let { records ->
                assertEquals("${case.name}: records", records.map { it.toRemoval() }, plan.removals)
            }

            assertEquals(
                "${case.name}: reversed",
                plan.copy(removals = plan.removals.reversed()),
                CliProxyAccounts.reconcile(server.reversed(), case.complete, rows.reversed(), removals.reversed()),
            )
        }
    }

    @Test
    fun `whose organization is read with the direct sign-in`() {
        for (case in vectors.organizationReads.notEmpty("organizationReads")) {
            val read = CliProxyAccounts.rowsWithoutOrganization(case.server.map { it.toAccount() }, case.rows.map { it.toRow() })
            assertEquals(case.name, case.read, read.map { it.localId }.sorted())
        }
    }

    @Test
    fun `signing in directly`() {
        for (case in vectors.signIn.notEmpty("signIn")) {
            val signIn = CliProxyIdentity(providerOf(case.provider), case.email, case.stableId, case.workspace)
            val placement = CliProxySignIn.place(signIn, case.externalId, case.rows.map { it.toRow() })

            assertEquals("${case.name}: error", case.error, placement == null)
            assertEquals("${case.name}: row", case.row, placement?.localId)
            assertEquals("${case.name}: external id", case.storedExternalId, placement?.externalId)
            assertEquals("${case.name}: identity", case.identity, placement?.identity?.let(::Values))
            assertEquals("${case.name}: deleted", case.deleted, placement?.deletedLocalIds.orEmpty())
        }
    }

    private fun target(row: String?, leftOut: Boolean): CliProxyRestoreTarget = when {
        row != null -> CliProxyRestoreTarget.Existing(row)
        leftOut -> CliProxyRestoreTarget.LeftOut
        else -> CliProxyRestoreTarget.New
    }

    @Test
    fun `restoring a backup account`() {
        for (case in vectors.restore.notEmpty("restore")) {
            val rows = case.rows.map { it.toRow() }
            assertEquals(case.name, target(case.row, case.leftOut), CliProxySignIn.restoreTargets(listOf(case.backup.toAccount()), rows).single())
        }
    }

    @Test
    fun `restoring several backup accounts`() {
        for (case in vectors.restoreAll.notEmpty("restoreAll")) {
            val rows = case.rows.map { it.toRow() }
            val expected = case.expected.mapIndexed { index, row -> target(row, index in case.leftOut) }
            assertEquals(case.name, expected, CliProxySignIn.restoreTargets(case.backups.map { it.toAccount() }, rows))
        }
    }

    @Test
    fun `telling entries of the settings page apart`() {
        for (case in vectors.names.notEmpty("names")) {
            val named = withNameSuffixes(case.entries.map {
                val provider = providerOf(it.provider)
                CliProxyAccountEntry("id", provider, it.maskedEmail, CliProxyAccountEntry.Status.SYNCED) to
                    CliProxyIdentity(provider, null, it.stableId, it.workspace)
            })
            assertEquals(case.name, case.suffixes, named.map { it.suffix })
        }
    }

    @Test
    fun `storing pins`() {
        for (case in vectors.pins.notEmpty("pins")) {
            assertEquals(
                case.name,
                case.expected,
                pinsToStore(case.stored, case.visible.toSet(), case.hidden.toSet(), case.pin),
            )
        }
    }
}

private fun providerOf(id: String): ProviderId = requireNotNull(ProviderId.fromId(id)) { "unknown provider $id" }
