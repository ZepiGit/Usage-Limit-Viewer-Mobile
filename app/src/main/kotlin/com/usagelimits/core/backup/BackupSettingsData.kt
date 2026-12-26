package com.usagelimits.core.backup

import com.usagelimits.core.model.CreditProviderId
import com.usagelimits.core.model.MAX_PINNED_ACCOUNTS
import com.usagelimits.core.model.PercentDisplay
import com.usagelimits.core.model.ProviderId
import com.usagelimits.core.model.creditAccountId
import com.usagelimits.core.notifications.AlertPolicy
import com.usagelimits.core.settings.AppSettings
import com.usagelimits.core.settings.AppTheme
import com.usagelimits.core.settings.FigureFont
import com.usagelimits.core.settings.OverviewCreditLayout
import com.usagelimits.core.settings.OverviewLayout
import com.usagelimits.core.settings.OverviewShowFirst
import com.usagelimits.core.settings.TextFont
import com.usagelimits.ui.ProviderIconCatalog
import kotlinx.serialization.Serializable

private fun knownIcon(entry: Map.Entry<String, String>): Boolean {
    val provider = ProviderId.fromId(entry.key) ?: return false
    return ProviderIconCatalog.choices(provider).any { it.id == entry.value }
}

private fun knownAlertProvider(id: String): Boolean =
    ProviderId.fromId(id) != null || CreditProviderId.fromId(creditAccountId(id)) != null

/** V1 compares canonical bytes on import. Adding a live preference must not change this field list or order. */
@Serializable
internal data class BackupAlertPolicyV1(
    val quietHoursEnabled: Boolean,
    val quietStartMinute: Int,
    val quietEndMinute: Int,
    val notifyOnLowCredit: Boolean,
    val providerOverrides: Map<String, Boolean>,
    val accountOverrides: Map<String, Boolean>,
) {
    constructor(policy: AlertPolicy, references: Map<String, String>) : this(
        policy.quietHoursEnabled, policy.quietStartMinute, policy.quietEndMinute, policy.notifyOnLowCredit,
        policy.providerOverrides.filterKeys(::knownAlertProvider),
        buildMap {
            for ((id, enabled) in policy.accountOverrides) references[id]?.let { put(it, enabled) }
        },
    )

    fun validate(accounts: Set<String>) {
        require(quietStartMinute in 0..1439 && quietEndMinute in 0..1439)
        require(accountOverrides.keys.all { it in accounts })
        require(providerOverrides.keys.all(::knownAlertProvider))
    }

    /** An account that is not in [ids] was not restored, and its rule goes with it. */
    fun restore(ids: Map<String, String>, replaced: Set<String>, current: AlertPolicy): AlertPolicy = current.copy(
        quietHoursEnabled = quietHoursEnabled,
        quietStartMinute = quietStartMinute,
        quietEndMinute = quietEndMinute,
        notifyOnLowCredit = notifyOnLowCredit,
        providerOverrides = providerOverrides,
        accountOverrides = current.accountOverrides.filterKeys { it !in replaced } +
            buildMap<String, Boolean> { for ((reference, enabled) in accountOverrides) ids[reference]?.let { put(it, enabled) } },
    )
}

