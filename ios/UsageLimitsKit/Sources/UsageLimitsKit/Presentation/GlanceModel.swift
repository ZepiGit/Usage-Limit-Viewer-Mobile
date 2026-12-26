import Foundation

/// Which accounts a surface shows.
///
/// The same choice a home-screen widget offers, kept in the shared kit because the main screen
/// and the widget must agree: a user who sets a widget to "most critical" and then opens the
/// app to a differently ordered list has been shown two answers to one question.
public enum GlanceScope: String, Sendable, Codable {
    case allAccounts
    case mostCritical
    case closestResets
    case custom
    case account
    case provider
}

/// One bar.
public struct GlanceRow: Sendable, Equatable, Codable {
    /// App-only identity; not encoded or compared as part of the exported reading.
    public let sourceWindowID: String?
    public let label: String
    /// Carried so a summary line can be chosen by horizon rather than by position in `rows`.
    public let category: WindowCategory
    public let remainingPercent: Double?
    public let resetAt: Date?
    public let severity: Severity
    /// Carried so the representative can prefer global windows among those still open at
    /// render time, as the account headline does, instead of fixing the pool at export.
    public let scope: UsageScope
    public let segments: [UsageSegment]

    public init(
        label: String,
        category: WindowCategory,
        remainingPercent: Double?,
        resetAt: Date?,
        severity: Severity,
        scope: UsageScope = .global,
        segments: [UsageSegment] = [],
        sourceWindowID: String? = nil
    ) {
        self.sourceWindowID = sourceWindowID
        self.label = label
        self.category = category
        self.remainingPercent = remainingPercent.flatMap {
            $0.isFinite && (0...100).contains($0) ? $0 : nil
        }
        self.resetAt = resetAt
        self.severity = severity
        self.scope = scope
        self.segments = segments
    }

    public static func == (lhs: GlanceRow, rhs: GlanceRow) -> Bool {
        lhs.label == rhs.label && lhs.category == rhs.category
            && lhs.remainingPercent == rhs.remainingPercent && lhs.resetAt == rhs.resetAt
            && lhs.severity == rhs.severity && lhs.scope == rhs.scope && lhs.segments == rhs.segments
    }

    private enum CodingKeys: String, CodingKey {
        case label, category, remainingPercent, resetAt, severity, scope, segments
    }

    /// Lenient on `scope`: a row written before it was carried came from the global-or-all
    /// pool already, so reading it as global keeps its behaviour.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            label: try c.decode(String.self, forKey: .label),
            category: try c.decode(WindowCategory.self, forKey: .category),
            remainingPercent: try c.decodeIfPresent(Double.self, forKey: .remainingPercent),
            resetAt: try c.decodeIfPresent(Date.self, forKey: .resetAt),
            severity: try c.decode(Severity.self, forKey: .severity),
            scope: try c.decodeIfPresent(UsageScope.self, forKey: .scope) ?? .global,
            segments: try c.decodeIfPresent([UsageSegment].self, forKey: .segments) ?? [])
    }
}

/// What the unaged verdict becomes once the windows resetting at `at` have closed.
public struct GlanceSeverityStep: Sendable, Equatable, Codable {
    public let at: Date
    public let severity: Severity

    public init(at: Date, severity: Severity) {
        self.at = at
        self.severity = severity
    }
}

/// One account block.
public struct GlanceAccount: Sendable, Equatable, Identifiable, Codable {
    public let id: String
    /// The account-added time; absent in exports predating automatic order.
    public let createdAt: Date?
    public let title: String
    public let subtitle: String?
    public let accountLabel: String?
    public let rows: [GlanceRow]

    /// The severity as it stood when the app wrote this, staleness included.
    public let severity: Severity

    /// The severity WITHOUT the staleness judgement — what the numbers themselves say.
    public let baseSeverity: Severity

    /// Raw scope verdict for the List mark; never replaces the reading's error validity.
    public let quotaSeverity: Severity

    /// `baseSeverity` as it becomes at each later reset, ascending. `UsageSnapshot` drops a
    /// window whose reset passed since the fetch (`UsageWindow.resetElapsed`), so an entry
    /// rendered after one needs the verdict of the windows still open, not the export-time one.
    public let baseSeverityAfterResets: [GlanceSeverityStep]

    /// Every window the account reports, scoped ones included, unlike `rows`, which keeps one
    /// short and one long summary line. The representative is chosen among these at render time.
    public let candidates: [GlanceRow]

