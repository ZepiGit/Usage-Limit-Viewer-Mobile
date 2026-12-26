package com.usagelimits.core.cliproxy

import com.usagelimits.core.model.ProviderAccount
import com.usagelimits.core.model.ProviderId
import kotlinx.coroutines.flow.Flow

/**
 * What Settings shows about the CLIProxyAPI server. It never holds the management key or the name
 * of a credential file.
 */
internal data class CliProxyState(
    /** The normalized address, or null when no server is configured. */
    val address: String? = null,
    /** The last outcome that is stored with the server; null before the first one. */
    val outcome: CliProxyOutcome? = null,
    val checkedAt: Long? = null,
    /** Whether requests are held back after a rejected key or during a ban. */
    val held: Boolean = false,
    /** Whether the stored key is gone or cannot be decrypted, so that nothing can be sent. */
    val keyUnavailable: Boolean = false,
    val accounts: List<CliProxyAccountEntry> = emptyList(),
    val unsupported: List<CliProxyUnsupportedType> = emptyList(),
)

internal data class CliProxyAccountEntry(
    val id: String,
    val provider: ProviderId,
    val maskedEmail: String?,
    val status: Status,
    /** Tells entries with the same provider and address apart; see [withNameSuffixes]. */
    val suffix: String? = null,
) {
    enum class Status {
        SYNCED,

        /** Enabled, but the server needs a new sign-in for it. */
        NEEDS_SIGN_IN,

        /** Signed in directly in the app, so that sign-in is used. */
        DIRECT,

        /** Disabled on the server or no longer listed there; hidden in the app. */
        HIDDEN,

        /** Removed in the app; [id] is what [CliProxyService.restoreAccount] takes. */
        REMOVED,
    }
}

/**
 * NAMES of `shared/test-vectors/cliproxy-accounts.json`: entries that would read the same get the end
 * of their workspace or account id. [entries] are all of the page.
 */
internal fun withNameSuffixes(entries: List<Pair<CliProxyAccountEntry, CliProxyIdentity>>): List<CliProxyAccountEntry> {
    fun name(entry: CliProxyAccountEntry) = entry.provider to entry.maskedEmail?.lowercase()
    val counts = entries.groupingBy { name(it.first) }.eachCount()
    return entries.map { (entry, identity) ->
        val id = (identity.workspace ?: identity.stableId)?.takeIf { counts.getValue(name(entry)) > 1 }
        entry.copy(suffix = id?.let { "…" + it.lastCodePoints(4) })
    }
}

private fun String.lastCodePoints(count: Int): String =
    substring(offsetByCodePoints(0, (codePointCount(0, length) - count).coerceAtLeast(0)))

/** Enabled credentials of one type the app cannot read, for example an API key. */
internal data class CliProxyUnsupportedType(val type: String, val count: Int)

/** How connecting a server ended, or another request for its list. */
internal sealed interface CliProxyConnectResult {
    /** The address cannot be used; nothing was sent. */
    data class InvalidAddress(val error: CliProxyAddress.Error) : CliProxyConnectResult

    /** No usable key was entered, or the address changed without a new key; nothing was sent. */
    data object KeyMissing : CliProxyConnectResult

    /** The key holds a character no request can carry; nothing was sent. */
    data object KeyInvalid : CliProxyConnectResult

    /** What the server answered. Address and key are stored only for COMPLETE and INCOMPLETE. */
    data class Answered(val outcome: CliProxyOutcome) : CliProxyConnectResult

    /**
     * The server sent its list and is connected, but the device could not store the accounts. Those
     * that are there stay as they are, and the next pass tries again.
     */
    data object AccountsNotStored : CliProxyConnectResult

    /** The server was removed while this was running. Nothing of it is stored. */
    data object Removed : CliProxyConnectResult

    /** The server accepted the key, but the device could not store it. Nothing changed. */
    data object StorageFailed : CliProxyConnectResult
}

/** The only way the app's screens reach the CLIProxyAPI server. */
internal interface CliProxyService {
    val state: Flow<CliProxyState>

    /** An empty key with an unchanged address tests the stored key. */
    suspend fun connect(address: String, key: String): CliProxyConnectResult

    /** Null when nothing was sent, or when no server is configured or it is removed meanwhile. */
    suspend fun test(): CliProxyConnectResult?

    /** Changes nothing on the server. Ends every request to it that is still running. */
    suspend fun removeServer()

    /** Forgets the removal and asks the server for its list, which ends as in [test]. */
    suspend fun restoreAccount(id: String): CliProxyConnectResult?
}

/** Whether this account is read through the CLIProxyAPI server instead of its own sign-in. */
internal val ProviderAccount.isCliProxy: Boolean
    get() = attributes["source"] == "cliproxy"
