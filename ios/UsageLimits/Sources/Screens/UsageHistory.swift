import Foundation
import SwiftUI
import UsageLimitsKit

struct UsageHistory: View {
    @Environment(\.usageAppearance) private var appearance
    @Environment(\.locale) private var locale
    @EnvironmentObject private var store: UsageStore
    private var colors: UsagePalette { appearance.colors }

    let accountID: String
    let snapshot: UsageSnapshot

    private struct Request: Equatable {
        let snapshot: UsageSnapshot
        let retry: Int
    }

    @State private var retry = 0
    @State private var history: [String: [UsageSample]]?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Daily consumption")
                .usageFont(.section)
                .foregroundStyle(colors.ink)
                .accessibilityAddTraits(.isHeader)
            if failed || store.container == nil {
                UsageCard {
                    Text("Could not read the usage history on this device.")
                        .usageFont(.body)
                        .foregroundStyle(colors.ink)
                    if store.container != nil {
                        Button("Retry") { retry += 1 }.buttonStyle(TextActionStyle())
                    }
                }
            } else if let history {
                Text("Observed increases in percentage points over the last seven days. Gaps and resets can hide usage. Bars compare days within each limit.")
                    .usageFont(.small)
                    .foregroundStyle(colors.muted)
                charts(history)
            } else {
                Text("Loading usage").usageFont(.small).foregroundStyle(colors.muted)
                SkeletonBar(height: 16)
            }
        }
        .task(id: Request(snapshot: snapshot, retry: retry)) {
            guard let container = store.container else { return }
            failed = false
            history = nil
            do {
                let samples = try await container.repository.history(accountID: accountID)
                try Task.checkCancellation()
                history = Dictionary(grouping: samples, by: \.windowID)
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    private func charts(_ history: [String: [UsageSample]]) -> some View {
        let now = store.now
        let calendar = store.presentationCalendar
        let date = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
            .day().month(.abbreviated)
        let severity = snapshot.severity(at: now, staleAfter: store.settings.staleAfter)
        let stale = store.registerUnreadable || ReadingValidity.aged(severity) != .current
        return UsageCard {
            ForEach(snapshot.windows, id: \.id) { window in
                if window.id != snapshot.windows.first?.id { LedgerDivider(inset: 0) }
                let samples = history[window.id] ?? []
                let days = UsageTrends.daily(samples: samples, windowID: window.id, now: now, calendar: calendar)
                let title = windowTitle(window)
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: title)
                        .usageFont(.bodyStrong)
                        .foregroundStyle(colors.ink)
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: forecast(window, samples: samples, now: now, stale: stale))
                        .usageFont(.small)
                        .foregroundStyle(colors.muted)
                    if let peak = days.lazy.compactMap(\.percentagePoints).max() {
                        ForEach(days, id: \.day) { day in
                            let label = calendar.isDate(day.day, inSameDayAs: now)
                                ? String(localized: "Today") : day.day.formatted(date)
                            HistoryDay(window: title, label: label, points: day.percentagePoints, peak: peak)
                        }
                    } else {
                        Text("Daily totals need two comparable readings in the same reset period.")
                            .usageFont(.small)
                            .foregroundStyle(colors.muted)
                    }
                }
            }
        }
    }

    private func windowTitle(_ window: UsageWindow) -> String {
        let label = DisplayText.windowLabel(window.label, category: window.category, scope: window.scope)
        guard let group = window.group, group != label else { return label }
        return String(localized: "\(group) · \(label)")
    }

    private func forecast(_ window: UsageWindow, samples: [UsageSample], now: Date, stale: Bool) -> String {
        if window.resetDue(fetchedAt: snapshot.fetchedAt, at: now) {
            return String(localized: "Reset due. Refresh for a new forecast.")
        }
        if stale || snapshot.isStale(at: now) || !window.measured {
            return String(localized: "Refresh for a current forecast.")
        }
        if window.severity == .exhausted { return String(localized: "This limit has been reached.") }
        guard window.resetAt != nil else { return String(localized: "No forecast without a reset time.") }
        guard let date = UsageTrends.forecast(samples: samples, window: window, snapshot: snapshot, now: now) else {
            return String(localized: "No reliable forecast before the next reset.")
        }
        let duration = Countdown.format(until: date, from: now, texts: LocalizedCountdownTexts())
        return String(localized: "At your recent pace, you may reach this limit in \(duration).")
    }
}

private struct HistoryDay: View {
    @Environment(\.usageAppearance) private var appearance
    @Environment(\.locale) private var locale
    private var colors: UsagePalette { appearance.colors }

    let window: String
    let label: String
    let points: Double?
    let peak: Double
    @ScaledMetric(relativeTo: .caption) private var barHeight: CGFloat = 8

    private var figure: String {
        guard let points else { return String(localized: "No data") }
        if points > 0 && points < 0.1 { return String(localized: "<0.1") }
        return points.formatted(.number.locale(locale).precision(.fractionLength(0...1)))
    }

    var body: some View {
        let value = figure
        let date = Text(verbatim: label).usageFont(.small).foregroundStyle(colors.muted)
        let amount = Text(verbatim: value)
            .usageFont(points == nil ? .small : .compactFigure)
            .foregroundStyle(points == nil ? colors.muted : colors.ink)
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    date
                    Spacer(minLength: 0)
                    amount
                }
                VStack(alignment: .leading, spacing: 4) { date; amount }
            }
            if let points {
                // A day can span several reset periods. Compare it to the peak, not to one quota.
                UsageBar(remainingPercent: peak > 0 ? points / peak * 100 : 0, severity: .healthy, height: barHeight)
            } else {
                Color.clear.frame(height: barHeight)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(points == nil
            ? String(localized: "\(window) · \(label): no data")
            : String(localized: "\(window) · \(label), percentage points: \(value)"))
    }
}
