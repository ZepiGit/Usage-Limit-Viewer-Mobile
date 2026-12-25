import Foundation

/// The data state a compact credit pin can truthfully show. The raw values are shared with the
/// Android status pin vector so a stale or reset balance is never mistaken for current money.
public enum CreditPinStatus: String, Sendable, Equatable {
    case failed
    case unknown
    case stale
    case unlimited
    case exhausted
    case balance
}

public enum PinnedAccounts {
    public static let limit = 3

    /// Usage account order wins over pin order; credits never enter this input list.
    public static func select(enabled: Bool, pinnedIDs: [String], usageAccountIDs: [String]) -> [String] {
        guard enabled else { return [] }
        var wanted = Set(pinnedIDs)
        var selected: [String] = []
        for id in usageAccountIDs where wanted.remove(id) != nil {
            selected.append(id)
            if selected.count == limit { break }
        }
        return selected
    }

    /// How Settings shows the pin of one account. The switch says whether the account is among the
    /// pins in use: after a hidden pinned account came back, more can be stored than count.
    public static func pinSwitch(
        for key: String, stored: [String], visible: [String]
    ) -> (isOn: Bool, isEnabled: Bool) {
        let used = select(enabled: true, pinnedIDs: stored, usageAccountIDs: visible)
        let isOn = used.contains(key)
        return (isOn, isOn || used.count < limit)
    }

    /// The ids of the accounts whose current instance a stored pin names (`ProviderAccount.pinKey`).
    /// A pin for an instance that is gone selects nothing, as a pin for an absent id never did.
    public static func resolve(keys: [String], accounts: [ProviderAccount]) -> [String] {
        let wanted = Set(keys)
        return accounts.filter { wanted.contains($0.pinKey) }.map(\.id)
    }

    /// Resolves the selected credit account only when its current instance still exists.
    /// An absent key intentionally returns nil rather than falling back to the first balance.
    public static func resolveCredit(key: String?, credits: [CreditEntry]) -> String? {
        guard let key else { return nil }
        return credits.first { $0.account.pinKey == key }?.id
    }

    /// Deletion also releases pins for legacy rows, whose keys have no instance suffix.
    public static func creditKey(_ key: String?, belongsTo accountID: String) -> Bool {
        guard let key else { return false }
        return key == accountID || key.hasPrefix(accountID + "#")
    }

    /// Applies the shared precedence: a failed read wins over retained numbers; a missing amount
    /// is unknown; then stale/reset, unlimited and exhausted states are decided in that order.
    public static func creditStatus(
        amount: Decimal?, label: String?, unlimited: Bool, failed: Bool,
        fetchedAt: Date?, resetsAt: Date?, now: Date, staleAfter: TimeInterval
    ) -> CreditPinStatus {
        if failed { return .failed }
        guard let amount, let fetchedAt, label != "Unavailable" else { return .unknown }
        if CreditSeverity.aged(base: .healthy, fetchedAt: fetchedAt, now: now, staleAfter: staleAfter,
                               resetsAt: resetsAt) == .stale { return .stale }
        if unlimited { return .unlimited }
        return amount <= 0 ? .exhausted : .balance
    }
}
