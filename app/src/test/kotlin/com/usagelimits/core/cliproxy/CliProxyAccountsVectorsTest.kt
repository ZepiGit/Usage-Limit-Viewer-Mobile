package com.usagelimits.core.cliproxy

import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.SharedVectors
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * The account rules of a CLIProxyAPI server, proven against the vector file the Swift suite reads
 * too. Every key is required and an unknown one fails, so a renamed key cannot skip a case.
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
        val hidingRule: String,
        val removedRule: String,
        val signInRule: String,
        val externalIdRule: String,
        val restoreRule: String,
        val pinsRule: String,
        val schema: String,
        val identities: List<IdentityCase>,
        val reconcile: List<ReconcileCase>,
        val signIn: List<SignInCase>,
        val restore: List<RestoreCase>,
        val pins: List<PinsCase>,
    )

    @Serializable
    private data class IdentityCase(
        val name: String,
        val credential: Credential,
        val remembered: Remembered?,
        val ask: Boolean,
        val answer: Values?,
        val identity: Values,
    )

    @Serializable
    private data class Credential(
        val id: String,
        val provider: String,
        val email: String?,
        val workspace: String?,
        val needsSignIn: Boolean,
    )

    @Serializable
    private data class Remembered(
        val provider: String,
        val listedEmail: String?,
        val listedWorkspace: String?,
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
    ) {
        fun toAccount() = CliProxyServerAccount(
            id, CliProxyIdentity(providerOf(provider), email, stableId, workspace), enabled, needsSignIn,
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
    ) {
        fun toRow() = CliProxyRow(
            id, kind.model, externalId, label,
            CliProxyIdentity(providerOf(provider), email, stableId, workspace), credentialIds, hidden,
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
    )

    @Serializable
    private enum class Result(val model: CliProxyGroupResult) {
        @SerialName("added") ADDED(CliProxyGroupResult.ADDED),
        @SerialName("synced") SYNCED(CliProxyGroupResult.SYNCED),
        @SerialName("direct") DIRECT(CliProxyGroupResult.DIRECT),
        @SerialName("removed") REMOVED(CliProxyGroupResult.REMOVED),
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
    private data class RestoreCase(val name: String, val backup: Backup, val rows: List<Row>, val row: String?)

    @Serializable
    private data class Backup(val provider: String, val externalId: String, val label: String?)

    @Serializable
    private data class PinsCase(
        val name: String,
        val stored: List<String>,
        val visible: List<String>,
        val hidden: List<String>,
        val pin: String?,
        val expected: List<String>?,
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
        val now = 1_800_000_000_000L
        for (case in vectors.identities.notEmpty("identities")) {
            val credential = case.credential
            val listed = CliProxyServerAccount(
                credential.id,
                CliProxyIdentity(providerOf(credential.provider), credential.email, null, credential.workspace),
                enabled = true,
                needsSignIn = credential.needsSignIn,
            )
            val remembered = case.remembered?.let {
                CliProxyRememberedIdentity(
                    providerOf(it.provider), it.listedEmail, it.listedWorkspace, it.email, it.stableId, it.workspace,
                    resolvedAtMs = now - it.hoursAgo * 3_600_000L,
                )
            }

            assertEquals(case.name, case.ask, CliProxyAccounts.shouldAskIdentity(listed, remembered, now))
            val answered = case.answer?.let {
                CliProxyAccounts.remember(listed, it.toIdentity(credential.provider), remembered, now)
            }
            if (answered != null) assertEquals(case.name, now, answered.resolvedAtMs)
            val identity = CliProxyAccounts.identityOf(listed, answered ?: remembered)
            assertEquals(case.name, case.identity, Values(identity))
        }
    }

    @Test
    fun `reconciling the server list, in any order`() {
        for (case in vectors.reconcile.notEmpty("reconcile")) {
            val server = case.server.map { it.toAccount() }
            val rows = case.rows.map { it.toRow() }
            val removals = case.removed.map { it.toRemoval() }

            val plan = CliProxyAccounts.reconcile(server, case.complete, rows, removals)
            assertEquals(
                case.name,
                case.groups.map { listOf(it.credentials, it.use, it.result.model, it.row, it.needsSignIn) },
                plan.groups.map { listOf(it.credentialIds, it.useCredentialId, it.result, it.matchedId, it.needsSignIn) },
            )
            assertEquals("${case.name}: hidden", case.hidden, plan.hiddenLocalIds)
            assertEquals("${case.name}: removed", case.removedAfter, plan.removals.map { it.id })

            assertEquals(
                "${case.name}: reversed",
                plan,
                CliProxyAccounts.reconcile(server.reversed(), case.complete, rows.reversed(), removals),
            )
        }
    }

    /** The vectors name the matched row or record, but not the values it stores afterwards. */
    @Test
    fun `a matched row follows the server and a matched record only gains`() {
        val listed = CliProxyIdentity(ProviderId.CLAUDE, "new@example.test", "uuid-one", "org-one")
        val server = listOf("b", "a").map { CliProxyServerAccount(it, listed, enabled = true, needsSignIn = false) }
        val old = CliProxyIdentity(ProviderId.CLAUDE, "old@example.test", "uuid-one", null)

        val row = CliProxyRow("r", CliProxyRowKind.SYNCED, "cliproxy:r", null, old, listOf("c", "b"), hidden = false)
        val synced = CliProxyAccounts.reconcile(server, complete = true, listOf(row), emptyList()).groups.single()
        assertEquals("r", synced.matchedId)
        assertEquals(listed, synced.identity)
        assertEquals(listOf("a", "b"), synced.credentialIds)

        val record = CliProxyRemoval("x", old, listOf("c", "b"))
        val removals = CliProxyAccounts.reconcile(server, complete = true, emptyList(), listOf(record)).removals
        assertEquals(
            listOf(CliProxyRemoval("x", old.copy(workspace = "org-one"), listOf("a", "b", "c"))),
            removals,
        )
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
            // A placement always means direct and shown, so the type does not repeat it.
            assertEquals("${case.name}: kind", case.kind, placement?.let { Kind.DIRECT })
            assertEquals("${case.name}: shown", case.hidden, placement?.let { false })
        }
    }

    @Test
    fun `restoring a backup account`() {
        for (case in vectors.restore.notEmpty("restore")) {
            val backup = case.backup
            assertEquals(
                case.name,
                case.row,
                CliProxySignIn.restoreTarget(
                    providerOf(backup.provider), backup.externalId, backup.label, case.rows.map { it.toRow() },
                ),
            )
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
