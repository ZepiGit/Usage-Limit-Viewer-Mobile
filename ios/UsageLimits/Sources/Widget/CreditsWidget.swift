//
//  CreditsWidget.swift
//  UsageLimitsWidget
//
//  Prepaid and API balances on the Home Screen: one account on the small tile, three on the
//  medium, six on the large, worst first. Lock Screen accessories show only the account
//  explicitly selected in Settings. Like the usage tiles this fetches nothing: the app
//  writes the balances into the shared snapshot (`GlanceSnapshot.credits`) and this reads them.
//  The same two invariants hold: nothing is phrased relative to "now" (the data carries its
//  own "As of" clock time), and an unknown amount is an em dash, never a $0.
//

import Foundation
import SwiftUI
import WidgetKit
import UsageLimitsKit

// MARK: - Timeline

struct CreditsEntry: TimelineEntry {
    enum State: Equatable {
        case ready
        case noCredits
        case notSelected
        case unavailable
        case locked
        case unreadable
    }

    let date: Date
    /// Worst first, ranked at `date` so an account that has aged stale stops leading.
    let credits: [GlanceCredit]
    let staleAfter: TimeInterval
    let updatedAt: Date?
    let state: State
    // Accessories carry only display text for the selected account, never the Home Screen list.
    var accessory: CreditAccessoryReading? = nil

    static func empty(at date: Date, state: State) -> Self {
        Self(date: date, credits: [], staleAfter: Severity.staleAfter, updatedAt: nil, state: state)
    }
}

struct CreditsProvider: TimelineProvider {

    /// The app asks WidgetKit to reload on every publish; this is the fallback for a tile the
    /// app has not touched, and it also picks up the aging boundaries below.
    private static let routineReloadInterval: TimeInterval = 4 * 60 * 60

    func placeholder(in context: Context) -> CreditsEntry {
        // The empty state, not sample amounts: a gallery preview must not invent a balance.
        .empty(at: Date(), state: .noCredits)
    }

    func getSnapshot(in context: Context, completion: @escaping (CreditsEntry) -> Void) {
        guard !context.isPreview else { return completion(placeholder(in: context)) }
        completion(CreditsSource(load: Self.load(), family: context.family).entry(at: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CreditsEntry>) -> Void) {
        let source = CreditsSource(load: Self.load(), family: context.family)
        let now = Date()
        let entries = source.entries(from: now)
        // A balance file locked before first unlock asks again promptly, like the usage tiles.
        let reload = entries.first?.state == .locked
            ? WidgetReloadPolicy.lockedRetryDate(now: now) : now.addingTimeInterval(Self.routineReloadInterval)
        completion(Timeline(entries: entries, policy: .after(reload)))
    }

    private static func load() -> GlanceSnapshotCodec.CreditsLoad {
        guard let url = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: SnapshotCache.appGroupID) else { return .missing }
        return GlanceSnapshotCodec.loadCredits(fromDirectory: url)
    }
}

/// Resolve the family before building any entries: an absent pin never means “use the worst”.
enum CreditsSource {
    case home(GlanceSnapshot, updatedAt: Date?)
    case pinned(GlanceCredit, staleAfter: TimeInterval)
    case empty(CreditsEntry.State)

    init(load: GlanceSnapshotCodec.CreditsLoad, family: WidgetFamily) {
        switch load {
        case .loaded(let snapshot):
            switch family {
            case .systemSmall, .systemMedium, .systemLarge:
                guard !snapshot.credits.isEmpty else {
                    self = .empty(.noCredits)
                    return
                }
                let home = snapshot.homeScreenCredits
                self = .home(home, updatedAt: home.credits.lazy.compactMap(\.fetchedAt).max())
            default:
                guard let id = snapshot.lockScreenCreditID else {
                    self = .empty(snapshot.lockScreenCreditUnavailable ? .unavailable : .notSelected)
                    return
                }
                guard let selected = snapshot.credits.first(where: { $0.id == id }) else {
                    self = .empty(.unavailable)
                    return
                }
                self = .pinned(selected, staleAfter: snapshot.staleAfter)
            }
        case .empty, .missing: self = .empty(.noCredits)
        case .unreadable: self = .empty(.locked)
        case .corrupt: self = .empty(.unreadable)
        }
    }

    func entry(at date: Date) -> CreditsEntry {
        switch self {
        case .home(let snapshot, let updatedAt):
            return CreditsEntry(date: date, credits: snapshot.creditsByUrgency(at: date),
                staleAfter: snapshot.staleAfter, updatedAt: updatedAt, state: .ready)
        case .pinned(let credit, let staleAfter):
            return CreditsEntry(date: date, credits: [], staleAfter: staleAfter, updatedAt: credit.fetchedAt,
                state: .ready, accessory: CreditAccessoryReading(credit: credit, date: date, staleAfter: staleAfter))
        case .empty(let state): return .empty(at: date, state: state)
        }
    }