    /// The fetch instant lets each timeline entry evaluate freshness at its display date.
    /// Optional for snapshots from builds that omit it; those retain their stored severity.
    public let fetchedAt: Date?
    public let providerID: String?
    public let iconAssetName: String?
    public let resetDates: [Date]
    public let connectionStatus: ConnectionStatus
    public let statusMessage: String?
    /// Whether a new sign-in happens on a CLIProxyAPI server and not in the app. All the widget
    /// file says about a server.
    public let signInOnServer: Bool

    public init(
        id: String,
        title: String,
        subtitle: String?,
        rows: [GlanceRow],
        severity: Severity,
        baseSeverity: Severity? = nil,
        quotaSeverity: Severity? = nil,
        baseSeverityAfterResets: [GlanceSeverityStep] = [],
        candidates: [GlanceRow]? = nil,
        fetchedAt: Date? = nil,
        providerID: String? = nil,
        connectionStatus: ConnectionStatus = .unknown,
        resetDates: [Date]? = nil,
        iconAssetName: String? = nil,
        statusMessage: String? = nil,
        createdAt: Date? = nil,
        accountLabel: String? = nil,
        signInOnServer: Bool = false
    ) {
        self.id = id
        self.signInOnServer = signInOnServer
        self.createdAt = createdAt
        self.title = title
        self.subtitle = subtitle
        self.accountLabel = accountLabel
        self.rows = rows
        self.severity = severity
        self.baseSeverity = baseSeverity ?? severity
        self.quotaSeverity = quotaSeverity ?? baseSeverity ?? severity
        self.baseSeverityAfterResets = baseSeverityAfterResets
        self.candidates = candidates ?? rows
        self.fetchedAt = fetchedAt
        self.providerID = providerID
        self.iconAssetName = iconAssetName
        self.connectionStatus = connectionStatus
        self.statusMessage = statusMessage
        self.resetDates = resetDates ?? rows.compactMap(\.resetAt)
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, subtitle, rows, severity, baseSeverity, baseSeverityAfterResets, candidates, fetchedAt, providerID, connectionStatus, resetDates, iconAssetName, statusMessage
        case createdAt, quotaSeverity, accountLabel, signInOnServer
    }

