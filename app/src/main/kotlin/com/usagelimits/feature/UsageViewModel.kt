package com.usagelimits.feature

import android.content.Context
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import com.usagelimits.core.cliproxy.CliProxySync
import com.usagelimits.core.cliproxy.isCliProxy
import com.usagelimits.core.database.AccountUsage
import com.usagelimits.core.database.overviewOrder
import com.usagelimits.R
import com.usagelimits.core.di.AppContainer
import com.usagelimits.core.model.CreditEntry
import com.usagelimits.core.model.MAX_PINNED_ACCOUNTS
import com.usagelimits.core.model.PercentDisplay
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.Severity
import com.usagelimits.core.model.UsageScope
import com.usagelimits.core.model.UsageWindow
import com.usagelimits.core.model.WindowCategory
import com.usagelimits.core.model.creditAccountId
import com.usagelimits.core.model.creditPinId
import com.usagelimits.core.notifications.AlertPolicy
import com.usagelimits.core.settings.AppSettings
import com.usagelimits.core.settings.AppTheme
import com.usagelimits.core.settings.FigureFont
import com.usagelimits.core.settings.TextFont
import com.usagelimits.core.settings.OverviewCreditLayout
import com.usagelimits.core.settings.OverviewLayout
import com.usagelimits.core.settings.OverviewShowFirst
import com.usagelimits.core.settings.SyncDiagnostics
import com.usagelimits.core.sync.SyncOutcome
import com.usagelimits.core.sync.SyncWorker
import com.usagelimits.core.sync.userMessage
import com.usagelimits.ui.text.storedMessageText
import com.usagelimits.core.network.ProviderException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.NonCancellable
import java.io.IOException

/** A reset event on the Resets timeline. */
data class UpcomingReset(
    val accountId: String,
    val accountLabel: String,
    val provider: ProviderId,
    /**
     * The originating window's id, not its label.
     *
     * Labels are provider display text and repeat freely — Antigravity names a bucket
     * "Weekly" once per quota group — so accountId + label + resetAt is not unique and made a
     * duplicate LazyColumn key, which Compose throws on. Ids are unique per account.
     */
    val windowId: String,
    val windowLabel: String,
    /** With [windowScope], what the screen needs to put an app-chosen [windowLabel] into the user's language. */
    val windowCategory: WindowCategory,
    val windowScope: UsageScope,
    val resetAt: Long,
    val severity: Severity,
)

/**
 * This window's reset time if the Resets timeline lists it at [nowMs], else null. A reset at or
 * before [nowMs] has already happened, and a window without one has nothing to list. iOS applies
 * the same cut (`UpcomingResets.windows`); `shared/test-vectors/upcoming-resets.json` pins both.
 */
internal fun UsageWindow.upcomingResetAt(nowMs: Long): Long? = resetAt?.takeIf { it > nowMs }