    func entries(from now: Date) -> [CreditsEntry] {
        var dates: Set<Date> = [now]
        switch self {
        case .home(let snapshot, _):
            for credit in snapshot.credits {
                if let date = credit.staleDate(staleAfter: snapshot.staleAfter), date > now { dates.insert(date) }
            }
        case .pinned(let credit, let staleAfter):
            if let date = credit.staleDate(staleAfter: staleAfter), date > now {
                switch credit.pinStatus(at: now, staleAfter: staleAfter) {
                case .balance, .unlimited, .exhausted: dates.insert(date)
                case .stale, .failed, .unknown: break
                }
            }
        case .empty: break
        }
        return dates.sorted().map(entry(at:))
    }
}

// MARK: - Views

/// systemSmall: the account that most needs topping up.
struct CreditsSmallView: View {
    let entry: CreditsEntry
    var ink: WidgetInk = .light

    var body: some View {
        Group {
            if let credit = entry.credits.first {
                CreditsSmallContent(credit: credit, date: entry.date, staleAfter: entry.staleAfter, ink: ink)
            } else {
                CreditsEmptyView(state: entry.state, ink: ink)
            }
        }
        .widgetBackground(UsageColors.ground)
        .widgetURL(DeepLink.glance)
    }
}

/// One account on a medium or large tile.
private struct CreditRow: View {
    let credit: GlanceCredit
    let now: Date
    let staleAfter: TimeInterval
    let ink: WidgetInk

    var body: some View {
        let severity = credit.severity(at: now, staleAfter: staleAfter)
        let showsStaleMarker = severity == .stale && credit.fetchedAt != nil && credit.statusMessage == nil
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                // A healthy balance is the default and leaves the slot empty, so titles align.
                Circle().fill(severity == .healthy ? Color.clear : SeverityPalette.accent(severity))
                    .frame(width: 6, height: 6)
                    .accessibilityLabel(SeverityPalette.label(severity))
                    .accessibilityHidden(showsStaleMarker)
                Text(verbatim: credit.title).usageFont(.bodyStrong)
                    .foregroundColor(ink.primary).lineLimit(1)
                Spacer(minLength: 4)
                if showsStaleMarker {
                    Text(verbatim: SeverityPalette.label(.stale)).usageFont(.micro)
                        .foregroundColor(ink.secondary).lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Text(verbatim: credit.headlineText)
                    .usageFont(credit.balances.isEmpty ? .small : .rowMoney)
                    .foregroundColor(credit.balances.isEmpty ? ink.secondary : ink.primary)
                    .lineLimit(1)
            }
            CreditBar(remainingPercent: credit.balances.first?.remainingPercent, severity: severity, ink: ink)
            if let message = credit.statusMessage.map({ DisplayText.stored($0) }) ?? credit.extraText {
                Text(verbatim: message).usageFont(.micro).foregroundColor(ink.secondary).lineLimit(1)
            }
        }
    }
}

