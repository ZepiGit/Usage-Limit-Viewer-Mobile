package com.usagelimits.core.sync

import com.usagelimits.core.cliproxy.CliProxySync
import com.usagelimits.core.cliproxy.isCliProxy
import com.usagelimits.core.database.UsageRepository
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope

/** A refresh of everything the app reads. The caller publishes once afterwards. */
internal class FullSync(
    private val repository: UsageRepository,
    private val usage: SyncEngine,
    private val credits: CreditSyncEngine,
    private val cliProxy: CliProxySync,
) {
    /** The server runs alongside, so one that does not answer delays no other account. */
    suspend fun all(automatic: Boolean = false): List<SyncOutcome> = coroutineScope {
        val server = async { cliProxy.sync(automatic) }
        usage.syncAll(automatic) + credits.syncAll(automatic) + server.await()
    }

    suspend fun account(accountId: String): SyncOutcome =
        if (repository.account(accountId)?.isCliProxy == true) cliProxy.syncAccount(accountId)
        else usage.syncAccount(accountId)
}
