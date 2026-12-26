package com.usagelimits.core.cliproxy

import com.usagelimits.core.auth.CredentialStore
import com.usagelimits.core.database.UsageRepository
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.providers.antigravity.AntigravityProvider
import com.usagelimits.providers.codex.CodexProvider
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.Json

/** The account attributes of this feature. Their names are stored. */
internal object CliProxyAttributes {
    const val SOURCE = "source"
    const val SOURCE_CLIPROXY = "cliproxy"
    const val HIDDEN = "cliproxyHidden"
    const val CREDENTIALS = "cliproxyCredentials"

    /** Also on a direct account stored under its address, when its account id is known. */
    const val STABLE_ID = "stableId"

    /** Also on a direct Claude account: the organization. */
    const val WORKSPACE = "workspace"
}

/** The credential reference of every synced account. Nothing is ever stored under it. */
internal const val CLIPROXY_NO_CREDENTIAL = "cliproxy:none"

/** The providers whose accounts can come from a server. */
internal val cliProxyProviders = setOf(ProviderId.CLAUDE, ProviderId.CODEX, ProviderId.XAI, ProviderId.ANTIGRAVITY)

/** Whether the server disabled or dropped this account. Its row stays, and no normal read returns it. */
internal val ProviderAccount.isCliProxyHidden: Boolean
    get() = isCliProxy && attributes[CliProxyAttributes.HIDDEN] == "true"

private val idList = ListSerializer(String.serializer())

internal fun encodeCredentialIds(ids: List<String>): String = Json.encodeToString(idList, ids)

private fun decodeCredentialIds(raw: String?): List<String> = try {
    raw?.let { Json.decodeFromString(idList, it) }.orEmpty()
} catch (_: IllegalArgumentException) {
    emptyList()
}

/** Who the account of a [kind] of row is, as far as the row says it. */
internal fun ProviderAccount.cliProxyIdentity(kind: CliProxyRowKind): CliProxyIdentity = when (kind) {
    CliProxyRowKind.SYNCED -> CliProxyIdentity(
        provider, email, attributes[CliProxyAttributes.STABLE_ID], attributes[CliProxyAttributes.WORKSPACE],
    )
    CliProxyRowKind.DIRECT -> CliProxyIdentity(
        provider = provider,
        email = email,
        stableId = attributes[CliProxyAttributes.STABLE_ID]
            ?: externalAccountId.substringBefore('/').takeIf { provider != ProviderId.CODEX && '@' !in it },
        workspace = when (provider) {
            ProviderId.CODEX -> attributes[CodexProvider.ATTR_ACCOUNT_ID]
            ProviderId.CLAUDE -> attributes[CliProxyAttributes.WORKSPACE]
            else -> null
        },
    )
    CliProxyRowKind.UNSIGNED -> CliProxyIdentity.fromExternalId(provider, externalAccountId)
}

internal class CliProxyStoredRow(val account: ProviderAccount, val row: CliProxyRow)

/** The stored accounts as the matching rules see them, and the one lock for changing them. */
internal class CliProxyRows(
    private val repository: UsageRepository,
    private val credentialStore: CredentialStore,
) {
    private val lock = Mutex()

    /**
     * Runs [block] alone among the reconcile step, direct sign-ins, removals, backup restores and
     * changes to the server. Not reentrant, and never held during a network request. Never taken with
     * the lock of the notifications or a transaction held; the order is written at [CliProxySync].
     * A block that has started runs to its end.
     */
    suspend fun <T> exclusively(block: suspend () -> T): T = lock.withLock { withContext(NonCancellable) { block() } }

    /** Every row, hidden ones too. */
    suspend fun read(): List<CliProxyStoredRow> {
        val references = references()
        return repository.allAccounts().map { CliProxyStoredRow(it, rowOf(it, references)) }
    }

    /**
     * The references with a stored credential, or null when the store cannot be read. Only the names
     * are read, so an entry that cannot be decrypted still counts as a sign-in.
     */
    suspend fun references(): Set<String>? = try {
        credentialStore.references()
    } catch (e: CancellationException) {
        throw e
    } catch (_: Exception) {
        null
    }

    private fun rowOf(account: ProviderAccount, references: Set<String>?): CliProxyRow {
        val kind = when {
            account.isCliProxy -> CliProxyRowKind.SYNCED
            references == null || account.credentialReference in references -> CliProxyRowKind.DIRECT
            else -> CliProxyRowKind.UNSIGNED
        }
        return CliProxyRow(
            localId = account.localId,
            kind = kind,
            externalId = account.externalAccountId,
            label = account.displayName,
            identity = account.cliProxyIdentity(kind),
            credentialIds = if (kind == CliProxyRowKind.SYNCED) {
                decodeCredentialIds(account.attributes[CliProxyAttributes.CREDENTIALS])
            } else {
                emptyList()
            },
            hidden = account.isCliProxyHidden,
            project = account.attributes[AntigravityProvider.ATTR_PROJECT_ID],
        )
    }
}
