import Foundation

public enum OverviewFilter: String, CaseIterable, Sendable {
    case all, needsAttention, resetsToday
}

public struct OverviewHeader: Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case attention, room, resetOnly, none
    }

    public let kind: Kind
    public let resetAt: Date?
}

public enum SameProviderIdentity: Equatable, Sendable {
    case providerOnly
    case email(String)
    case number(Int)
}

public struct OverviewProjection: Sendable {
    public struct Entry: Identifiable, Sendable {
        public let account: GlanceAccount
        public let headlineWindowID: String?
        var resetsToday = false
        public var id: String { account.id }
    }

    public let accounts: [Entry]
    public let attentionCount: Int
    public let header: OverviewHeader

    fileprivate func filtered(_ filter: OverviewFilter) -> OverviewProjection {
        guard filter != .all else { return self }
        let visible = accounts.filter { entry in
            filter == .needsAttention ? entry.account.connectionStatus == .reconnectRequired : entry.resetsToday
        }
        return OverviewProjection(accounts: visible, attentionCount: attentionCount, header: header)
    }

    /// Secondary identities within the unfiltered account set, independent of its quota rank.
    public static func sameProviderIdentities(
        in entries: [Entry], label: (GlanceAccount) -> String? = { $0.subtitle }
    ) -> [String: SameProviderIdentity] {
        var identities: [String: SameProviderIdentity] = [:]
        identities.reserveCapacity(entries.count)
        for group in Dictionary(grouping: entries, by: { $0.account.providerID }).values {
            if group.count == 1 {
                identities[group[0].id] = .providerOnly
                continue
            }
            var emailCounts: [String: Int] = [:]
            for entry in group {
                if let email = label(entry.account) { emailCounts[email, default: 0] += 1 }
            }
            let ordered = group.sorted {
                let lhs = $0.account.createdAt ?? .distantPast
                let rhs = $1.account.createdAt ?? .distantPast
                return lhs == rhs ? overviewAccountIDPrecedes($0.id, $1.id) : lhs < rhs
            }
            for (index, entry) in ordered.enumerated() {
                if let email = label(entry.account), emailCounts[email] == 1 {
                    identities[entry.id] = .email(email)
                } else {
                    identities[entry.id] = .number(index + 1)
                }
            }
        }
        return identities
    }
}

public extension GlanceSnapshot {
    func overview(filter: OverviewFilter, at now: Date, in zone: TimeZone) -> OverviewProjection {
        let dayEnd = nextLocalDay(after: now, in: zone)
        var attentionCount = 0
        var everyoneHasRoom = !accounts.isEmpty
        var nextReset: Date?
        var visible: [OverviewProjection.Entry] = []
        visible.reserveCapacity(accounts.count)

        for account in overviewOrderedAccounts(at: now) {
            let expired = account.connectionStatus == .reconnectRequired
            if expired { attentionCount += 1 }
            let headline = account.representative(at: now)
            if everyoneHasRoom {
                everyoneHasRoom = !expired && headline?.severity != .exhausted
                    && (headline?.remainingPercent ?? 0) > 20
                    && account.readingValidity(of: headline, at: now, staleAfter: staleAfter) == .current
            }
            var resetsToday = false
            for reset in account.resetDates where reset > now {
                if reset < dayEnd { resetsToday = true }
                if account.connectionStatus == .connected && (nextReset.map { reset < $0 } ?? true) {
                    nextReset = reset
                }
            }
            visible.append(OverviewProjection.Entry(account: account, headlineWindowID: headline?.sourceWindowID,
                resetsToday: resetsToday))
        }
        let kind: OverviewHeader.Kind = if attentionCount > 0 { .attention }
            else if everyoneHasRoom { .room }
            else if nextReset != nil { .resetOnly }
            else { .none }
        return OverviewProjection(accounts: visible, attentionCount: attentionCount,
            header: OverviewHeader(kind: kind, resetAt: nextReset)).filtered(filter)
    }
}

/// Owned by one store. Countdown text can change between boundaries without changing rank or validity.
public struct OverviewCache {
    public struct Presentation {
        public let glance: GlanceSnapshot
        public let all: OverviewProjection
        public let usageByID: [String: AccountUsage]
        public fileprivate(set) var projection: OverviewProjection
    }

    private struct Inputs: Equatable {
        let accounts: [AccountUsage]
        let pending: OverviewOrder?
        let manual: Bool
        let staleAfter: TimeInterval
        let providerIcons: [String: String]
        let mode: PercentDisplay
        let statusIcons: Bool
        let pins: [String]
        let zone: TimeZone
    }

    private var inputs: Inputs?
    private var validFrom = Date.distantPast
    private var validUntil = Date.distantPast
    private var cached: Presentation?
    private var cachedFilter = OverviewFilter.all
    private(set) var builds = 0

    public init() {}

    public mutating func presentation(
        accounts: [AccountUsage], pending: OverviewOrder?, settings: AppSettings,
        now: Date, zone: TimeZone, filter: OverviewFilter
    ) -> Presentation {
        let key = Inputs(accounts: accounts, pending: pending,
            manual: pending?.isManual ?? settings.accountsManuallyOrdered, staleAfter: settings.staleAfter,
            providerIcons: settings.providerIcons, mode: settings.percentDisplay,
            statusIcons: settings.statusIconsEnabled, pins: settings.pinnedAccountKeys, zone: zone)
        if var result = cached, inputs == key, validFrom <= now, now < validUntil {
            if filter != cachedFilter {
                result.projection = result.all.filtered(filter)
                // Settings also reads the unfiltered list. Don't evict the active screen's filter.
                if filter != .all {
                    cached = result
                    cachedFilter = filter
                }
            }
            return result
        }
        let glance = GlanceModel.build(pending?.applying(to: accounts, id: \.account.id) ?? accounts,
            now: now, scope: .allAccounts, staleAfter: key.staleAfter, providerIcons: key.providerIcons,
            percentDisplay: key.mode, accountsManuallyOrdered: key.manual, statusIconsEnabled: key.statusIcons,
            pinnedAccountIDs: PinnedAccounts.resolve(keys: key.pins, accounts: accounts.map(\.account)))
        let all = glance.overview(filter: .all, at: now, in: zone)
        let result = Presentation(glance: glance, all: all,
            usageByID: Dictionary(accounts.lazy.map { ($0.account.id, $0) }, uniquingKeysWith: { _, later in later }),
            projection: all.filtered(filter))
        inputs = key
        validFrom = now
        validUntil = Self.nextUpdate(accounts: accounts, staleAfter: key.staleAfter, after: now, in: zone)
        cachedFilter = filter
        cached = result
        builds += 1
        return result
    }

    public static func nextUpdate(
        accounts: [AccountUsage], staleAfter: TimeInterval, after now: Date, in zone: TimeZone
    ) -> Date {
        var next = nextLocalDay(after: now, in: zone)
        for usage in accounts {
            if let stale = usage.glanceFetchedAt?.addingTimeInterval(staleAfter), stale > now, stale < next {
                next = stale
            }
            for window in usage.snapshot?.windows ?? [] {
                if let reset = window.resetAt, reset > now, reset < next { next = reset }
            }
        }
        return next
    }
}

private func nextLocalDay(after now: Date, in zone: TimeZone) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    // A calendar day's end is the first valid instant of the next day, including skipped midnight.
    return calendar.dateInterval(of: .day, for: now)?.end ?? .distantFuture
}