/** Everything the screens render. */
data class UsageUiState(
    val accounts: List<AccountUsage> = emptyList(),
    val settings: AppSettings = AppSettings(),
    val isRefreshing: Boolean = false,
    val message: String? = null,
    /** When the background machinery last moved — the Settings diagnostics. */
    val diagnostics: SyncDiagnostics = SyncDiagnostics(),
    /** Prepaid balances, kept apart from the usage accounts. */
    val credits: List<CreditEntry> = emptyList(),
    /** False only before the first repository emission, so an empty list is not read as "no accounts". */
    val loaded: Boolean = true,
    val accountStorageUnreadable: Boolean = false,
    /**
     * Pin changes made but not yet stored, by account id: true to pin, false to unpin. Settings
     * shows them at once, so a toggle does not spring back while earlier changes are published.
     */
    val pendingPins: Map<String, Boolean> = emptyMap(),
    /** A failed latest drop invalidates the optimistic order, even if its snackbar is still up. */
    val orderFailure: Long = 0,
) {
    val accountCount: Int get() = accounts.size

    /**
     * How old a snapshot may be before this screen stops trusting it.
     *
     * Derived from the interval the user chose rather than fixed, because at the three-hour
     * setting the app offers, a fixed hour marks every account stale permanently.
     */
    val staleAfterMs: Long get() = Severity.staleAfterMs(settings.syncIntervalMinutes)

    /**
     * The accounts in Overview's selected order at [nowMs], the one All accounts widgets use too
     * (ADR 0004). [accounts] keeps the stored order for pins and the other consumers.
     */
    fun overviewAccountsAt(nowMs: Long): List<AccountUsage> = accounts.overviewOrder(settings.accountsManuallyOrdered, nowMs)

    /** Newest data wins for the "last updated" line — it describes the screen as a whole. */
    val lastUpdated: Long?
        get() = accounts.mapNotNull { it.measurementAt }.maxOrNull()

    fun overallSeverityAt(nowMs: Long): Severity =
        accounts.mapNotNull { it.snapshot?.severityAt(nowMs, staleAfterMs) }.maxOrNull()
            ?: Severity.STALE

    /** Chronological reset timeline of the resets still ahead at [nowMs]. */
    fun upcomingResets(nowMs: Long): List<UpcomingReset> =
        accounts.flatMap { usage ->
            usage.snapshot?.windows.orEmpty().mapNotNull { window ->
                val resetAt = window.upcomingResetAt(nowMs) ?: return@mapNotNull null
                UpcomingReset(
                    accountId = usage.account.localId,
                    accountLabel = usage.account.label,
                    provider = usage.account.provider,
                    windowId = window.id,
                    windowLabel = window.label,
                    windowCategory = window.category,
                    windowScope = window.scope,
                    resetAt = resetAt,
                    severity = window.severity,
                )
            }
        }.sortedBy { it.resetAt }
}

/**
 * Shared state for every screen.
 *
 * One view model rather than four: all four tabs project the same cache, and splitting it
 * would mean four collectors over the same Flow and four ways for them to disagree about
 * refresh state.
 */