    /// Lenient on the optional keys: a snapshot written before them must still decode, or every
    /// widget goes blank on the upgrade that introduced them.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt)
        title = try c.decode(String.self, forKey: .title)
        subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle)
        accountLabel = try c.decodeIfPresent(String.self, forKey: .accountLabel)
        rows = try c.decode([GlanceRow].self, forKey: .rows)
        severity = try c.decode(Severity.self, forKey: .severity)
        baseSeverity = try c.decodeIfPresent(Severity.self, forKey: .baseSeverity) ?? severity
        quotaSeverity = try c.decodeIfPresent(Severity.self, forKey: .quotaSeverity) ?? baseSeverity
        baseSeverityAfterResets = try c.decodeIfPresent([GlanceSeverityStep].self, forKey: .baseSeverityAfterResets) ?? []
        candidates = try c.decodeIfPresent([GlanceRow].self, forKey: .candidates) ?? rows
        fetchedAt = try c.decodeIfPresent(Date.self, forKey: .fetchedAt)
        providerID = try c.decodeIfPresent(String.self, forKey: .providerID)
        iconAssetName = try c.decodeIfPresent(String.self, forKey: .iconAssetName)
        connectionStatus = try c.decodeIfPresent(ConnectionStatus.self, forKey: .connectionStatus) ?? .unknown
        statusMessage = try c.decodeIfPresent(String.self, forKey: .statusMessage)
        signInOnServer = try c.decodeIfPresent(Bool.self, forKey: .signInOnServer) ?? false
        resetDates = try c.decodeIfPresent([Date].self, forKey: .resetDates) ?? rows.compactMap(\.resetAt)
    }

    /// The severity to show at `now`, aged from the fetch instant rather than frozen.
    ///
    /// An error stays an error: a snapshot that failed to parse does not become merely old.
    /// Without a fetch instant this is the stored value, unchanged.
    public func severity(at now: Date, staleAfter: TimeInterval) -> Severity {
        guard let fetchedAt else { return severity }
        if baseSeverity == .error { return .error }
        return now.timeIntervalSince(fetchedAt) >= staleAfter ? .stale : baseSeverityAfterResets.last { $0.at <= now }?.severity ?? baseSeverity
    }

    /// The severity a surface colours one shown row with at `date`.
    ///
    /// Invalid data (error, stale) outranks everything; then a row whose own reset has passed
    /// since the fetch reads stale — its number describes the spent window, as Android's
    /// `WidgetRow.validity` says; otherwise the row speaks with its own quota severity, never the
    /// account's worst one.
    public func displaySeverity(of row: GlanceRow?, at date: Date, staleAfter: TimeInterval) -> Severity {
        switch readingValidity(of: row, at: date, staleAfter: staleAfter) {
        case .error: return .error
        case .stale, .resetDue: return .stale
        case .current: return row?.severity ?? severity(at: date, staleAfter: staleAfter)
        }
    }

    /// The validity a surface gives one shown row at `date`.
    ///
    /// The account's aged verdict outranks the row: an error stays an error and an old snapshot
    /// is stale whatever its rows say. Only then does a row whose own reset has passed since the
    /// fetch read as reset due. A nil row has no reset to compare, so it takes the account's
    /// verdict alone. `displaySeverity` derives from this, so colour and fill cannot disagree
    /// about which readings are untrustworthy.
    public func readingValidity(of row: GlanceRow?, at date: Date, staleAfter: TimeInterval) -> ReadingValidity {
        let aged = ReadingValidity.aged(severity(at: date, staleAfter: staleAfter))
        if aged != .current { return aged }
        if row?.resetPending(at: date, fetchedAt: fetchedAt) == true { return .resetDue }
        return .current
    }

    /// Everything a surface needs to present `row` at `date`: the figure, the fill and how it is
    /// painted, from the row's raw severity and the validity above.
    ///
    /// A missing row presents as `WindowPresentation.absent`, so a dash reads the same on every
    /// surface whether the row was never there or the account has none.
    public func presentation(
        of row: GlanceRow?, at date: Date, staleAfter: TimeInterval, mode: PercentDisplay
    ) -> WindowPresentation {
        guard let row else { return .absent(mode) }
        return WindowPresentation(
            remaining: row.remainingPercent,
            severity: row.severity,
            validity: readingValidity(of: row, at: date, staleAfter: staleAfter),
            mode: mode)
    }

    /// The one row that stands for the account (ring, ordering): the account headline
    /// (`Array.headline(fetchedAt:at:)`) among every window it reports. When every row has reset
    /// they all stay candidates, drawn as "reset due".
    public func representative(at date: Date) -> GlanceRow? {
        candidates.headline(fetchedAt: fetchedAt, at: date)
    }

    /// The tightest number this block actually shows. Used only for the Most Critical order.
    ///
    /// A headline the provider declares exhausted counts as 0 even when its figure is missing or
    /// positive (ADR 0004), and no headline or no figure sorts after every known one. Not the
    /// headline's own rank of -1: that tied 0 only because `band` truncates toward zero, and
    /// Android's `WidgetDataBuilder` states the same 0. `MostCriticalOrderVectorsTests` proves
    /// this against `shared/test-vectors/most-critical-order.json`.
    func tightestRemaining(at date: Date) -> Double {
        guard let headline = representative(at: date) else { return .greatestFiniteMagnitude }
        return headline.severity == .exhausted ? 0 : headline.remainingPercent ?? .greatestFiniteMagnitude
    }
}

/// Everything a glance surface renders, already reduced from the cache.
///
/// Carries no tokens and no provider payloads, by construction: it is built only from
/// normalised snapshots. That is what makes it safe to hand to a widget process.
public struct GlanceSnapshot: Sendable, Equatable, Codable {
    public let accounts: [GlanceAccount]
    public let accountCount: Int
    public let updatedAt: Date?
    public let nextResetAt: Date?
    public let overallSeverity: Severity
    public let summaryLineShort: GlanceRow?
    public let summaryLineLong: GlanceRow?

    /// How old a reading may be before it reads as stale.
    ///
    /// Travels with the snapshot because the widget is a separate process that cannot see the
    /// user's sync interval, and a fixed hour is wrong at the three-hour interval the settings
    /// screen offers — every reading would be stale before the next arrived.
    public let staleAfter: TimeInterval

    /// The prepaid-balance accounts, for the credits widget. Empty in a file written before
    /// credits existed; nothing else reads it.
    public let credits: [GlanceCredit]

    /// Which side of each quota the figures count.
    ///
    /// Travels with the snapshot because the widget process never reads `AppSettings`: this file
    /// is the only thing it knows about the app. Deliberately not defaulted in the initialiser,
    /// so a new construction site cannot silently drop the user's choice back to `left`.
    public let percentDisplay: PercentDisplay
    public let accountsManuallyOrdered: Bool
    public let statusIconsEnabled: Bool
    public let pinnedAccountIDs: [String]
    public let lockScreenCreditID: String?
    /// A pin exists, but its account instance could not be verified for the Lock Screen.
    public let lockScreenCreditUnavailable: Bool

