package com.usagelimits.feature.settings

import androidx.annotation.StringRes
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import com.usagelimits.R
import com.usagelimits.core.cliproxy.CliProxyAccountEntry
import com.usagelimits.core.cliproxy.CliProxyAddress
import com.usagelimits.core.cliproxy.CliProxyConnectResult
import com.usagelimits.core.cliproxy.CliProxyOutcome
import com.usagelimits.core.cliproxy.CliProxyService
import com.usagelimits.core.cliproxy.CliProxyState
import com.usagelimits.ui.text.cliProxyMessageRes
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** What the user has to know about the last action, mostly why it failed; [hint] says what helps. */
internal data class CliProxyNotice(
    @StringRes val text: Int,
    @StringRes val hint: Int? = null,
    val failure: Boolean = true,
)

/** Null for a complete list, which has nothing to explain. */
internal fun CliProxyOutcome.notice(): CliProxyNotice? = message?.let {
    CliProxyNotice(cliProxyMessageRes(it), R.string.cliproxy_ban_hint.takeIf { this == CliProxyOutcome.BANNED })
}

/**
 * The settings page of the CLIProxyAPI server. It lives as long as the page's back stack entry, so
 * an action survives a rotation. The management key only passes through [connect].
 */
internal class CliProxyViewModel(private val service: CliProxyService) : ViewModel() {
    /** Null until the stored server has been read. */
    val state: StateFlow<CliProxyState?> =
        service.state.stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), null)

    /** Kept here and not in saved state: a typed address can contain a password. */
    var address by mutableStateOf("")

    /** Whether the fields are open while a server is connected. */
    var editing by mutableStateOf(false)
        private set
    var busy by mutableStateOf(false)
        private set
    var notice by mutableStateOf<CliProxyNotice?>(null)
        private set

    fun startEditing(current: String) {
        address = current
        editing = true
        notice = null
    }

    fun stopEditing() {
        address = ""
        editing = false
        notice = null
    }

    /** [keepKey] is called when only the address has to be corrected and nothing was sent. */
    fun connect(key: String, keepKey: () -> Unit) = perform {
        when (val result = service.connect(address, key)) {
            is CliProxyConnectResult.InvalidAddress -> {
                keepKey()
                CliProxyNotice(addressErrorRes(result.error))
            }
            CliProxyConnectResult.KeyInvalid -> CliProxyNotice(R.string.cliproxy_error_key_invalid)
            CliProxyConnectResult.KeyMissing -> CliProxyNotice(R.string.cliproxy_error_key_missing)
            CliProxyConnectResult.StorageFailed -> CliProxyNotice(R.string.cliproxy_error_storage)
            CliProxyConnectResult.Removed -> {
                stopEditing()
                null
            }
            CliProxyConnectResult.AccountsNotStored -> {
                stopEditing()
                CliProxyNotice(R.string.cliproxy_error_accounts_storage)
            }
            is CliProxyConnectResult.Answered -> when (result.outcome) {
                CliProxyOutcome.COMPLETE, CliProxyOutcome.INCOMPLETE -> {
                    stopEditing()
                    null
                }
                else -> result.outcome.notice()
            }
        }
    }

    fun test() = perform {
        val result = service.test()
        val outcome = (result as? CliProxyConnectResult.Answered)?.outcome
        val stored = service.state.first()
        val current = stored.address
        when {
            result == CliProxyConnectResult.AccountsNotStored -> CliProxyNotice(R.string.cliproxy_error_accounts_storage)
            result == null && current != null -> {
                if (!editing) startEditing(current)
                // The page itself says so while the key is known to be unreadable.
                CliProxyNotice(R.string.cliproxy_error_key_unreadable).takeUnless { stored.keyUnavailable }
            }
            // The page already shows the stored outcome. A late failure does not replace a rejected
            // key there, but the user still has to learn how this test ended.
            outcome != stored.outcome -> outcome?.notice()
            else -> null
        }
    }

    fun restore(id: String) = perform {
        val (removed, before) = service.state.first().accounts.partition { it.status == CliProxyAccountEntry.Status.REMOVED }
        val provider = removed.firstOrNull { it.id == id }?.provider
        // Not the whole entry: its suffix can change with the entries beside it.
        val listed = before.mapTo(HashSet()) { it.id to it.status }
        val result = service.restoreAccount(id)
        val (stillRemoved, after) =
            service.state.first().accounts.partition { it.status == CliProxyAccountEntry.Status.REMOVED }
        when {
            stillRemoved.any { it.id == id } -> CliProxyNotice(R.string.cliproxy_error_restore)
            result == CliProxyConnectResult.AccountsNotStored -> CliProxyNotice(R.string.cliproxy_error_accounts_storage)
            // It comes back as a new entry with an id of its own, or a hidden one is shown again.
            after.any { it.provider == provider && (it.id to it.status) !in listed && it.status != CliProxyAccountEntry.Status.HIDDEN } -> null
            else -> CliProxyNotice(R.string.cliproxy_restore_later, failure = false)
        }
    }

    fun removeServer() = perform {
        // Leaving the page halfway must not keep accounts whose key is already gone.
        withContext(NonCancellable) { service.removeServer() }
        if (service.state.first().address != null) {
            CliProxyNotice(R.string.cliproxy_error_remove)
        } else {
            stopEditing()
            null
        }
    }

    private fun perform(action: suspend () -> CliProxyNotice?) {
        if (busy) return
        busy = true
        notice = null
        viewModelScope.launch {
            try {
                notice = action()
            } finally {
                busy = false
            }
        }
    }

    @StringRes
    private fun addressErrorRes(error: CliProxyAddress.Error): Int = when (error) {
        CliProxyAddress.Error.EMPTY -> R.string.cliproxy_error_address_empty
        CliProxyAddress.Error.INVALID -> R.string.cliproxy_error_address_invalid
        CliProxyAddress.Error.INSECURE -> R.string.cliproxy_error_address_insecure
        CliProxyAddress.Error.CREDENTIALS -> R.string.cliproxy_error_address_credentials
    }

    class Factory(private val service: CliProxyService) : ViewModelProvider.Factory {
        @Suppress("UNCHECKED_CAST")
        override fun <T : ViewModel> create(modelClass: Class<T>): T = CliProxyViewModel(service) as T
    }
}
