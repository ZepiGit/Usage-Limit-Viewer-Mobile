package com.usagelimits.core.cliproxy

import android.content.Context
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.settings.settingsCorruptionHandler
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/** What the app keeps about the CLIProxyAPI server. The management key is not part of it. */
@Serializable
internal data class CliProxyDocument(
    /**
     * New with every saved address or key, null without a server. What a pass learned under one
     * generation is not written under another.
     */
    val generation: String? = null,
    val address: String? = null,
    val outcome: CliProxyOutcome? = null,
    val checkedAt: Long? = null,
    val removals: List<CliProxyRemoval> = emptyList(),
    /** By credential id. */
    val remembered: Map<String, CliProxyRememberedIdentity> = emptyMap(),
    // From here on: the summary of the last list that could be read.
    /** Local ids of the synced accounts the server cannot use without a new sign-in. */
    val needsSignIn: Set<String> = emptySet(),
    /** Local ids of the visible synced accounts that list gave no file for, so they were not read. */
    val unread: Set<String> = emptySet(),
    val direct: List<CliProxyDirectAccount> = emptyList(),
    /** Enabled entries of each type the app cannot read. */
    val unsupported: Map<String, Int> = emptyMap(),
)

/** An account of the server that is signed in directly in the app as [localId]. */
@Serializable
internal data class CliProxyDirectAccount(
    val id: String,
    val localId: String,
    @Serializable(with = ProviderIdSerializer::class) val provider: ProviderId,
    val maskedEmail: String?,
)

private val Context.cliProxyDataStore by preferencesDataStore(
    name = "cliproxy_server",
    corruptionHandler = settingsCorruptionHandler,
)

/**
 * [CliProxyDocument] in a file of its own. The settings are observed by the widgets and copied into
 * backups, and neither may see the server.
 */
internal class CliProxyStore(private val dataStore: DataStore<Preferences>) {
    constructor(context: Context) : this(context.applicationContext.cliProxyDataStore)

    /** One that cannot be read counts as no server, so the user can connect again. */
    val documents: Flow<CliProxyDocument> =
        dataStore.data.map { it.document() ?: CliProxyDocument() }.distinctUntilChanged()

    suspend fun read(): CliProxyDocument = documents.first()

    /** Whether the stored state was readable and names no server. */
    suspend fun saysNoServer(): Boolean = dataStore.data.first().document().let { it != null && it.address == null }

    /** Reads and writes as one step. */
    suspend fun update(change: (CliProxyDocument) -> CliProxyDocument) {
        dataStore.edit { it[DOCUMENT] = json.encodeToString(CliProxyDocument.serializer(), change(it.document() ?: CliProxyDocument())) }
    }

    /** Null when there is something stored that cannot be read. */
    private fun Preferences.document(): CliProxyDocument? {
        val raw = this[DOCUMENT] ?: return CliProxyDocument()
        return try {
            json.decodeFromString(CliProxyDocument.serializer(), raw)
        } catch (_: IllegalArgumentException) {
            null
        }
    }

    private companion object {
        val DOCUMENT = stringPreferencesKey("document")
        val json = Json { ignoreUnknownKeys = true; coerceInputValues = true }
    }
}