    public init(
        accounts: [GlanceAccount],
        accountCount: Int,
        updatedAt: Date?,
        nextResetAt: Date?,
        overallSeverity: Severity,
        summaryLineShort: GlanceRow?,
        summaryLineLong: GlanceRow?,
        staleAfter: TimeInterval = Severity.staleAfter,
        credits: [GlanceCredit] = [],
        percentDisplay: PercentDisplay,
        accountsManuallyOrdered: Bool = false,
        statusIconsEnabled: Bool,
        pinnedAccountIDs: [String],
        lockScreenCreditID: String? = nil,
        lockScreenCreditUnavailable: Bool = false
    ) {
        self.lockScreenCreditUnavailable = lockScreenCreditUnavailable
        self.lockScreenCreditID = lockScreenCreditUnavailable ? nil : lockScreenCreditID
        self.accountsManuallyOrdered = accountsManuallyOrdered
        self.statusIconsEnabled = statusIconsEnabled
        self.pinnedAccountIDs = pinnedAccountIDs
        self.percentDisplay = percentDisplay
        self.credits = credits
        self.staleAfter = staleAfter
        self.accounts = accounts
        self.accountCount = accountCount
        self.updatedAt = updatedAt
        self.nextResetAt = nextResetAt
        self.overallSeverity = overallSeverity
        self.summaryLineShort = summaryLineShort
        self.summaryLineLong = summaryLineLong
    }

    private enum CodingKeys: String, CodingKey {
        case accounts, accountCount, updatedAt, nextResetAt, overallSeverity
        // Keep the shared snapshot readable by app and widget builds from before the rename.
        case summaryLineShort = "headlineShort"
        case summaryLineLong = "headlineLong"
        case staleAfter, credits, percentDisplay, statusIconsEnabled, pinnedAccountIDs, lockScreenCreditID
        case accountsManuallyOrdered, lockScreenCreditUnavailable
    }

    /// Lenient on `staleAfter` and `percentDisplay`, which older files do not have. The
    /// synthesised decoder requires every key, and this file is read by the widget process — a
    /// decode failure there is not an error anyone sees, it is a blank tile on every home
    /// screen at the moment of upgrade. The mode is read as a plain string for the same reason:
    /// a value a later build wrote must not fail the whole snapshot.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accounts = try c.decode([GlanceAccount].self, forKey: .accounts)
        accountCount = try c.decode(Int.self, forKey: .accountCount)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt)
        nextResetAt = try c.decodeIfPresent(Date.self, forKey: .nextResetAt)
        overallSeverity = try c.decode(Severity.self, forKey: .overallSeverity)
        summaryLineShort = try c.decodeIfPresent(GlanceRow.self, forKey: .summaryLineShort)
        summaryLineLong = try c.decodeIfPresent(GlanceRow.self, forKey: .summaryLineLong)
        staleAfter = try c.decodeIfPresent(TimeInterval.self, forKey: .staleAfter)
            ?? Severity.staleAfter
        credits = try c.decodeIfPresent([GlanceCredit].self, forKey: .credits) ?? []
        accountsManuallyOrdered = try c.decodeIfPresent(Bool.self, forKey: .accountsManuallyOrdered) ?? false
        statusIconsEnabled = try c.decodeIfPresent(Bool.self, forKey: .statusIconsEnabled) ?? false
        pinnedAccountIDs = try c.decodeIfPresent([String].self, forKey: .pinnedAccountIDs) ?? []
        lockScreenCreditUnavailable = try c.decodeIfPresent(Bool.self, forKey: .lockScreenCreditUnavailable) ?? false
        let creditID = try c.decodeIfPresent(String.self, forKey: .lockScreenCreditID)
        lockScreenCreditID = lockScreenCreditUnavailable ? nil : creditID
        percentDisplay = PercentDisplay.fromLoose(
            raw: try c.decodeIfPresent(String.self, forKey: .percentDisplay))
    }

    /// Overview and All accounts rank the same accounts without changing the register order.
    /// Older App Group snapshots keep their entire cache order until the app republishes.
    public func overviewOrderedAccounts(at date: Date) -> [GlanceAccount] {
        if accountsManuallyOrdered { return accounts }
        var ranked: [(index: Int, reconnect: Bool, remaining: Double, createdAt: Date)] = []
        ranked.reserveCapacity(accounts.count)
        for (index, account) in accounts.enumerated() {
            guard let createdAt = account.createdAt else { return accounts }
            let headline = account.representative(at: date)
            let remaining = headline?.severity == .exhausted ? 0 : headline?.remainingPercent ?? .infinity
            ranked.append((index, account.connectionStatus == .reconnectRequired, remaining, createdAt))
        }
        ranked.sort { left, right in
            if left.reconnect != right.reconnect { return left.reconnect }
            if left.remaining != right.remaining { return left.remaining < right.remaining }
            if left.createdAt != right.createdAt { return left.createdAt < right.createdAt }
            return overviewAccountIDPrecedes(accounts[left.index].id, accounts[right.index].id)
        }
        return ranked.map { accounts[$0.index] }
    }

    /// The same snapshot carrying `credits`.
    public func with(credits: [GlanceCredit]) -> GlanceSnapshot {
        GlanceSnapshot(
            accounts: accounts, accountCount: accountCount, updatedAt: updatedAt,
            nextResetAt: nextResetAt, overallSeverity: overallSeverity,
            summaryLineShort: summaryLineShort, summaryLineLong: summaryLineLong,
            staleAfter: staleAfter, credits: credits, percentDisplay: percentDisplay,
            accountsManuallyOrdered: accountsManuallyOrdered,
            statusIconsEnabled: statusIconsEnabled, pinnedAccountIDs: pinnedAccountIDs,
            lockScreenCreditID: lockScreenCreditID, lockScreenCreditUnavailable: lockScreenCreditUnavailable)
    }

    /// The instants after `date` at which this snapshot's presentation changes on its own:
    /// each account's stale boundary and every reset of every window it reports (`resetDates`,
    /// which the representative and the severity steps are keyed by) plus the lead's next
    /// reset. A timeline needs an entry at each, or a throttled widget keeps presenting the
    /// spent window's number — or a verdict it no longer holds — past the reset.
    public func presentationBoundaries(after date: Date) -> [Date] {
        let stale = accounts.compactMap { $0.fetchedAt?.addingTimeInterval(staleAfter) }
        let resets = accounts.flatMap(\.resetDates) + [nextResetAt].compactMap { $0 }
        return Array(Set((stale + resets).filter { $0 > date })).sorted()
    }

    public static let empty = GlanceSnapshot(
        accounts: [], accountCount: 0, updatedAt: nil, nextResetAt: nil,
        overallSeverity: .stale, summaryLineShort: nil, summaryLineLong: nil, percentDisplay: .left,
        statusIconsEnabled: false, pinnedAccountIDs: [])
}

