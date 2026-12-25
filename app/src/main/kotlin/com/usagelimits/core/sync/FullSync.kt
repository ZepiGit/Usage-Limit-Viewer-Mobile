package com.usagelimits.core.sync

import com.usagelimits.core.cliproxy.CliProxySync
import com.usagelimits.core.cliproxy.isCliProxy
import com.usagelimits.core.database.UsageRepository
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope

/** A refresh of everything the app reads. The caller publishes afterwards. */
internal class FullSync(
    private val repository: UsageRepository,
    private val usage: SyncEngine,
    private val credits: CreditSyncEngine,
    private val cliProxy: CliProxySync,
) {
    /**
     * The server runs alongside, so one that does not answer delays no other account. While it is
     * still running, [publish] is called for what the other accounts brought.
     */
    suspend fun all(automatic: Boolean = false, publish: suspend () -> Unit): List<SyncOutcome> = coroutineScope {
        val server = async { cliProxy.sync(automatic) }
        val others = usage.syncAll(automatic) + credits.syncAll(automatic)
        // Without a server that part can still be running too, but it brings nothing to wait for.
        if (others.isNotEmpty() && cliProxy.hasServer() && !server.isCompleted) publish()
        others + server.await()
    }

    suspend fun account(accountId: String): SyncOutcome =
        if (repository.account(accountId)?.isCliProxy == true) cliProxy.syncAccount(accountId)
        else usage.syncAccount(accountId)
}
