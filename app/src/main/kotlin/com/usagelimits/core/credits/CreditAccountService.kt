package com.usagelimits.core.credits

import com.usagelimits.core.auth.CredentialStore
import com.usagelimits.core.auth.OAuthCredentials
import com.usagelimits.core.database.CreditRepository
import com.usagelimits.core.model.CreditAccount
import com.usagelimits.core.model.CreditProviderId
import com.usagelimits.core.model.CreditSnapshot
import com.usagelimits.core.model.ProviderRegion
import com.usagelimits.providers.credits.CreditError
import com.usagelimits.providers.credits.CreditRegistry
import com.usagelimits.providers.shortDigest
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import java.math.BigDecimal

/**
 * Adding, editing and removing credit accounts. The key lives only in the credential store; the
 * Room row names it by reference.
 */
class CreditAccountService(
    private val repository: CreditRepository,
    private val credentials: CredentialStore,
    private val registry: CreditRegistry,
    private val nowMs: () -> Long = System::currentTimeMillis,
) {

    /**
     * Proves the key against the provider, then stores it and the account. A rejected key leaves
     * no account and no stored key. The same key pasted again for the same region and team updates
     * the same account; for another team it is another account.
     */
    suspend fun add(
        provider: CreditProviderId,
        key: String,
        label: String? = null,
        region: ProviderRegion = ProviderRegion.INTL,
        teamId: String? = null,
        lowThreshold: BigDecimal? = null,
    ): CreditAccount {
        val secret = key.trim().ifEmpty { throw CreditError.NoKey() }
        val client = registry.forId(provider) ?: throw CreditError.Unavailable("no client for ${provider.id}")

        val attributes = buildMap {
            if (provider.hasRegion) put(CreditAccount.REGION_KEY, region.id)
            lowThreshold?.takeIf { it.signum() > 0 }?.let { put(CreditAccount.LOW_THRESHOLD_KEY, it.toPlainString()) }
            // A team-scoped xAI key names its team, so the validation call resolves it now rather
            // than at the first sync: a key that names no team and no typed id should fail while
            // the user is looking at the form. Vercel's team id stays the user's choice — its key
            // already names its team, and no Vercel key is sent to x.ai's management API.
            if (provider.acceptsTeamId) {
                val typed = teamId?.trim()?.takeIf { it.isNotEmpty() }
                val resolved = typed ?: if (provider == CreditProviderId.XAI) {
                    registry.xai.resolveTeamId(secret) ?: throw CreditError.TeamIdRequired()
                } else {
                    null
                }
                if (resolved != null) put(CreditAccount.TEAM_ID_KEY, resolved)
            }
        }
        val balances = client.fetchBalances(secret, attributes)

        val scope = if (provider.hasRegion) region else ProviderRegion.INTL
        val computed = accountId(provider, secret, scope, attributes[CreditAccount.TEAM_ID_KEY])
        // An account added before the region and the team counted is filed under the key alone,
        // whatever its region and team. A stored account is this account only when its own region
        // and team give this id: it keeps its id, so its stored key, widget selections and place
        // in the list stay where they are. One that reads another region or team is never
        // replaced; when it holds this id, the new account goes to the unscoped id, where the
        // next add of the same key, region and team finds it again.
        val bare = CreditAccount.idFor(provider, shortDigest(secret))
        val existing = listOf(computed, CreditAccount.unscopedIdFor(computed), bare).firstNotNullOfOrNull { candidate ->
            repository.account(candidate)?.takeIf { accountId(provider, secret, it.region, it.teamId) == computed }
        }
        val id = existing?.id ?: if (repository.account(computed) == null) computed else CreditAccount.unscopedIdFor(computed)
        val reference = existing?.credentialReference ?: CreditAccount.referenceFor(id)
        val existed = existing != null
        val now = nowMs()
        val storedThreshold = existing?.attributes?.get(CreditAccount.LOW_THRESHOLD_KEY)
        val mergedAttributes = if (lowThreshold == null && storedThreshold != null) {
            attributes + (CreditAccount.LOW_THRESHOLD_KEY to storedThreshold)
        } else {
            attributes
        }
        val account = CreditAccount(
            id = id,
            provider = provider,
            label = label?.trim()?.takeIf { it.isNotEmpty() } ?: existing?.label ?: provider.displayName,
            credentialReference = reference,
            attributes = mergedAttributes,
            createdAt = now,
        )
        // The key and the account commit together or not at all, whatever the caller does: a Back
        // press between the two would otherwise leave a key no account names.
        return withContext(NonCancellable) {
            try {
                credentials.save(reference, OAuthCredentials(accessToken = secret, refreshToken = null, idToken = null, expiresAt = null))
                repository.upsert(account, CreditSnapshot(id, balances, fetchedAt = now))
            } catch (e: Exception) {
                // No account names this key now; do not leave it behind. An existing account keeps it.
                if (!existed) credentials.delete(reference)
                throw e
            }
            repository.account(id) ?: account
        }
    }

    suspend fun update(id: String, label: String, lowThreshold: BigDecimal?) {
        val current = repository.account(id) ?: return
        repository.update(id, label.trim().ifEmpty { current.label }, lowThreshold?.takeIf { it.signum() > 0 })
    }

    /** The key goes first: an orphaned row is recoverable, an orphaned key is invisible. */
    suspend fun remove(id: String) {
        val account = repository.account(id) ?: return
        credentials.delete(account.credentialReference)
        repository.remove(id)
    }

    companion object {
        /**
         * The id a credit account with this key, region and team is filed under; see
         * [CreditAccount.idFor]. The Kit computes the same id
         * (`shared/test-vectors/credit-account-identity.json`). An empty team id counts as none.
         */
        internal fun accountId(provider: CreditProviderId, key: String, region: ProviderRegion, teamId: String?): String =
            CreditAccount.idFor(provider, shortDigest(key), region, teamId?.takeIf { it.isNotEmpty() }?.let(::shortDigest))
    }
}
