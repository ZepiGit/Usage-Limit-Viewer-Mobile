import Foundation

extension GlanceSnapshot {
    /// Selection is applied to the same ordered cache on every widget instance.
    ///
    /// `.mostCritical` and `.closestResets` were once one branch here, which made the two
    /// policies indistinguishable: a widget asked for the account nearest running out and one
    /// asked for the account most in need rendered identically, and a consumer selecting
    /// `.mostCritical` on the published export silently inherited reset order. They are
    /// different rankings — urgency first with a coarse tie-break, versus soonest future
    /// reset — and they legitimately disagree whenever a future reset boundary moves.
    public func selecting(scope: GlanceScope, now: Date, accountID: String? = nil,
        providerID: String? = nil, customAccountIDs: [String] = []) -> GlanceSnapshot {
        let selected: [GlanceAccount]
        switch scope {
        case .allAccounts: selected = overviewOrderedAccounts(at: now)
        case .account: selected = accounts.filter { $0.id == accountID }
        case .provider: selected = accounts.filter { $0.providerID == providerID }
        case .custom:
            var seen = Set<String>()
            selected = customAccountIDs.filter { seen.insert($0).inserted }.compactMap { id in accounts.first { $0.id == id } }
        case .mostCritical:
            // The same ranking `GlanceModel.build` applies for `.mostCritical`: urgency rank,
            // then the headline's figure in five-point bands with an exhausted headline counting
            // as 0 (`tightestRemaining`), then the stored order. A second copy of the comparator
            // would be a second answer to the same question, so the kit's own is reused.
            // Aged at `now`, as `build` would at this instant: the export's stored verdict is
            // from write time, and an account gone stale since must not keep leading on it.
            selected = accounts.enumerated().sorted { lhs, rhs in
                let left = GlanceModel.urgency(lhs.element.severity(at: now, staleAfter: staleAfter))
                let right = GlanceModel.urgency(rhs.element.severity(at: now, staleAfter: staleAfter))
                if left != right { return left < right }
                let leftBand = GlanceModel.band(lhs.element.tightestRemaining(at: now))
                let rightBand = GlanceModel.band(rhs.element.tightestRemaining(at: now))
                if leftBand != rightBand { return leftBand < rightBand }
                return lhs.offset < rhs.offset
            }.map(\.element)
        case .closestResets:
            selected = accounts.enumerated().sorted { lhs, rhs in
                let left = lhs.element.resetDates.filter { $0 > now }.min() ?? .distantFuture
                let right = rhs.element.resetDates.filter { $0 > now }.min() ?? .distantFuture
                return left == right ? lhs.offset < rhs.offset : left < right
            }.map(\.element)
        }
        let lead = selected.first
        return GlanceSnapshot(accounts: selected, accountCount: selected.count,
            // "Is anything wrong anywhere" across the SELECTION — the lead's own severity
            // would hide a broken account behind a healthy one that happens to sort first.
            // Aged at `now` rather than reusing the stored verdict, so an entry replayed
            // hours later reads as stale rather than fresh.
            updatedAt: selected.compactMap(\.fetchedAt).max(),
            nextResetAt: lead?.resetDates.filter { $0 > now }.min(),
            overallSeverity: selected.map { $0.severity(at: now, staleAfter: staleAfter) }.max() ?? .stale,
            summaryLineShort: lead?.rows.first { $0.category == .fiveHour },
            summaryLineLong: lead?.rows.first { $0.category != .fiveHour }, staleAfter: staleAfter,
            // Selection re-cuts the accounts, never the user's reading of them: dropping the
            // mode here would flip a configured widget to LEFT while the rest of the app says USED.
            credits: credits, percentDisplay: percentDisplay, accountsManuallyOrdered: accountsManuallyOrdered,
            statusIconsEnabled: statusIconsEnabled, pinnedAccountIDs: pinnedAccountIDs,
            lockScreenCreditID: lockScreenCreditID, lockScreenCreditUnavailable: lockScreenCreditUnavailable)
    }
}

public struct WidgetPreset: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var accountIDs: [String]
    public init(id: String = UUID().uuidString, name: String, accountIDs: [String]) {
        self.id = id; self.name = name; self.accountIDs = accountIDs
    }

    /// The accounts to save after an edit: `chosen`, and at their old places the members the
    /// editor could not offer because a CLIProxyAPI server hides them. They return with their
    /// account. Members that are gone are dropped.
    ///
    /// - Parameters:
    ///   - chosen: the selected ones of `offered`, in their new order.
    ///   - stored: every stored account, the hidden ones too; nil when that could not be read, and
    ///     then nothing counts as gone.
    public func members(choosing chosen: [String], offered: [String], stored: Set<String>?) -> [String] {
        var ids = chosen
        let existing = accountIDs.filter { offered.contains($0) || stored?.contains($0) ?? true }
        for (index, id) in existing.enumerated() where !offered.contains(id) && !ids.contains(id) {
            ids.insert(id, at: min(index, ids.count))
        }
        return ids
    }
}

/// The app and extension share only chosen account IDs and user-entered preset names.
public actor WidgetPresetStore {
    public static let shared = WidgetPresetStore()
    private let fileURL: URL?
    public init(fileURL: URL? = nil) {
        #if canImport(Darwin)
        self.fileURL = fileURL ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.usagelimits.shared")?.appendingPathComponent("widget-presets.json")
        #else
        self.fileURL = fileURL
        #endif
    }
    public func load() throws -> [WidgetPreset] {
        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        return try JSONDecoder().decode([WidgetPreset].self, from: Data(contentsOf: fileURL))
    }
    public func save(_ presets: [WidgetPreset]) throws {
        guard let fileURL else { throw CocoaError(.fileNoSuchFile) }
        try JSONEncoder().encode(presets).write(to: fileURL, options: .atomic)
    }
}
