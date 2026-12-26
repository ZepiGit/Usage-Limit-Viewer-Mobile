import Foundation

/// A single account's history is keyed by window and fetch time, never by its display label.
public struct UsageSample: Codable, Sendable, Equatable {
    public let windowID: String
    public let fetchedAt: Date
    public let resetAt: Date?
    public let usedPercent: Double

    public init(windowID: String, fetchedAt: Date, resetAt: Date?, usedPercent: Double) {
        self.windowID = windowID
        self.fetchedAt = fetchedAt
        self.resetAt = resetAt
        self.usedPercent = usedPercent
    }
}

/// Nil means no comparable readings. Zero means the meter was observed to stay flat.
public struct DailyUsage: Sendable, Equatable {
    public let day: Date
    public let percentagePoints: Double?
}

public enum UsageTrends {
    private static let days = 7
    // Keep a baseline before the first local day, including weeks with a clock change.
    static let retention: TimeInterval = 8 * 24 * 3600
    // Eight days at five-minute intervals take 2,305 samples per window, including both endpoints.
    static let maxSamples = 32_768
    private static let maxGap: TimeInterval = 4 * 3600
    private static let lookback: TimeInterval = 6 * 3600
    private static let minimumSpan: TimeInterval = 10 * 60

    public static func samples(snapshot: UsageSnapshot) -> [UsageSample] {
        guard !snapshot.failed else { return [] }
        return snapshot.windows.compactMap { $0.sample(at: snapshot.fetchedAt) }
    }

    /// Pass the previous history followed by the new readings; a corrected reading wins a tie.
    public static func retained(samples: [UsageSample], now: Date) -> [UsageSample] {
        let cutoff = now.addingTimeInterval(-retention)
        var history = ordered(samples) {
            (cutoff...now).contains($0.fetchedAt) && (0...100).contains($0.usedPercent)
        }
        if history.count > maxSamples { history.removeFirst(history.count - maxSamples) }
        return history
    }

    /// Attribute a delta to the local day it was observed, without interpolating across missing days.
    public static func daily(
        samples: [UsageSample], windowID: String, now: Date, calendar: Calendar = .current
    ) -> [DailyUsage] {
        let starts = (1 - days...0).compactMap { offset in
            calendar.date(byAdding: .day, value: offset, to: now).map { calendar.startOfDay(for: $0) }
        }
        guard let first = starts.first else { return [] }
        let from = first.addingTimeInterval(-maxGap)
        let history = ordered(samples) { $0.windowID == windowID && (from...now).contains($0.fetchedAt) }
        var totals = [Double?](repeating: nil, count: starts.count)
        var day = 0
        for (previous, current) in zip(history, history.dropFirst()) {
            guard current.fetchedAt >= first, let delta = current.change(since: previous) else { continue }
            while day + 1 < starts.count && current.fetchedAt >= starts[day + 1] { day += 1 }
            totals[day] = (totals[day] ?? 0) + delta
        }
        return starts.indices.map { DailyUsage(day: starts[$0], percentagePoints: totals[$0]) }
    }

    /// Estimated exhaustion only while the current cycle is still open.
    public static func forecast(
        samples: [UsageSample], window: UsageWindow, snapshot: UsageSnapshot, now: Date
    ) -> Date? {
        guard let reset = window.resetAt, reset > now, !snapshot.failed, !snapshot.isStale(at: now),
              let latest = window.sample(at: snapshot.fetchedAt), latest.usedPercent < 100,
              latest.fetchedAt <= now else { return nil }
        let from = now.addingTimeInterval(-lookback)
        let history = ordered(samples) { $0.windowID == window.id && (from...now).contains($0.fetchedAt) }
        guard history.last == latest else { return nil }

        // Walk only the uninterrupted suffix: a correction, reset or gap starts a new baseline.
        var start = history.count - 1
        var recentIncrease = false
        while start > 0 {
            let current = history[start]
            guard let change = current.change(since: history[start - 1]) else { break }
            if change > 0 && now.timeIntervalSince(current.fetchedAt) < Severity.staleAfter { recentIncrease = true }
            start -= 1
        }
        let first = history[start]
        let span = latest.fetchedAt.timeIntervalSince(first.fetchedAt)
        guard recentIncrease, history.count - start >= 3, span >= minimumSpan else { return nil }
        let delay = span * (100 - latest.usedPercent) / (latest.usedPercent - first.usedPercent)
        guard delay < reset.timeIntervalSince(latest.fetchedAt) else { return nil }
        let estimate = latest.fetchedAt.addingTimeInterval((delay * 1000).rounded() / 1000)
        return estimate > now && estimate < reset ? estimate : nil
    }