class UsageViewModel internal constructor(
    private val container: AppContainer,
    private val appContext: Context,
    scope: CoroutineScope,
) : ViewModel(scope) {
    constructor(container: AppContainer, appContext: Context) :
        this(container, appContext, CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate))

    private val refreshing = MutableStateFlow(false)
    private val transientMessage = MutableStateFlow<String?>(null)
    private val orderFailure = MutableStateFlow(0L)

    /** The latest pin request per account not yet done; see [UsageUiState.pendingPins]. */
    private val pinRequests = MutableStateFlow<Map<String, PinRequest>>(emptyMap())

    val state: StateFlow<UsageUiState> = combine(
        combine(container.repository.observeAccountUsageRead(), container.creditRepository.observeEntries()) { read, credits ->
            read to credits
        },
        container.settingsStore.settings,
        refreshing,
        combine(transientMessage, orderFailure) { message, failure -> message to failure },
        combine(container.settingsStore.diagnostics, pinRequests) { diagnostics, pending -> diagnostics to pending.mapValues { it.value.pinned } },
    ) { (read, credits), settings, isRefreshing, (message, failure), (diagnostics, pending) ->
        UsageUiState(read.accounts, settings, isRefreshing, message, diagnostics, credits,
            accountStorageUnreadable = read.unreadable, pendingPins = pending, orderFailure = failure)
    }.stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), UsageUiState(loaded = false))

    private val _resetCreditInFlight = MutableStateFlow<String?>(null)

    /** Account id whose reset credit is currently being spent, for a per-card spinner. */
    val resetCreditInFlight: StateFlow<String?> = _resetCreditInFlight.asStateFlow()

    fun setProviderIcon(provider: ProviderId, iconId: String) {
        viewModelScope.launch {
            try {
                container.settingsStore.setProviderIcon(provider.id, iconId)
                container.publication.presentationChanged()
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { transientMessage.value = appContext.getString(R.string.message_icon_save_failed) }
        }
    }

    fun retryAccountStorage() { container.repository.retryAccountRead() }

    private val orderMutex = Mutex()
    private var latestOrder = 0L

    fun reorderAccounts(idsInOrder: List<String>) = saveOrder(idsInOrder)

    fun setAutomaticAccountOrder() = saveOrder(null)

    private fun saveOrder(ids: List<String>?) {
        val request = ++latestOrder
        viewModelScope.launch(start = CoroutineStart.UNDISPATCHED) {
            // Leaving the screen must not cancel a queued drop or its widget update.
            withContext(NonCancellable) {
                orderMutex.withLock {
                    try {
                        if (ids == null) container.settingsStore.setAccountsManuallyOrdered(false)
                        else storeManualOrder(ids)
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        if (latestOrder == request) orderFailure.value = request
                        transientMessage.value = appContext.getString(R.string.message_order_save_failed)
                        return@withLock
                    }
                    container.publication.presentationChanged()
                }
            }
        }
    }

    private suspend fun storeManualOrder(ids: List<String>) {
        var enabledManualOrder = false
        try {
            container.transactions.inTransaction {
                container.repository.reorderAccounts(ids)
                if (!container.settingsStore.settings.first().accountsManuallyOrdered) {
                    container.settingsStore.setAccountsManuallyOrdered(true)
                    enabledManualOrder = true
                }
            }
        } catch (error: Exception) {
            // Room can fail to commit after DataStore has already saved the preference.
            if (enabledManualOrder) container.settingsStore.setAccountsManuallyOrdered(false)
            throw error
        }
    }

    // One dispatcher boundary around the entire pass, including the comparison and its
    // non-cancellable final publication. No dispatch gap between an early publish and its record.
    private suspend fun <T> manualRefresh(pass: suspend (publish: suspend () -> Unit) -> T): T =
        withContext(Dispatchers.Default) {
            SyncWorker.reconcileForManualRefresh(appContext, container.settingsStore.settings)
            SyncWorker.publishingPass(container, SyncWorker.cachedState(container), pass)
        }

    fun refresh() {
        if (state.value.accountStorageUnreadable) {
            retryAccountStorage()
            return
        }
        if (refreshing.value) return
        viewModelScope.launch {
            refreshing.value = true
            try {
                val results = manualRefresh { publish -> container.fullSync.all(publish = publish) }
                val (server, outcomes) = results.partition { it.accountId == CliProxySync.SERVER_ID }
                val failures = outcomes.count { !it.success }
                val notStored = server.firstOrNull { it.accountsNotStored }
                transientMessage.value = when {
                    notStored != null -> serverFailure(notStored)
                    failures == 0 && server.isNotEmpty() -> serverFailure(server.first())
                    outcomes.isEmpty() -> null
                    failures == 0 -> null
                    failures == outcomes.size -> appContext.getString(R.string.message_refresh_failed)
                    else -> appContext.getString(R.string.message_refresh_partly_failed, failures, outcomes.size)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                // A settings read, a provider read or the cache write can fail before any outcome
                // was recorded. That must not kill the process, as an uncaught failure in
                // viewModelScope would.
                transientMessage.value = appContext.getString(R.string.message_refresh_failed)
            } finally {
                refreshing.value = false
            }
        }
    }

    /** A failure of the CLIProxyAPI server itself, which no account shows. */
    private fun serverFailure(outcome: SyncOutcome): String =
        outcome.message?.let { storedMessageText(appContext.resources, it) }
            ?: appContext.getString(R.string.message_refresh_failed)

    fun refreshAccount(accountId: String) {
        if (state.value.accountStorageUnreadable) {
            retryAccountStorage()
            return
        }
        if (refreshing.value) return
        viewModelScope.launch {
            refreshing.value = true
            try {
                val outcome = manualRefresh { publish -> container.fullSync.account(accountId, publish) }
                if (outcome.accountId == CliProxySync.SERVER_ID) transientMessage.value = serverFailure(outcome)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                // A settings or cache read can fail before syncAccount had anything to record.
                // viewModelScope has no CoroutineExceptionHandler, so an uncaught failure here
                // killed the process.
                transientMessage.value = appContext.getString(R.string.message_refresh_failed)
            } finally {
                refreshing.value = false
            }
        }
    }

    /**
     * Spends one Codex reset credit, then immediately re-syncs.
     *
     * Only ever reached from a confirmed dialog. The re-sync is what makes the result visible:
     * both the quota windows and the remaining credit count change server-side.
     */
    fun consumeResetCredit(accountId: String) {
        if (_resetCreditInFlight.value != null) return
        viewModelScope.launch {
            _resetCreditInFlight.value = accountId
            try {
                val outcome = withContext(Dispatchers.Default) {
                    val account = container.repository.account(accountId) ?: return@withContext null
                    // It has no sign-in in the app to spend a credit with.
                    if (account.isCliProxy) return@withContext null
                    val provider = container.providerRegistry.forId(account.provider) ?: return@withContext null
                    if (!account.provider.supportsResetCredits) return@withContext null

                    val credentials = container.syncEngine.validCredentials(account)
                    provider.consumeResetCredit(account, credentials)

                    // The spend has HAPPENED at the provider from here on. The follow-up sync is
                    // what makes it visible, and it can fail on its own — and when it does, the
                    // message must not say "applied" over a card still showing the pre-spend quota
                    // and an unspent-looking credit, or the user will try again.
                    container.syncEngine.syncAccount(account).also { container.publication.cacheMoved() }
                } ?: return@launch
                transientMessage.value = if (outcome.success) {
                    appContext.getString(R.string.message_reset_applied)
                } else {
                    appContext.getString(R.string.message_reset_requested)
                }
            } catch (e: CancellationException) {
                // Not a failure, and not ours to swallow: the credit may already be spent, and
                // the next sync will show whatever the provider did.
                throw e
            } catch (e: ProviderException) {
                transientMessage.value = storedMessageText(appContext.resources, e.userMessage())
            } catch (e: Exception) {
                transientMessage.value = appContext.getString(R.string.message_reset_failed)
            } finally {
                _resetCreditInFlight.value = null
            }
        }
    }

    /** Renames a credit account and sets or clears its own low-balance figure. */
    fun updateCredit(id: String, label: String, lowThreshold: java.math.BigDecimal?) {
        viewModelScope.launch {
            try {
                container.creditAccounts.update(id, label, lowThreshold)
                container.publication.presentationChanged()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                transientMessage.value = appContext.getString(R.string.message_changes_save_failed)
            }
        }
    }

    /** Deletes the key from this device and the account with it. Not cancellable once begun. */
    fun removeCredit(id: String) {
        viewModelScope.launch {
            withContext(NonCancellable) {
                try {
                    container.notificationPublisher.removeCredit(id, container.creditAccounts::remove)
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    transientMessage.value = appContext.getString(R.string.message_credit_remove_failed)
                    return@withContext
                }
                releaseRemovedAccount(creditPinId(id))
            }
        }
    }

    fun removeAccount(accountId: String) {
        viewModelScope.launch {
            // Not cancellable once begun. The screen that owns this scope is the one the user
            // leaves right after tapping "remove", and a cancellation between the row's
            // deletion and the widget refresh left the home screen showing the account that
            // was just removed — widgets do not observe the database, they are told.
            withContext(NonCancellable) {
                try {
                    // Hidden ones too: a pass can hide the account between the tap and this read.
                    val account = container.repository.allAccounts().firstOrNull { it.localId == accountId }
                        ?: return@withContext
                    if (account.isCliProxy) {
                        // Without a credential there is nothing else to delete. False means that it
                        // was signed in directly meanwhile, so it stays.
                        check(container.cliProxySync.removeAccount(accountId))
                        releaseRemovedAccount(accountId)
                        return@withContext
                    }
                    // Under the same lock a refresh holds, which this did not take before. A
                    // refresh checks that the reference still exists and then writes the rotated
                    // pair back; a delete landing between those two steps was undone by the write,
                    // and the account the user removed kept a live credential in the keystore with
                    // no row naming it. Each store call is atomic on its own — it is the SEQUENCE
                    // that has to be serialised, so sign-out and refresh share one lock.
                    container.syncEngine.withCredentialLock(account.credentialReference) {
                        // Credentials go first: if this crashed between the two, an orphaned
                        // account row is recoverable, an orphaned credential is not visible to
                        // the user at all.
                        // Together, so that no CLIProxyAPI pass or sign-in sees the row without its
                        // credential and takes it over.
                        container.cliProxyRows.exclusively {
                            check(container.repository.account(accountId)?.isCliProxy != true)
                            container.credentialStore.delete(account.credentialReference)
                            container.repository.deleteAccount(accountId)
                        }
                    }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: Exception) {
                    // A failing keystore delete leaves the account row in place. Telling the user
                    // is the recovery: they can retry the removal, whereas before this the
                    // uncaught exception killed the process with the account still present.
                    transientMessage.value = appContext.getString(R.string.message_account_remove_failed)
                    return@withContext
                }
                releaseRemovedAccount(accountId)
            }
        }
    }

    /** Serialize preference cleanup with pin changes. Widget scopes stay fixed to the deleted ID. */
    private suspend fun releaseRemovedAccount(id: String) {
        try {
            container.statusIconChanges.release(id)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // Repaint even if the pin and alert preferences could not be removed.
            transientMessage.value = appContext.getString(R.string.message_account_remove_cleanup_failed)
            container.publication.presentationChanged()
        }
    }

    private fun launchSettingsChange(change: suspend () -> Unit) {
        viewModelScope.launch {
            try {
                change()
            } catch (_: IOException) {
                transientMessage.value = appContext.getString(R.string.message_changes_save_failed)
            }
        }
    }

    fun setSyncInterval(minutes: Int) {
        launchSettingsChange {
            withContext(NonCancellable) {
                container.settingsStore.setSyncInterval(minutes)
                // Read the persisted choice during scheduling so an older caller cannot undo it.
                SyncWorker.scheduleBackgroundSync(appContext)
            }
            // Staleness uses this interval at render time, so repaint widgets when it changes.
            container.publication.presentationChanged()
        }
    }

    /** Silences one account, or lets it speak again. */
    fun setAccountNotifications(accountId: String, enabled: Boolean) {
        launchSettingsChange {
            container.settingsStore.setAccountNotifications(accountId, enabled)
        }
    }

    fun setAppTheme(theme: AppTheme) {
        launchSettingsChange { container.settingsStore.setAppTheme(theme) }
    }

    fun setTextFont(font: TextFont) {
        launchSettingsChange { container.settingsStore.setTextFont(font) }
    }

    fun setFigureFont(font: FigureFont) {
        launchSettingsChange { container.settingsStore.setFigureFont(font) }
    }

    fun setShowSubscriptionTier(enabled: Boolean) {
        launchSettingsChange { container.settingsStore.setShowSubscriptionTier(enabled) }
    }

    fun setOverviewLayout(layout: OverviewLayout) {
        launchSettingsChange { container.settingsStore.setOverviewLayout(layout) }
    }

    fun setOverviewCreditLayout(layout: OverviewCreditLayout) {
        launchSettingsChange { container.settingsStore.setOverviewCreditLayout(layout) }
    }

    fun setOverviewShowFirst(showFirst: OverviewShowFirst) {
        launchSettingsChange { container.settingsStore.setOverviewShowFirst(showFirst) }
    }

    fun setOverviewShowCredits(show: Boolean) {
        launchSettingsChange { container.settingsStore.setOverviewShowCredits(show) }
    }

    fun setAnimateClaudeCodeIcon(animate: Boolean) {
        launchSettingsChange { container.settingsStore.setAnimateClaudeCodeIcon(animate) }
    }

    fun setPercentDisplay(mode: PercentDisplay) {
        launchSettingsChange {
            container.settingsStore.setPercentDisplay(mode)
            // Widgets render the mode from the observed settings; refresh so cold compositions
            // repaint immediately rather than on their next tick.
            container.publication.presentationChanged()
        }
    }

    /** Turns the status icons on or off; stored and published in turn with every other change. */
    fun setStatusIcons(enabled: Boolean) {
        launchSettingsChange { container.statusIconChanges.setEnabled(enabled) }
    }

    fun setShowCreditPinsOnLockScreen(enabled: Boolean) {
        launchSettingsChange { container.statusIconChanges.setShowCreditPinsOnLockScreen(enabled) }
    }

    fun updateAlertPolicy(change: (AlertPolicy) -> AlertPolicy) {
        launchSettingsChange { container.settingsStore.updateAlertPolicy(change) }
    }

    /**
     * Pins or unpins one account, applied in turn to the pins stored then. A pin the rules no
     * longer allow when its turn comes (three pinned, or the account gone) is refused.
     */
    fun setPinned(accountId: String, pinned: Boolean) {
        val request = PinRequest(nextPinRequest++, pinned)
        pinRequests.update { it + (accountId to request) }
        launchSettingsChange {
            try {
                val applied = container.statusIconChanges.setPinned(accountId, pinned)
                // A refusal of the person's latest wish for this account is told, not dropped:
                // the account went away or the limit was reached while the pin waited its turn.
                if (!applied && pinRequests.value[accountId] == request) {
                    val creditId = creditAccountId(accountId)
                    val gone = if (creditId == null) container.repository.account(accountId) == null
                        else container.creditRepository.account(creditId) == null
                    transientMessage.value = if (gone) {
                        appContext.getString(R.string.message_pin_refused_gone)
                    } else {
                        appContext.getString(R.string.message_pin_refused_full, MAX_PINNED_ACCOUNTS)
                    }
                }
            } finally {
                // Only this request's own entry: a later tap on the same account, even one asking
                // for the same state, is a request of its own and stays shown until its turn.
                pinRequests.update { if (it[accountId] == request) it - accountId else it }
            }
        }
    }

    /** One tap on a pin toggle: its own identity, and the state it asks for. */
    private data class PinRequest(val generation: Long, val pinned: Boolean)

    private var nextPinRequest = 0L


    fun recordNotificationPermissionHandled() {
        launchSettingsChange { container.settingsStore.recordNotificationPermissionHandled() }
    }

    fun setNotifyBelow20(enabled: Boolean) {
        launchSettingsChange { container.settingsStore.setNotifyBelow20Percent(enabled) }
    }

    fun setNotifyBelow10(enabled: Boolean) {
        launchSettingsChange { container.settingsStore.setNotifyBelow10Percent(enabled) }
    }

    fun setNotifyResetApproaching(enabled: Boolean) {
        launchSettingsChange { container.settingsStore.setNotifyOnResetApproaching(enabled) }
    }

    fun setNotifyCreditExpiring(enabled: Boolean) {
        launchSettingsChange { container.settingsStore.setNotifyOnResetCreditExpiring(enabled) }
    }

    fun setNotifyExhausted(enabled: Boolean) {
        launchSettingsChange { container.settingsStore.setNotifyOnExhausted(enabled) }
    }

    fun setNotifyResetCredit(enabled: Boolean) {
        launchSettingsChange { container.settingsStore.setNotifyOnResetCredit(enabled) }
    }

    fun setNotifyAuthExpired(enabled: Boolean) {
        launchSettingsChange { container.settingsStore.setNotifyOnAuthExpired(enabled) }
    }

    fun clearMessage() {
        transientMessage.value = null
    }

    class Factory(
        private val container: AppContainer,
        private val appContext: Context,
    ) : ViewModelProvider.Factory {
        @Suppress("UNCHECKED_CAST")
        override fun <T : ViewModel> create(modelClass: Class<T>): T =
            UsageViewModel(container, appContext) as T
    }
}
