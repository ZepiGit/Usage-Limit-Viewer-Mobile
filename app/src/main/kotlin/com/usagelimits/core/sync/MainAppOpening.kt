package com.usagelimits.core.sync

import android.util.Log
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/**
 * Joins process ON_START and the interval's first activity start, in either callback order; an
 * opening also checks for an app update, whose policy decides itself whether to ask the network.
 */
internal class MainAppOpening(
    private val scope: kotlinx.coroutines.CoroutineScope,
    private val claim: suspend () -> Set<String>,
    private val present: (Set<String>) -> Unit,
    private val enqueueSync: () -> Unit,
    private val stopPlayback: () -> Unit,
    /** Asks the release channel once per opening; it decides itself whether to ask the network. */
    private val checkForUpdate: () -> Unit,
) {
    var job: kotlinx.coroutines.Job? = null
        private set
    private var generation = 0L

    private fun open() {
        val current = ++generation
        checkForUpdate()
        val previous = job
        job = scope.launch {
            previous?.join()
            val accounts = try {
                claim()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                // A failed claim is a storage failure at app open. The scope carries no
                // CoroutineExceptionHandler, so before this it killed the process instead of
                // showing the opening screen.
                Log.w("MainAppOpening", "reset confirmations could not be claimed", error)
                null
            }
            if (accounts != null && current == generation) present(accounts)
            enqueueSync()
        }
    }

    fun interrupt() { generation++; stopPlayback() }

    private var foreground = false
    private var firstMain: Boolean? = null
    private var awaitingActivity = false

    fun processStarted() {
        if (foreground) return
        foreground = true
        awaitingActivity = firstMain == null
        if (firstMain == true) open()
        firstMain = null
    }

    fun activityStarted(main: Boolean) {
        if (!foreground) {
            if (firstMain == null) firstMain = main
        } else if (awaitingActivity) {
            awaitingActivity = false
            if (main) open()
        }
    }

    fun processStopped() {
        foreground = false
        firstMain = null
        awaitingActivity = false
        interrupt()
    }
}