/// systemMedium (3) and systemLarge (6): the lowest balances first.
struct CreditsListView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let entry: CreditsEntry
    let limit: Int
    var ink: WidgetInk = .light

    /// A row clipped mid-bar is worse than an honest "+N more".
    private var visibleLimit: Int {
        dynamicTypeSize >= .xLarge ? max(limit - 1, 1) : limit
    }

    var body: some View {
        Group {
            if entry.credits.isEmpty {
                CreditsEmptyView(state: entry.state, ink: ink)
            } else {
                let shown = Array(entry.credits.prefix(visibleLimit))
                // The shorter medium tile needs room for a stacked header at larger text sizes.
                VStack(alignment: .leading, spacing: limit == 3 && dynamicTypeSize >= .xLarge ? 2 : 8) {
                    header
                    ForEach(shown) { credit in
                        CreditRow(credit: credit, now: entry.date, staleAfter: entry.staleAfter, ink: ink)
                    }
                    let hidden = entry.credits.count - shown.count
                    if hidden > 0 {
                        Text(verbatim: String(localized: "+\(hidden) more"))
                            .usageFont(.micro).foregroundColor(ink.tertiary)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .widgetBackground(UsageColors.ground)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .widgetURL(DeepLink.glance)
    }

    @ViewBuilder
    private var header: some View {
        let title = Text("Credits").usageFont(.smallStrong).foregroundColor(ink.secondary)
        if let asOf = GlanceText.latestUpdateLine(updatedAt: entry.updatedAt, now: entry.date) {
            let update = Text(verbatim: asOf).usageFont(.micro).foregroundColor(ink.tertiary)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    title.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 4)
                    update.fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 0) {
                    title
                    update.fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            title
        }
    }
}

extension CreditsEntry.State {
    var title: String {
        switch self {
        case .locked: return String(localized: "Locked")
        case .unreadable: return String(localized: "Can't read balances")
        case .ready: return String(localized: "Credits")
        case .notSelected: return String(localized: "No credit account selected")
        case .unavailable: return String(localized: "Unavailable")
        case .noCredits: return String(localized: "No credit balances")
        }
    }

    var detail: String {
        switch self {
        case .locked: return String(localized: "Unlock this device to see your balances")
        case .unreadable: return String(localized: "Open UsageLimits to rebuild the data")
        case .notSelected: return String(localized: "Choose a credit account in Settings to show it here")
        case .unavailable: return String(localized: "The selected credit account is no longer available")
        case .ready: return String(localized: "Balance and freshness appear here")
        case .noCredits: return String(localized: "Add one in UsageLimits to see what is left to spend")
        }
    }

    var spoken: String { String(localized: "Credit widget: \(title). \(detail)") }
}

struct CreditsEmptyView: View {
    let state: CreditsEntry.State
    var ink: WidgetInk = .light

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(state.title).usageFont(.bodyStrong).foregroundColor(ink.primary)
            Text(state.detail).usageFont(.small).foregroundColor(ink.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.spoken)
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// No provider error text, account identifier or secondary balances enter the accessory archive.
struct CreditAccessoryReading {
    let title: String
    let value: String
    let detail: String?
    let status: CreditPinStatus

    init(credit: GlanceCredit, date: Date, staleAfter: TimeInterval) {
        title = credit.title
        status = credit.pinStatus(at: date, staleAfter: staleAfter)
        switch status {
        case .failed:
            value = credit.balances.isEmpty ? String(localized: "Read error") : String(localized: "Update error")
            detail = nil
        case .unknown:
            value = credit.balances.isEmpty ? SeverityPalette.label(.unknown) : String(localized: "Unavailable")
            detail = nil
        case .stale:
            value = SeverityPalette.label(.stale)
            detail = credit.headlineText
        case .unlimited:
            value = credit.headlineText
            detail = credit.headline.map { balance in
                let spent = CreditFormat.string(balance.amount, currency: balance.currency)
                return String(localized: "\(spent) spent this month")
            }
        case .exhausted:
            value = SeverityPalette.label(.exhausted)
            detail = credit.headlineText
        case .balance:
            value = credit.headlineText
            detail = GlanceText.asOfLine(updatedAt: credit.fetchedAt, now: date)
        }
    }

    /// Put the result first; the inline host may truncate the user-entered name.
    var compact: String {
        let secondary = (status == .stale || status == .exhausted) ? detail ?? title : title
        return String(localized: "\(value) · \(secondary)")
    }

    var spoken: String {
        [title, value, detail].compactMap { $0 }.joined(separator: ", ")
    }
}

struct CreditsAccessoryView: View {
    @Environment(\.redactionReasons) private var redactionReasons
    let family: WidgetFamily
    let entry: CreditsEntry

    var body: some View {
        Group {
            if redactionReasons.contains(.privacy) {
                notice(.locked)
            } else if let reading = entry.accessory {
                content(reading)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(reading.spoken)
                    .privacySensitive()
            } else {
                notice(entry.state)
            }
        }
        .foregroundStyle(.primary)
        .widgetBackground(nil)
    }

    @ViewBuilder private func content(_ reading: CreditAccessoryReading) -> some View {
        switch family {
        case .accessoryInline:
            Text(verbatim: reading.compact).lineLimit(1)
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                VStack(spacing: 1) {
                    Text(verbatim: reading.title).font(.caption2)
                    Text(verbatim: reading.value).font(.caption.weight(.semibold))
                }
                .lineLimit(1).minimumScaleFactor(0.55)
                .padding(.horizontal, 5)
            }
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        default:
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: reading.title).font(.caption)
                Text(verbatim: reading.value).font(.headline)
                if let detail = reading.detail { Text(verbatim: detail).font(.caption2) }
            }
            .lineLimit(1).minimumScaleFactor(0.65)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
    }

    private func notice(_ state: CreditsEntry.State) -> some View {
        let title = state == .notSelected ? String(localized: "Pin in Settings") : state.title
        return Text(verbatim: title)
            .font(.caption).lineLimit(family == .accessoryInline ? 1 : 2)
            .multilineTextAlignment(.center).minimumScaleFactor(0.65)
            .accessibilityLabel(state.spoken)
    }
}

struct CreditsEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: CreditsEntry

    var body: some View {
        switch family {
        case .systemLarge: CreditsListView(entry: entry, limit: 6).privacySensitive()
        case .systemMedium: CreditsListView(entry: entry, limit: 3).privacySensitive()
        case .systemSmall: CreditsSmallView(entry: entry).privacySensitive()
        default: CreditsAccessoryView(family: family, entry: entry)
        }
    }
}

// MARK: - Widget

struct CreditsWidget: Widget {

    /// Never changed once shipped: the kind identifies a PLACED tile.
    private static let kind = "com.usagelimits.widget.credits"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: CreditsProvider()) { entry in
            CreditsEntryView(entry: entry)
        }
        .configurationDisplayName("Credits")
        .description("Lowest balances on the Home Screen, one selected credit account on the Lock Screen.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge,
                            .accessoryRectangular, .accessoryCircular, .accessoryInline])
    }
}