/// An account and its latest snapshot, as the cache hands them over.
public struct AccountUsage: Sendable, Equatable {
    public let account: ProviderAccount
    public let snapshot: UsageSnapshot?
    public let automaticSyncNotBefore: TimeInterval?

    public init(account: ProviderAccount, snapshot: UsageSnapshot?, automaticSyncNotBefore: TimeInterval? = nil) {
        self.account = account
        self.snapshot = snapshot
        self.automaticSyncNotBefore = automaticSyncNotBefore
    }

    var glanceFetchedAt: Date? {
        snapshot.flatMap { $0.failed && $0.windows.isEmpty ? nil : $0.fetchedAt }
    }

    /// Legacy failed snapshots can retain a real measurement even without a recorded success date.
    public var measurementAt: Date? {
        guard let snapshot else { return nil }
        if !snapshot.failed { return snapshot.fetchedAt }
        if let success = account.lastSuccessfulSync { return success }
        return !snapshot.windows.isEmpty || !snapshot.resetCredits.isEmpty || snapshot.resetCreditCount != nil
            ? snapshot.fetchedAt : nil
    }
}

public extension GlanceRow {
    /// Whether the cached reading this row carries predates the row's OWN reset instant.
    ///
    /// Selection drops a reset from the ordering keys the moment it passes, but the cached
    /// percentage survives until the next fetch replaces it — so the value a tile shows can
    /// belong to a window that has since rolled over while the summary line names some other,
    /// still-future reset. When this is true the reading is invalidated, not merely old, and
    /// the surface should say the reset happened and fresh data is pending — never invent a
    /// post-reset availability from clock arithmetic.
    ///
    /// `fetchedAt` is the OWNING account's fetch instant: a reading taken after the reset
    /// (a fresh snapshot that simply reports a passed resetAt) is confirmed, not pending.
    func resetPending(at date: Date, fetchedAt: Date?) -> Bool {
        resetDue(fetchedAt: fetchedAt, at: date)
    }
}

extension GlanceRow: HeadlineCandidate {}

/// Reduces the cache to what one surface needs.
///
/// Pure functions over already-loaded data, so rendering never touches a provider or the
/// credential store, and so the decisions below are testable on any platform — which is the
/// whole reason this lives in the Foundation-only kit rather than in the SwiftUI layer.
///
/// This mirrors the Kotlin `WidgetDataBuilder` decision for decision. The two must agree: the
/// same accounts in the same state have to produce the same ordering and the same headline
/// numbers on both platforms, or the app is telling two users different things about one
/// subscription.
public enum GlanceModel {

