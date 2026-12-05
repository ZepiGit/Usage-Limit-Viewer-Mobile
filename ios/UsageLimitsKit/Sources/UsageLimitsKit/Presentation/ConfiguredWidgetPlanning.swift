import Foundation

/// The configured widget's display outcome, including why a selection is empty.
/// Resolve it once with the inputs and carry it with the entry; views must not reread
/// files while being archived or guess the cause of missing content.
public enum ConfiguredSelectionOutcome: Sendable, Equatable {
    /// The selection resolved against a loaded snapshot.
    case ready
    /// The source snapshot exists and genuinely holds no accounts.
    case noAccounts
    /// The configured account/provider selection matches nothing in a snapshot that does have
    /// accounts. "Edit this widget", not "open the app".
    case missingAccount
    /// The referenced custom layout is gone or unreadable. "Edit this widget", not "open the app".
    case missingPreset
    /// The snapshot file exists but could not be opened — data protection before first unlock
    /// is the expected cause, and the only one unlocking fixes.
    case sourceUnavailable
    /// The snapshot file was read and could not be decoded.
    case corruptSource
}

/// Capture snapshot and preset inputs once per configured timeline request.
/// Every entry uses this generation; a later request adopts new publications so a
/// single timeline cannot mix source generations.
public struct ConfiguredWidgetCapture: Sendable, Equatable {

    /// What the preset resolution did. `notRead` for selections that never consult the store;
    /// reading a preset for those would be work, and treating its absence as data would be wrong.
    public enum PresetResolution: Sendable, Equatable {
        case notRead
        case matched(accountIDs: [String])
        case missing
    }

    public let source: GlanceSnapshotCodec.Load
    public let preset: PresetResolution
    public let scope: GlanceScope
    public let accountID: String?
    public let providerID: String?
    public let transparent: Bool

    public init(source: GlanceSnapshotCodec.Load, preset: PresetResolution, scope: GlanceScope,
        accountID: String?, providerID: String?, transparent: Bool) {
        self.source = source
        self.preset = preset
        self.scope = scope
        self.accountID = accountID
        self.providerID = providerID
        self.transparent = transparent
    }

    /// The selected snapshot at `date`, derived from the captured inputs alone.
    ///
    /// Pure over the capture: the same capture and date always produce the same snapshot, and
    /// no input file is touched here. Every entry keeps the published app display mode.
    public func selectedSnapshot(at date: Date) -> GlanceSnapshot {
        let customIDs: [String]
        if case .matched(let ids) = preset { customIDs = ids } else { customIDs = [] }
        return source.snapshot.selecting(scope: scope, now: date, accountID: accountID,
            providerID: providerID, customAccountIDs: customIDs)
    }

    /// The outcome this capture renders, decided once at resolution time.
    ///
    /// A missing snapshot file reads as "no accounts yet" — the app has not published anything
    /// yet, and that is the honest message. It is NOT "locked": inferring device lock from a
    /// file's presence was the empty state's original sin. Only an unreadable existing file,
    /// whose expected cause is data protection, claims that.
    public func outcome(at date: Date) -> ConfiguredSelectionOutcome {
        switch source {
        case .empty, .missing: return .noAccounts
        case .unreadable: return .sourceUnavailable
        case .corrupt: return .corruptSource
        case .loaded: break
        }
        if case .missing = preset { return .missingPreset }
        return selectedSnapshot(at: date).accounts.isEmpty ? .missingAccount : .ready
    }

    /// The dates at which this request's presentation changes on its own, with no new data.
    ///
    /// Timelines that only schedule entries across the next hour render an aged verdict for
    /// as long as the timeline lasts: the severity is computed at each entry's date, but only
    /// where an ENTRY exists to compute it. A staleness boundary past the horizon needs its
    /// own entry, drawn from the immutable cache — no reload, no network, just the flip the
    /// cached data itself implies. So does each SELECTED row's reset, not only the lead's.
    public func presentationBoundaries(after date: Date) -> [Date] {
        guard case .loaded = source else { return [] }
        return selectedSnapshot(at: date).presentationBoundaries(after: date)
    }

    /// When WidgetKit should rebuild this request's timeline: the usage widgets' one reload rule,
    /// anchored at the reset of the row the selection leads with at `now`.
    ///
    /// A snapshot unreadable before first unlock asks again after 15 minutes, as the pinned
    /// accounts widget does: only a reload can replace "Locked", and the app may not run after
    /// the unlock to publish. Every other outcome changes only when the app publishes, and each
    /// publication already reloads every timeline.
    public func reloadDate(after now: Date) -> Date {
        if case .unreadable = source { return WidgetReloadPolicy.lockedRetryDate(now: now) }
        return WidgetReloadPolicy.reloadDate(now: now, selected: selectedSnapshot(at: now))
    }
}

/// The single budgeted reload a usage widget's timeline asks for.
///
/// WidgetKit hands a widget a small reload budget (tens of system-scheduled loads per day) and
/// throttles greed: requesting a reload every few minutes earns fewer reloads, not more.
/// Replaying entries already supplied is free, so the timelines carry entries for every
/// presentation boundary and spend one reload where the cached numbers turn wrong rather than
/// merely old:
///
/// 1. two minutes after the next reset, the grace in which the app rewrites the cache;
/// 2. 15 minutes ahead when that reset passed within the last 15 minutes, a prompt retry
///    that does not invite throttling;
/// 3. otherwise, and never later than, four hours ahead, which picks up whatever the app has
///    since written and stays comfortably inside the budget.
public enum WidgetReloadPolicy {
    static let routineInterval: TimeInterval = 4 * 60 * 60
    static let promptRetryInterval: TimeInterval = 15 * 60
    static let postResetGrace: TimeInterval = 2 * 60

    /// The retry for a tile whose snapshot cannot be opened before first unlock: only a reload
    /// can replace "Locked", and the app may not run after the unlock to publish.
    public static func lockedRetryDate(now: Date) -> Date {
        now.addingTimeInterval(promptRetryInterval)
    }

    /// The reload for a selection built at `now`, anchored at its lead account.
    ///
    /// Selection keeps only future resets in `nextResetAt`, so a lead whose last reset passed
    /// after its reading would otherwise hand over none and wait the routine four hours while
    /// its tile says "Reset · refresh pending". Such a still-due reset earns the prompt retry.
    /// Only a reset that passed within the last `promptRetryInterval` does: a reading that
    /// cannot be refreshed (an expired sign-in) must not ask for a reload every 15 minutes for
    /// days, so an older overdue reset falls through to the routine four hours.
    public static func reloadDate(now: Date, selected: GlanceSnapshot) -> Date {
        if let next = selected.nextResetAt { return reloadDate(now: now, nextResetAt: next) }
        let lead = selected.accounts.first
        let retryWindowStart = now.addingTimeInterval(-promptRetryInterval)
        let overdue = lead?.candidates.filter { $0.resetDue(fetchedAt: lead?.fetchedAt, at: now) }
            .compactMap(\.resetAt).filter { $0 > retryWindowStart }.max()
        return reloadDate(now: now, nextResetAt: overdue)
    }

    static func reloadDate(now: Date, nextResetAt reset: Date?) -> Date {
        guard let reset else { return now.addingTimeInterval(routineInterval) }
        if reset <= now { return now.addingTimeInterval(promptRetryInterval) }
        return min(reset.addingTimeInterval(postResetGrace), now.addingTimeInterval(routineInterval))
    }
}
