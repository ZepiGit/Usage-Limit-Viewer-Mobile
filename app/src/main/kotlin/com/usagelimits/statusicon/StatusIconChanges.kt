package com.usagelimits.statusicon

import com.usagelimits.core.cliproxy.pinsToStore
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** What can be pinned, from one read: an account that moves between the two sets must be in one of them. */
data class PinIds(
    /** Live usage ids and prefixed credit ids; both count against one limit. */
    val visible: Set<String>,
    /** Accounts a CLIProxyAPI server hides. Their pins stay stored and do not count. */
    val hidden: Set<String> = emptySet(),
)

/**
 * Every change to which accounts have status icons, applied one at a time: stored, then
 * published, before the next change is stored.
 *
 * The status icon step tells "turned on again" and "pinned again" from "unchanged" by what the
 * previous publication showed, so it must see each intermediate value. Two quick taps, off then
 * on, used to be two jobs: the second could store "on" while the first one's publication was still
 * repainting widgets, no status step ever read "off", and an icon the person had swiped away stayed
 * away.
 *
 * A pin change is one account and whether it should be pinned, applied to the list stored at the
 * moment it runs. A change waiting behind another one therefore cannot carry an older list back:
 * pinning C and then unpinning A while a publication runs leaves B and C, not whatever the screen
 * showed when each tap was made.
 *
 * The rules a pin must meet are applied here too, against what is stored and present then: an
 * account that no longer exists is not pinned and drops out of the list, and a fourth pin is
 * refused. Settings normally prevents both; a change that waited in the queue may no longer
 * meet them when it runs.
 */
class StatusIconChanges(
    private val readPinned: suspend () -> List<String>,
    private val writePinned: suspend (List<String>) -> Unit,
    private val writeEnabled: suspend (Boolean) -> Unit,
    private val readPinIds: suspend () -> PinIds,
    private val writeLockScreenVisibility: suspend (Boolean) -> Unit,
    private val forgetAccount: suspend (String) -> Unit,
    /** The publication that follows each stored change: a presentation change. */
    private val publish: suspend () -> Unit,
) {
    private val sequence = Mutex()

    suspend fun setEnabled(enabled: Boolean) = inTurn { writeEnabled(enabled) }

    suspend fun setShowCreditPinsOnLockScreen(show: Boolean) = inTurn { writeLockScreenVisibility(show) }

    /**
     * Pins or unpins [accountId]. Returns false when a pin is refused, because the account is
     * gone or three are pinned already; nothing is stored or published then.
     */
    suspend fun setPinned(accountId: String, pinned: Boolean): Boolean = sequence.withLock {
        val stored = readPinned()
        val ids = readPinIds()
        val next = pinsToStore(stored, ids.visible, ids.hidden, accountId.takeIf { pinned })
            ?: return@withLock false
        writePinned(if (pinned) next else next.filterNot { it == accountId })
        publish()
        true
    }

    /** Releases the pin of an account that was removed, so it no longer counts. */
    suspend fun release(accountId: String) = inTurn { forgetAccount(accountId) }

    private suspend fun inTurn(store: suspend () -> Unit) = sequence.withLock {
        store()
        publish()
    }
}