    public static func build(
        _ all: [AccountUsage],
        now: Date,
        scope: GlanceScope,
        accountID: String? = nil,
        providerID: String? = nil,
        staleAfter: TimeInterval = Severity.staleAfter,
        customAccountIDs: [String] = [],
        providerIcons: [String: String] = [:],
        percentDisplay: PercentDisplay = .left,
        accountsManuallyOrdered: Bool = false,
        statusIconsEnabled: Bool = false,
        pinnedAccountIDs: [String] = [],
        lockScreenCreditID: String? = nil,
        lockScreenCreditUnavailable: Bool = false
    ) -> GlanceSnapshot {
        let selected: [AccountUsage]
        switch scope {
        case .account:
            selected = all.filter { $0.account.id == accountID }
        case .provider:
            selected = all.filter { $0.account.provider.rawValue == providerID }
        case .custom:
            var seen = Set<String>()
            selected = customAccountIDs.filter { seen.insert($0).inserted }.compactMap { id in all.first { $0.account.id == id } }
        case .allAccounts, .mostCritical, .closestResets:
            selected = all
        }

        guard !selected.isEmpty else {
            // Still the user's age policy and mode: credit balances ride this snapshot, and an
            // install with only credit accounts publishes nothing else.
            return GlanceSnapshot(
                accounts: [], accountCount: 0, updatedAt: nil, nextResetAt: nil,
                overallSeverity: .stale, summaryLineShort: nil, summaryLineLong: nil,
                staleAfter: staleAfter, percentDisplay: percentDisplay,
                accountsManuallyOrdered: accountsManuallyOrdered,
                statusIconsEnabled: statusIconsEnabled, pinnedAccountIDs: pinnedAccountIDs,
                lockScreenCreditID: lockScreenCreditID, lockScreenCreditUnavailable: lockScreenCreditUnavailable)
        }

        let accounts = selected.map { glanceAccount($0, now: now, staleAfter: staleAfter, providerIcons: providerIcons) }
        let ordered: [GlanceAccount]
        if scope == .mostCritical { ordered = sortedByUrgency(accounts, now: now) }
        else if scope == .closestResets {
            let indexed = accounts.enumerated().map { index, account in
                let next = selected.first { $0.account.id == account.id }?.snapshot?.windows
                    .compactMap(\.resetAt).filter { $0 > now }.min() ?? .distantFuture
                return (index, account, next)
            }
            ordered = indexed.sorted { $0.2 == $1.2 ? $0.0 < $1.0 : $0.2 < $1.2 }.map { $0.1 }
        } else { ordered = accounts }

        // The summary belongs to ONE account — the one leading the list — not to a pool.
        //
        // Reducing across every account produced a number attributed to nobody. On a tile
        // showing two of six accounts, "5h: 3 %" could be the sixth account's window, so the
        // user read a figure they could not locate. Worse, `weekly ?? monthly` applied to the
        // pool meant any one account having a weekly window suppressed every monthly one, so
        // the summary could read 80 % while a visible row read 3 %.
        let lead = ordered.first

        return GlanceSnapshot(
            accounts: ordered,
            accountCount: selected.count,
            updatedAt: ordered.compactMap(\.fetchedAt).max(),
            // The soonest reset OF THE LEADING ACCOUNT. Taken across all accounts it paired the
            // summary state with an unrelated account's clock: "0 % left · resets in 12m",
            // where the twelve minutes belonged to a healthy account's five-hour window. And
            // because healthy five-hour windows reset constantly, that was the common case.
            // And one still AHEAD. A snapshot keeps a window's reset instant until the next
            // fetch replaces it, so once one had passed the minimum was anchored in the past:
            // the summary read "next reset now" for hours while the real next rollover was
            // never shown. The Android view model already drops passed instants.
            nextResetAt: lead?.resetDates.filter { $0 > now }.min(),
            // Deliberately NOT the leading account's severity. This answers "is anything wrong
            // anywhere", which is a different question from "what should I look at first" —
            // and it is the only thing that still surfaces a broken account once the ordering
            // below stops letting rowless accounts occupy a two-slot widget.
            overallSeverity: ordered.map(\.severity).max() ?? .stale,
            summaryLineShort: lead?.rows.first { $0.category == .fiveHour },
            summaryLineLong: lead?.rows.first { $0.category != .fiveHour },
            staleAfter: staleAfter,
            percentDisplay: percentDisplay,
            accountsManuallyOrdered: accountsManuallyOrdered,
            statusIconsEnabled: statusIconsEnabled, pinnedAccountIDs: pinnedAccountIDs,
            lockScreenCreditID: lockScreenCreditID, lockScreenCreditUnavailable: lockScreenCreditUnavailable)
    }

