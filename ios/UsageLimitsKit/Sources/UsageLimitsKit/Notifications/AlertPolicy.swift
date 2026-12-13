import Foundation

/// Usage uses the stored IDs; prepaid accounts and providers use `credit:` followed by the ID.
public struct AlertPolicy: Sendable, Equatable, Codable {
    public var quietHoursEnabled = false
    public var quietStartMinute = 22 * 60
    public var quietEndMinute = 7 * 60
    public var notifyOnLowCredit = false
    public var providerOverrides: [String: Bool] = [:]
    public var accountOverrides: [String: Bool] = [:]

    public init() {}

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        quietHoursEnabled = try c.decodeIfPresent(Bool.self, forKey: .quietHoursEnabled) ?? quietHoursEnabled
        quietStartMinute = try c.decodeIfPresent(Int.self, forKey: .quietStartMinute) ?? quietStartMinute
        quietEndMinute = try c.decodeIfPresent(Int.self, forKey: .quietEndMinute) ?? quietEndMinute
        for (key, minute) in [(CodingKeys.quietStartMinute, quietStartMinute), (.quietEndMinute, quietEndMinute)] {
            guard (0..<1440).contains(minute) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: c, debugDescription: "Invalid minute of day")
            }
        }
        notifyOnLowCredit = try c.decodeIfPresent(Bool.self, forKey: .notifyOnLowCredit) ?? notifyOnLowCredit
        providerOverrides = try c.decodeIfPresent([String: Bool].self, forKey: .providerOverrides) ?? [:]
        accountOverrides = try c.decodeIfPresent([String: Bool].self, forKey: .accountOverrides) ?? [:]
    }

    /// Wall-clock minutes, not elapsed time since midnight: a DST transition changes the latter.
    public func isQuiet(at date: Date, calendar: Calendar = .autoupdatingCurrent) -> Bool {
        guard quietHoursEnabled, quietStartMinute != quietEndMinute else { return false }
        let minute = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
        if quietStartMinute < quietEndMinute { return (quietStartMinute..<quietEndMinute).contains(minute) }
        return minute >= quietStartMinute || minute < quietEndMinute
    }

    func allows(provider: String, account: String) -> Bool {
        accountOverrides[account] ?? providerOverrides[provider] ?? true
    }
}

struct CreditAlertState: Codable, Equatable, Sendable {
    let active: Bool
    let fetchedAt: Date
}

enum CreditAlertEvaluator {
    /// A complete register omits deleted accounts. Missing measurements keep the previous state.
    /// Labels can include running totals, so the episode belongs to the account, not a row.
    static func evaluate(
        entries: [CreditEntry], policy: AlertPolicy, states: [String: CreditAlertState],
        now: Date, staleAfter: TimeInterval, calendar: Calendar = .autoupdatingCurrent
    ) -> (states: [String: CreditAlertState], alerts: [CreditEntry]) {
        var next: [String: CreditAlertState] = [:]
        var alerts: [CreditEntry] = []
        let enabled = policy.notifyOnLowCredit && !policy.isQuiet(at: now, calendar: calendar)
        for entry in entries {
            // A re-added key has the same account id but must not inherit a deleted episode.
            let instance = entry.account.pinKey
            let previous = next[instance] ?? states[instance]
            next[instance] = previous
            guard let snapshot = entry.snapshot, snapshot.status == .ok, snapshot.fetchedAt <= now,
                  CreditSeverity.aged(base: .healthy, fetchedAt: snapshot.fetchedAt,
                                      now: now, staleAfter: staleAfter) != .stale else { continue }
            // A stamp ahead of the clock predates a clock correction, not the current reading.
            if let previous, previous.fetchedAt <= now, snapshot.fetchedAt <= previous.fetchedAt { continue }

            var measured = false
            let low = snapshot.balances.contains { balance in
                guard !balance.unlimited, balance.label != "Unavailable", !balance.amount.isNaN else { return false }
                if let reset = balance.resetsAt, reset > snapshot.fetchedAt, reset <= now { return false }
                measured = true
                return balance.amount < entry.account.lowThreshold(for: balance.currency)
            }
            guard measured else { continue }
            // A suppressed crossing still starts its episode; enabling alerts must not replay it.
            next[instance] = CreditAlertState(active: low, fetchedAt: snapshot.fetchedAt)
            if low, previous?.active != true, enabled,
               policy.allows(provider: "credit:\(entry.account.provider.rawValue)", account: "credit:\(entry.id)") {
                alerts.append(entry)
            }
        }
        return (next, alerts)
    }
}
