package com.usagelimits.core.cliproxy

import com.usagelimits.core.auth.CredentialStore
import com.usagelimits.core.auth.OAuthCredentials
import com.usagelimits.core.database.TransactionRunner
import com.usagelimits.core.database.UsageRepository
import com.usagelimits.core.database.WidgetConfigDao
import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.network.ProviderException
import com.usagelimits.providers.ProviderProfile
import com.usagelimits.providers.codex.CodexProvider
import kotlinx.serialization.json.Json
import java.util.UUID

/** Stores a completed sign-in: the account row and its credential together, or neither. */
internal class DirectSignIn(
    private val repository: UsageRepository,
    private val credentialStore: CredentialStore,
    private val rows: CliProxyRows,
    private val transactions: TransactionRunner,
    private val widgets: WidgetConfigDao,
    /** Points the pins, mutes and alert rules of the first ids to the second one. */
    private val replaceAccounts: suspend (Set<String>, String) -> Unit,
    private val nowMs: () -> Long = System::currentTimeMillis,
) {
    /** @throws ProviderException when no free account id is left for this sign-in */
    suspend fun store(provider: ProviderId, profile: ProviderProfile, credentials: OAuthCredentials): ProviderAccount =
        rows.exclusively {
            var added: String? = null
            try {
                transactions.inTransaction {
                    val replaced = mutableSetOf<String>()
                    val account = if (provider in cliProxyProviders) {
                        place(provider, profile, replaced)
                    } else {
                        repository.upsertFromLogin(
                            provider, profile.externalAccountId, profile.email, profile.displayName, profile.plan,
                            profile.attributes,
                        )
                    }
                    val reference = account.credentialReference
                    if (rows.references()?.contains(reference) == false) added = reference
                    // Inside the transaction, so that a failed write leaves the rows as they were.
                    credentialStore.save(reference, credentials)
                    if (replaced.isNotEmpty()) replaceAccounts(replaced, account.localId)
                    account
                }
            } catch (e: Exception) {
                // No row names this credential now.
                added?.let { runCatching { credentialStore.delete(it) } }
                throw e
            }
        }

    private suspend fun place(
        provider: ProviderId,
        profile: ProviderProfile,
        replaced: MutableSet<String>,
    ): ProviderAccount {
        val stored = rows.read()
        val signIn = CliProxyIdentity(
            provider = provider,
            email = profile.email,
            stableId = profile.externalAccountId.takeIf { provider != ProviderId.CODEX && '@' !in it },
            workspace = when (provider) {
                ProviderId.CODEX -> profile.attributes[CodexProvider.ATTR_ACCOUNT_ID]
                ProviderId.CLAUDE -> profile.attributes[CliProxyAttributes.WORKSPACE]
                else -> null
            },
        )
        val placement = CliProxySignIn.place(signIn, profile.externalAccountId, stored.map { it.row })
            ?: throw ProviderException.AmbiguousAccount()

        val existing = stored.firstOrNull { it.account.localId == placement.localId }?.account
        val localId = existing?.localId ?: UUID.randomUUID().toString()
        // Before the row is written, because it may take over the external id of one of these.
        for (id in placement.deletedLocalIds) repository.deleteAccount(id)
        if (placement.deletedLocalIds.isNotEmpty()) {
            replaced += placement.deletedLocalIds
            pointWidgetsTo(localId, replaced)
        }

        val workspaceKey = if (provider == ProviderId.CODEX) CodexProvider.ATTR_ACCOUNT_ID else CliProxyAttributes.WORKSPACE
        val workspace = when (provider) {
            // Not from the placement: the external id of a Codex row can be a user id, which must
            // not be sent as a workspace.
            ProviderId.CODEX -> profile.attributes[workspaceKey] ?: existing?.attributes?.get(workspaceKey)
            // The placement takes no organization from a synced row.
            ProviderId.CLAUDE -> placement.identity.workspace
            else -> null
        }
        // An address as the external id cannot say which account it is, so what is known is kept beside it.
        val stableId = placement.identity.stableId?.takeIf { '@' in placement.externalId.substringBefore('/') }
        val account = ProviderAccount(
            localId = localId,
            provider = provider,
            externalAccountId = placement.externalId,
            email = placement.identity.email,
            displayName = profile.displayName,
            plan = profile.plan,
            credentialReference = existing?.credentialReference?.takeUnless { it == CLIPROXY_NO_CREDENTIAL }
                ?: "${provider.id}_$localId",
            createdAt = existing?.createdAt ?: nowMs(),
            lastSuccessfulSync = existing?.lastSuccessfulSync,
            attributes = buildMap {
                putAll(profile.attributes)
                workspace?.let { put(workspaceKey, it) }
                stableId?.let { put(CliProxyAttributes.STABLE_ID, it) }
            },
        )
        repository.saveAccount(account)
        return account
    }

    private suspend fun pointWidgetsTo(localId: String, replaced: Set<String>) {
        fun current(id: String) = if (id in replaced) localId else id
        for (config in widgets.getAll()) {
            val custom = try {
                Json.decodeFromString<List<String>>(config.customAccountIdsJson)
            } catch (_: IllegalArgumentException) {
                emptyList()
            }
            if (config.accountId !in replaced && custom.none { it in replaced }) continue
            widgets.upsert(
                config.copy(
                    accountId = config.accountId?.let(::current),
                    customAccountIdsJson = Json.encodeToString(custom.map(::current).distinct()),
                ),
            )
        }
    }
}