    /// Worst first, with the tightest number breaking a tie — coarsely.
    ///
    /// The number is compared in five-point bands rather than exactly. Two healthy accounts
    /// drifting 47.2 to 46.8 and 46.9 to 47.1 swapped places on every refresh, which on a home
    /// screen means the reader re-scans from scratch each time and stops trusting the position
    /// of anything. Within a band the original order holds, so a tile only moves when something
    /// meaningful changed.
    private static func sortedByUrgency(_ accounts: [GlanceAccount], now: Date) -> [GlanceAccount] {
        accounts.enumerated()
            .sorted { lhs, rhs in
                let l = urgency(lhs.element.severity), r = urgency(rhs.element.severity)
                if l != r { return l < r }
                let lb = band(lhs.element.tightestRemaining(at: now))
                let rb = band(rhs.element.tightestRemaining(at: now))
                if lb != rb { return lb < rb }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    /// Five-point buckets, so sub-point drift cannot reorder a home screen.
    ///
    /// Internal because `GlanceSnapshot.selecting` applies the same ranking to an
    /// already-built snapshot — the legacy providers re-select from the published export —
    /// and a second copy of the comparator is a second answer to one question.
    static func band(_ remaining: Double) -> Int {
        // Saturating, never trapping. `Int(_:)` in Swift traps on a value outside Int's range
        // where Kotlin's `.toInt()` saturates, and this runs inside a widget extension where a
        // trap is a blank tile and no diagnostic. `remainingPercent` already refuses non-finite
        // values; this is the second lock on the same door.
        guard remaining.isFinite else { return Int.max }
        let banded = remaining / 5
        guard banded < Double(Int.max) else { return Int.max }
        guard banded > Double(Int.min) else { return Int.min }
        return Int(banded)
    }

    /// Rank for the automatic scope, lowest first.
    ///
    /// Deliberately not the `Severity` case order. That enum runs best-to-worst so `max` finds
    /// an account's worst window, which places stale and error AFTER exhausted — so ranking by
    /// it led with an account the app merely failed to read, above one the user has genuinely
    /// run out on.
    ///
    /// Error and stale then sort LAST, below healthy, which reads wrong until you count the
    /// slots. Both states are rowless — a never-fetched or failed account has no windows to
    /// show — so ranking them highly filled a two-tile widget with blank cards and pushed an
    /// account at 3 % off the screen entirely. A blank tile answers nothing; the account with a
    /// real number does. That an account is unreadable still reaches the user through
    /// `overallSeverity` and through the app's own list, neither of which is slot-limited.
    /// `GlanceSnapshot.selecting` reuses this ranking, so it is internal for the same
    /// reason `band` is: one comparator, one answer.
    static func urgency(_ severity: Severity) -> Int {
        switch severity {
        case .exhausted: return 0
        case .limited: return 1
        case .low: return 2
        case .medium: return 3
        case .healthy: return 4
        // Same order as Android's `Severity.urgency`: ERROR 5, UNKNOWN 6.
        case .error: return 5
        case .unknown: return 6
        case .stale: return 7
        }
    }

    /// The tightest window of a category — the number worth surfacing in one row.
    ///
    /// Known blocks lead, then measured quotas; unknown optional figures stay available in details.
    ///
    /// Severity first, like `longSummaryLine` and Kotlin's `WidgetDataBuilder.summaryLine`: a
    /// window at zero remaining is exhausted whether or not the provider set the raw flag, so
    /// ranking on the flag alone could put a blocked row with 70 % left above a spent one.
    private static func summaryLine(
        _ windows: [UsageWindow],
        _ category: WindowCategory
    ) -> GlanceRow? {
        windows
            .filter { $0.category == category }
            .min { lhs, rhs in
                let lu = urgency(lhs.severity), ru = urgency(rhs.severity)
                if lu != ru { return lu < ru }
                return (lhs.remainingPercent ?? .greatestFiniteMagnitude)
                    < (rhs.remainingPercent ?? .greatestFiniteMagnitude)
            }
            .map(row)
    }

    /// The one long-horizon row, chosen by how much it needs attention rather than by category.
    ///
    /// This was `weekly ?? monthly ?? other`, which reads as a sensible preference and is not
    /// one: `??` short-circuits on the mere EXISTENCE of a weekly window, so an account with a
    /// healthy weekly limit and an exhausted monthly one showed the weekly and the monthly was
    /// never considered. A user whose monthly quota had run out saw a full bar on the tile.
    ///
    /// `urgency` is the ranking, the same one that orders the accounts themselves, so the row
    /// and the list cannot disagree. It also settles what an unreadable window is worth: `.error`
    /// ranks BELOW `.exhausted`, so a window whose percentage could not be read does not
    /// displace one known to be empty. Ties go to the lower remaining percentage, then to the
    /// better-understood category — which keeps `.other`, whose duration no provider documents,
    /// a last resort among equals rather than one that can never appear.
    ///
    /// Kotlin's `WidgetDataBuilder.longSummaryLine` is the same rule; the two must agree.
    private static func longSummaryLine(_ windows: [UsageWindow]) -> GlanceRow? {
        windows
            .filter { $0.category != .fiveHour }
            .min { lhs, rhs in
                let lu = urgency(lhs.severity), ru = urgency(rhs.severity)
                if lu != ru { return lu < ru }
                let lp = lhs.remainingPercent ?? .greatestFiniteMagnitude
                let rp = rhs.remainingPercent ?? .greatestFiniteMagnitude
                if lp != rp { return lp < rp }
                return longCategoryRank(lhs.category) < longCategoryRank(rhs.category)
            }
            .map(row)
    }

    private static func longCategoryRank(_ category: WindowCategory) -> Int {
        switch category {
        case .weekly: return 0
        case .monthly: return 1
        default: return 2
        }
    }

    private static func glanceAccount(
        _ usage: AccountUsage, now: Date, staleAfter: TimeInterval, providerIcons: [String: String]
    ) -> GlanceAccount {
        let allWindows = usage.snapshot?.windows ?? []
        let global = allWindows.filter { $0.scope == .global }
        let windows = global.isEmpty ? allWindows : global

        // Two horizons, not every window an account reports: a tile has room for about two
        // rows before it stops being readable at a glance, which is the entire point of it.
        let rows = [
            summaryLine(windows, .fiveHour),
            longSummaryLine(windows),
        ].compactMap { $0 }
        let resets = Set((usage.snapshot?.windows ?? []).compactMap(\.resetAt).filter { $0 > now })
        let afterResets = resets.sorted().compactMap { at in
            usage.snapshot.map { GlanceSeverityStep(at: at, severity: $0.severityOfOpenWindows(at: at)) }
        }

        var title = usage.account.provider.displayName
        // `whitespacesAndNewlines`, not `whitespaces`: the latter is space and tab only, so a
        // plan of "\n" survived as a plan and appended a blank line to a title in a
        // fixed-height tile. Kotlin's `isNotBlank` counts newlines, and the two must agree.
        if let plan = usage.account.plan,
           !plan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, plan.caseInsensitiveCompare(title) != .orderedSame {
            title = plan.lowercased().hasPrefix(title.lowercased() + " ") ? plan : title + " \(plan)"
        }

        return GlanceAccount(
            id: usage.account.id,
            title: title,
            // The masked form, never the raw address: a widget renders on a lock screen.
            subtitle: usage.account.maskedEmail,
            rows: rows,
            severity: usage.snapshot?.severity(at: now, staleAfter: staleAfter) ?? .stale,
            // The unaged judgement and the instant it was made, so a widget rendering this
            // hours later can age it itself instead of repeating a verdict from write time.
            baseSeverity: usage.snapshot?.severityOfOpenWindows(at: now) ?? .stale,
            quotaSeverity: usage.snapshot?.quotaSeverity ?? .unknown,
            baseSeverityAfterResets: afterResets,
            // Scoped ones too: which pool leads is decided at render time, among windows still open.
            candidates: allWindows.map(row),
            fetchedAt: usage.glanceFetchedAt, providerID: usage.account.provider.rawValue,
            connectionStatus: usage.snapshot?.connectionStatus ?? .unknown,
            resetDates: usage.snapshot?.windows.compactMap(\.resetAt),
            iconAssetName: ProviderIconCatalog.selected(for: usage.account.provider, id: providerIcons[usage.account.provider.rawValue]).assetName,
            statusMessage: usage.snapshot?.statusMessage,
            createdAt: usage.account.createdAt, accountLabel: usage.account.label,
            signInOnServer: usage.account.isCliProxy)
    }

    private static func row(_ window: UsageWindow) -> GlanceRow {
        return GlanceRow(
            label: window.label,
            category: window.category,
            remainingPercent: window.remainingPercent,
            resetAt: window.resetAt,
            severity: window.severity,
            scope: window.scope, segments: window.segments, sourceWindowID: window.id)
    }
}

func overviewAccountIDPrecedes(_ left: String, _ right: String) -> Bool {
    left.unicodeScalars.lexicographicallyPrecedes(right.unicodeScalars)
}
