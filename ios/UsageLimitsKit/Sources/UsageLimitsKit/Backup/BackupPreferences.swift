import Foundation

/// Unlike the on-device settings decoder, a versioned backup requires every preference and
/// rejects unknown enum values. Local ids, mutes and pins are restored from the account rows.
struct BackupPreferences: Codable, Sendable {
    let syncIntervalMinutes: Int
    let accountsManuallyOrdered: Bool
    let showSubscriptionTier: Bool
    let showRenewalTime: Bool
    let overviewLayout: OverviewLayout
    let overviewCreditLayout: OverviewCreditLayout
    let overviewShowFirst: OverviewShowFirst
    let overviewShowCredits: Bool
    let providerIcons: [String: String]
    let animateClaudeCodeIcon: Bool
    let appearanceTheme: AppearanceTheme
    let appearanceTextFont: AppearanceTextFont
    let appearanceFigureFont: AppearanceFigureFont
    let percentDisplay: PercentDisplay
    let statusIconsEnabled: Bool
    private let notifications: NotificationsV1

    // These keys are part of the canonical v1 bytes, independent of additions to device settings.
    private struct NotificationsV1: Codable, Sendable {
        let notifyBelow20Percent: Bool
        let notifyBelow10Percent: Bool
        let notifyOnExhausted: Bool
        let notifyOnResetCreditAvailable: Bool
        let notifyOnAuthExpired: Bool
        let notifyOnResetApproaching: Bool
        let notifyOnResetCreditExpiring: Bool
        let resetApproachingMinutes: Int
        let resetCreditExpiryLeadMinutes: Int
        let mutedAccountIDs: [String]
        let alertPolicy: AlertPolicyV1

        init(_ settings: NotificationSettings) {
            notifyBelow20Percent = settings.notifyBelow20Percent
            notifyBelow10Percent = settings.notifyBelow10Percent
            notifyOnExhausted = settings.notifyOnExhausted
            notifyOnResetCreditAvailable = settings.notifyOnResetCreditAvailable
            notifyOnAuthExpired = settings.notifyOnAuthExpired
            notifyOnResetApproaching = settings.notifyOnResetApproaching
            notifyOnResetCreditExpiring = settings.notifyOnResetCreditExpiring
            resetApproachingMinutes = settings.resetApproachingMinutes
            resetCreditExpiryLeadMinutes = settings.resetCreditExpiryLeadMinutes
            mutedAccountIDs = []
            alertPolicy = AlertPolicyV1(settings.alertPolicy)
        }

        var settings: NotificationSettings {
            var value = NotificationSettings()
            value.notifyBelow20Percent = notifyBelow20Percent
            value.notifyBelow10Percent = notifyBelow10Percent
            value.notifyOnExhausted = notifyOnExhausted
            value.notifyOnResetCreditAvailable = notifyOnResetCreditAvailable
            value.notifyOnAuthExpired = notifyOnAuthExpired
            value.notifyOnResetApproaching = notifyOnResetApproaching
            value.notifyOnResetCreditExpiring = notifyOnResetCreditExpiring
            value.resetApproachingMinutes = resetApproachingMinutes
            value.resetCreditExpiryLeadMinutes = resetCreditExpiryLeadMinutes
            value.alertPolicy = alertPolicy.settings
            return value
        }
    }

    private struct AlertPolicyV1: Codable, Sendable {
        let quietHoursEnabled: Bool
        let quietStartMinute: Int
        let quietEndMinute: Int
        let notifyOnLowCredit: Bool
        let providerOverrides: [String: Bool]
        let accountOverrides: [String: Bool]

        init(_ policy: AlertPolicy) {
            quietHoursEnabled = policy.quietHoursEnabled
            quietStartMinute = policy.quietStartMinute
            quietEndMinute = policy.quietEndMinute
            notifyOnLowCredit = policy.notifyOnLowCredit
            providerOverrides = policy.providerOverrides.filter { BackupPreferences.isKnownProvider($0.key) }
            accountOverrides = [:]
        }

        var settings: AlertPolicy {
            var value = AlertPolicy()
            value.quietHoursEnabled = quietHoursEnabled
            value.quietStartMinute = quietStartMinute
            value.quietEndMinute = quietEndMinute
            value.notifyOnLowCredit = notifyOnLowCredit
            value.providerOverrides = providerOverrides
            return value
        }
    }

    init(_ settings: AppSettings) {
        syncIntervalMinutes = settings.syncIntervalMinutes
        accountsManuallyOrdered = settings.accountsManuallyOrdered
        showSubscriptionTier = settings.showSubscriptionTier
        showRenewalTime = settings.showRenewalTime
        overviewLayout = settings.overviewLayout
        overviewCreditLayout = settings.overviewCreditLayout
        overviewShowFirst = settings.overviewShowFirst
        overviewShowCredits = settings.overviewShowCredits
        providerIcons = settings.providerIcons.filter { Self.isKnownIcon(provider: $0.key, icon: $0.value) }
        animateClaudeCodeIcon = settings.animateClaudeCodeIcon
        appearanceTheme = settings.appearanceTheme
        appearanceTextFont = settings.appearanceTextFont
        appearanceFigureFont = settings.appearanceFigureFont
        percentDisplay = settings.percentDisplay
        statusIconsEnabled = settings.statusIconsEnabled
        notifications = NotificationsV1(settings.notifications)
    }

    private static func isKnownIcon(provider: String, icon: String) -> Bool {
        guard let id = ProviderID(rawValue: provider) else { return false }
        return ProviderIconCatalog.choices(for: id).contains { $0.id == icon }
    }

    private static func isKnownProvider(_ key: String) -> Bool {
        if key.hasPrefix("credit:") { return CreditProviderID(rawValue: String(key.dropFirst(7))) != nil }
        return ProviderID(rawValue: key) != nil
    }

    func validate() throws {
        let policy = notifications.alertPolicy
        guard (AppSettings.minimumSyncIntervalMinutes...1440).contains(syncIntervalMinutes),
              (1...10_080).contains(notifications.resetApproachingMinutes),
              (1...10_080).contains(notifications.resetCreditExpiryLeadMinutes),
              (0..<1440).contains(policy.quietStartMinute), (0..<1440).contains(policy.quietEndMinute),
              notifications.mutedAccountIDs.isEmpty, policy.accountOverrides.isEmpty,
              policy.providerOverrides.keys.allSatisfy(Self.isKnownProvider),
              providerIcons.allSatisfy({ Self.isKnownIcon(provider: $0.key, icon: $0.value) })
        else { throw BackupError.invalid }
    }

    var settings: AppSettings {
        AppSettings(syncIntervalMinutes: syncIntervalMinutes, notifications: notifications.settings,
                    accountsManuallyOrdered: accountsManuallyOrdered, showSubscriptionTier: showSubscriptionTier,
                    showRenewalTime: showRenewalTime, overviewLayout: overviewLayout,
                    overviewCreditLayout: overviewCreditLayout, overviewShowFirst: overviewShowFirst,
                    overviewShowCredits: overviewShowCredits, providerIcons: providerIcons,
                    animateClaudeCodeIcon: animateClaudeCodeIcon, appearanceTheme: appearanceTheme,
                    appearanceTextFont: appearanceTextFont, appearanceFigureFont: appearanceFigureFont,
                    percentDisplay: percentDisplay, statusIconsEnabled: statusIconsEnabled)
    }
}