    private static func ordered(_ samples: [UsageSample], including include: (UsageSample) -> Bool) -> [UsageSample] {
        var result = samples.filter(include)
        result.sort { $0.fetchedAt == $1.fetchedAt ? $0.windowID < $1.windowID : $0.fetchedAt < $1.fetchedAt }
        var kept = 0
        for index in result.indices {
            let sample = result[index]
            if kept > 0, result[kept - 1].fetchedAt == sample.fetchedAt, result[kept - 1].windowID == sample.windowID {
                kept -= 1
            }
            result[kept] = sample
            kept += 1
        }
        result.removeLast(result.count - kept)
        return result
    }

    fileprivate static func comparableInterval(_ interval: TimeInterval) -> Bool {
        interval > 0 && interval <= maxGap
    }
}

/// One detail screen's readings. The repository returns retained samples in fetch order.
public actor HistoryCharts {
    public struct Chart: Sendable, Equatable {
        public let days: [DailyUsage]
        public let estimate: Date?
    }

    private let snapshot: UsageSnapshot
    private let samples: [String: [UsageSample]]
    private var calendar: Calendar?
    private var date: Date?
    private var charts: [String: Chart] = [:]
    private(set) var dailyCalculations = 0
    private(set) var forecasts = 0

    public init(snapshot: UsageSnapshot, retained: [UsageSample]) async {
        self.snapshot = snapshot
        samples = Dictionary(grouping: retained, by: \.windowID)
    }

    public func values(at now: Date, calendar: Calendar) throws -> [String: Chart] {
        if date == now, self.calendar == calendar { return charts }
        let sameDay = self.calendar == calendar && date.map { calendar.isDate($0, inSameDayAs: now) } == true
        var result: [String: Chart] = [:]
        for window in snapshot.windows {
            try Task.checkCancellation()
            let history = samples[window.id] ?? []
            let days: [DailyUsage]
            // A just-loaded reading may still be ahead of the screen clock. Reuse totals only
            // when both instants include all readings, including after a backward clock change.
            if sameDay, let date, let previous = charts[window.id],
               history.last.map({ $0.fetchedAt <= min(date, now) }) ?? true {
                days = previous.days
            } else {
                days = UsageTrends.daily(samples: history, windowID: window.id, now: now, calendar: calendar)
                dailyCalculations += 1
            }
            // The six-hour slope and the last gain's age can change even within one day.
            let estimate = UsageTrends.forecast(samples: history, window: window, snapshot: snapshot, now: now)
            forecasts += 1
            result[window.id] = Chart(days: days, estimate: estimate)
        }
        self.calendar = calendar
        date = now
        charts = result
        return result
    }
}

private extension UsageWindow {
    func sample(at time: Date) -> UsageSample? {
        guard measured, let used = usedPercent, remainingPercent != nil, !hasConflictingAvailability else { return nil }
        return UsageSample(windowID: id, fetchedAt: time, resetAt: resetAt, usedPercent: used)
    }
}

private extension UsageSample {
    func change(since previous: UsageSample) -> Double? {
        guard UsageTrends.comparableInterval(fetchedAt.timeIntervalSince(previous.fetchedAt)),
              previous.resetAt == resetAt, resetAt.map({ $0 > fetchedAt }) ?? true,
              (0...100).contains(previous.usedPercent), usedPercent >= previous.usedPercent, usedPercent <= 100
        else { return nil }
        return usedPercent - previous.usedPercent
    }
}