/** Device permissions, diagnostics, dismissals and lock-screen visibility never travel. */
@Serializable
internal data class BackupSettingsData(
    val syncIntervalMinutes: Int,
    val notifyBelow20Percent: Boolean,
    val notifyBelow10Percent: Boolean,
    val notifyOnExhausted: Boolean,
    val notifyOnResetCreditAvailable: Boolean,
    val notifyOnAuthExpired: Boolean,
    val notifyOnResetApproaching: Boolean,
    val resetApproachingMinutes: Int,
    val notifyOnResetCreditExpiring: Boolean,
    val resetCreditExpiryLeadMinutes: Int,
    val showSubscriptionTier: Boolean,
    val muted: Set<String>,
    val providerIcons: Map<String, String>,
    val percentDisplay: PercentDisplay,
    val statusIconsEnabled: Boolean,
    val pins: List<String>,
    val appTheme: AppTheme,
    val textFont: TextFont,
    val figureFont: FigureFont,
    val overviewLayout: OverviewLayout,
    val overviewCreditLayout: OverviewCreditLayout,
    val overviewShowFirst: OverviewShowFirst,
    val overviewShowCredits: Boolean,
    val animateClaudeCodeIcon: Boolean,
    val policy: BackupAlertPolicyV1,
) {
    fun validate(accounts: Set<String>) {
        require(syncIntervalMinutes in AppSettings.MIN_SYNC_INTERVAL_MINUTES..1440)
        require(resetApproachingMinutes in 1..10080 && resetCreditExpiryLeadMinutes in 1..43200)
        require(muted.all { it in accounts && creditAccountId(it) == null })
        require(pins.size <= MAX_PINNED_ACCOUNTS && pins.distinct().size == pins.size && pins.all { it in accounts })
        policy.validate(accounts)
        require(providerIcons.all(::knownIcon))
    }

    /**
     * [synced] and [hidden] are the visible and hidden accounts of a CLIProxyAPI server. A backup
     * knows nothing about them, so those it did not match keep their pins; hidden ones do not count
     * against the limit. Accounts that are not in [ids] were not restored and lose theirs.
     */
    fun restore(
        ids: Map<String, String>,
        current: AppSettings,
        synced: Set<String> = emptySet(),
        hidden: Set<String> = emptySet(),
    ): AppSettings {
        val replaced = ids.values.toSet()
        val restoredPins = pins.mapNotNull(ids::get).distinct()
        var free = MAX_PINNED_ACCOUNTS - restoredPins.count { it !in hidden }
        val keptPins = current.pinnedAccountIds.filter { id ->
            id !in replaced && (id in hidden || (id in synced && free-- > 0))
        }
        return current.copy(
            syncIntervalMinutes = syncIntervalMinutes,
            notifyBelow20Percent = notifyBelow20Percent,
            notifyBelow10Percent = notifyBelow10Percent,
            notifyOnExhausted = notifyOnExhausted,
            notifyOnResetCreditAvailable = notifyOnResetCreditAvailable,
            notifyOnAuthExpired = notifyOnAuthExpired,
            notifyOnResetApproaching = notifyOnResetApproaching,
            resetApproachingMinutes = resetApproachingMinutes,
            notifyOnResetCreditExpiring = notifyOnResetCreditExpiring,
            resetCreditExpiryLeadMinutes = resetCreditExpiryLeadMinutes,
            showSubscriptionTier = showSubscriptionTier,
            mutedAccountIds = current.mutedAccountIds - replaced + muted.mapNotNull(ids::get),
            providerIcons = providerIcons,
            percentDisplay = percentDisplay,
            statusIconsEnabled = statusIconsEnabled,
            pinnedAccountIds = restoredPins + keptPins,
            showCreditPinsOnLockScreen = false,
            appTheme = appTheme,
            textFont = textFont,
            figureFont = figureFont,
            overviewLayout = overviewLayout,
            overviewCreditLayout = overviewCreditLayout,
            overviewShowFirst = overviewShowFirst,
            overviewShowCredits = overviewShowCredits,
            animateClaudeCodeIcon = animateClaudeCodeIcon,
            alertPolicy = policy.restore(ids, replaced, current.alertPolicy),
        )
    }

    companion object {
        fun capture(settings: AppSettings, references: Map<String, String>): BackupSettingsData = with(settings) {
            BackupSettingsData(
                syncIntervalMinutes, notifyBelow20Percent, notifyBelow10Percent, notifyOnExhausted,
                notifyOnResetCreditAvailable, notifyOnAuthExpired, notifyOnResetApproaching, resetApproachingMinutes,
                notifyOnResetCreditExpiring, resetCreditExpiryLeadMinutes, showSubscriptionTier,
                mutedAccountIds.mapNotNullTo(mutableSetOf()) { references[it]?.takeIf { id -> creditAccountId(id) == null } },
                providerIcons.filter(::knownIcon), percentDisplay,
                statusIconsEnabled, pinnedAccountIds.mapNotNull(references::get).distinct().take(MAX_PINNED_ACCOUNTS),
                appTheme, textFont, figureFont, overviewLayout, overviewCreditLayout, overviewShowFirst,
                overviewShowCredits, animateClaudeCodeIcon,
                BackupAlertPolicyV1(alertPolicy, references),
            )
        }
    }
}
