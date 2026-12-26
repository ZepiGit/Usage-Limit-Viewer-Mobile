import XCTest
@testable import UsageLimitsKit

final class UsageTrendsTests: XCTestCase {
    private struct Table: Decodable {
        let description: String
        let originMs: Int64
        let vectors: [Vector]
        let retention: Retention
        let capture: Capture

        func time(_ minute: Int) -> Date {
            Date(timeIntervalSince1970: Double(originMs) / 1000 + Double(minute) * 60)
        }

        func sample(_ row: Reading) -> UsageSample {
            UsageSample(windowID: row.id, fetchedAt: time(row.minute), resetAt: row.reset.map(time), usedPercent: row.used)
        }
    }

    private struct Reading: Decodable {
        let id: String
        let minute: Int
        let reset: Int?
        let used: Double

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["id", "minute", "reset", "used"])
            let c = try decoder.container(keyedBy: Keys.self)
            id = try c.decode(String.self, forKey: Keys("id"))
            minute = try c.decode(Int.self, forKey: Keys("minute"))
            reset = try c.decodeIfPresent(Int.self, forKey: Keys("reset"))
            used = try c.decode(Double.self, forKey: Keys("used"))
        }
    }

    private struct Vector: Decodable {
        let name: String
        let zone: String
        let now: Int
        let current: Int
        let readings: [Reading]
        let daily: [Double?]
        let forecast: Int?

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "zone", "now", "current", "readings", "daily", "forecast"])
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: Keys("name"))
            zone = try c.decode(String.self, forKey: Keys("zone"))
            now = try c.decode(Int.self, forKey: Keys("now"))
            current = try c.decode(Int.self, forKey: Keys("current"))
            readings = try c.decode([Reading].self, forKey: Keys("readings"))
            daily = try c.decode([Double?].self, forKey: Keys("daily"))
            forecast = try c.decodeIfPresent(Int.self, forKey: Keys("forecast"))
        }
    }

    private struct Retention: Decodable {
        let now: Int
        let capacity: Int
        let fiveMinuteWindows: [String]
        let dailyAtMidnightUTC: [Double?]
        let readings: [Reading]
        let keep: [Int]
    }

    private struct Capture: Decodable {
        let windows: [Window]
        let ok: [String]
        let partial: [String]
        let failed: [String]
    }

    private struct Window: Decodable {
        let id: String
        let used: Double?
        let measured: Bool
        let exhausted: Bool

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["id", "used", "measured", "exhausted"])
            let c = try decoder.container(keyedBy: Keys.self)
            id = try c.decode(String.self, forKey: Keys("id"))
            used = try c.decodeIfPresent(Double.self, forKey: Keys("used"))
            measured = try c.decode(Bool.self, forKey: Keys("measured"))
            exhausted = try c.decode(Bool.self, forKey: Keys("exhausted"))
        }
    }

    private func vectors() throws -> Table {
        try SharedVectors.parse(Table.self, from: Data(contentsOf: SharedVectors.file("usage-trends.json")))
    }

    func testDailyPointsAndLiveForecastsMatchTheSharedLocalCalendarVectors() throws {
        let table = try vectors()
        XCTAssertFalse(table.vectors.isEmpty)
        for vector in table.vectors {
            let samples = vector.readings.map(table.sample)
            let current = samples[vector.current]
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: vector.zone))
            let now = table.time(vector.now)
            let days = UsageTrends.daily(samples: samples, windowID: current.windowID, now: now, calendar: calendar)
            let today = calendar.startOfDay(for: now)
            let dates = try (-6...0).map { try XCTUnwrap(calendar.date(byAdding: .day, value: $0, to: today)) }
            XCTAssertEqual(days.map(\.day), dates, vector.name)
            XCTAssertEqual(days.map(\.percentagePoints), vector.daily, vector.name)

            func estimate(_ status: SnapshotStatus, measured: Bool = true) -> Date? {
                let window = UsageWindow(id: current.windowID, label: current.windowID, category: .other,
                                         usedPercent: current.usedPercent, periodSeconds: nil, resetAt: current.resetAt,
                                         exhausted: current.usedPercent == 100, measured: measured)
                let snapshot = UsageSnapshot(accountID: "acct", fetchedAt: current.fetchedAt, status: status, windows: [window])
                return UsageTrends.forecast(samples: samples, window: window, snapshot: snapshot, now: now)
            }
            let expected = vector.forecast.map(table.time)
            XCTAssertEqual(estimate(.ok), expected, vector.name)
            if expected != nil {
                XCTAssertNil(estimate(.failed), vector.name)
                XCTAssertNil(estimate(.partial, measured: false), vector.name)
            }
        }
    }

    func testChartsReuseDailyTotalsWithoutFreezingForecastOrFutureReadings() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = now.addingTimeInterval(7200)
        let window = UsageWindow(id: "a", label: "a", category: .other, usedPercent: 80,
            periodSeconds: nil, resetAt: reset, exhausted: false)
        let snapshot = UsageSnapshot(accountID: "acct", fetchedAt: now, status: .ok, windows: [window])
        let samples = [40.0, 60, 80].enumerated().map { index, used in
            UsageSample(windowID: "a", fetchedAt: now.addingTimeInterval(Double(index - 2) * 600),
                resetAt: reset, usedPercent: used)
        }
        let charts = await HistoryCharts(snapshot: snapshot, retained: samples)
        let early = try await charts.values(at: now.addingTimeInterval(-1), calendar: calendar)
        XCTAssertEqual(early["a"]?.days.last?.percentagePoints, 20)
        let current = try await charts.values(at: now, calendar: calendar)
        XCTAssertEqual(current["a"]?.days.last?.percentagePoints, 40)
        XCTAssertEqual(current["a"]?.estimate, now.addingTimeInterval(600))
        for _ in 0..<21 {
            let repeated = try await charts.values(at: now, calendar: calendar)
            XCTAssertEqual(repeated, current)
        }
        let forecastCount = await charts.forecasts
        XCTAssertEqual(forecastCount, 2)
        let expired = try await charts.values(at: now.addingTimeInterval(600), calendar: calendar)
        XCTAssertNil(expired["a"]?.estimate)
        XCTAssertEqual(expired["a"]?.days, current["a"]?.days)
        let dailyCount = await charts.dailyCalculations
        XCTAssertEqual(dailyCount, 2)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let shifted = try await charts.values(at: now, calendar: calendar)
        XCTAssertEqual(shifted["a"]?.days.last?.day, calendar.startOfDay(for: now))
        let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: now))
        let next = try await charts.values(at: tomorrow, calendar: calendar)
        XCTAssertEqual(next["a"]?.days.last?.day, calendar.startOfDay(for: tomorrow))
        XCTAssertNil(next["a"]?.days.last?.percentagePoints)
    }

    func testRetentionKeepsOnlyDistinctCurrentObservationsAndBoundsDenseHistories() throws {
        let table = try vectors()
        let rule = table.retention
        let samples = rule.readings.map(table.sample)
        let now = table.time(rule.now)
        XCTAssertEqual(UsageTrends.retained(samples: samples, now: now), rule.keep.map { samples[$0] })
        let dense = (0...rule.capacity).map { offset in
            UsageSample(windowID: "a", fetchedAt: now.addingTimeInterval(-Double(offset)), resetAt: nil, usedPercent: 2)
        }
        XCTAssertEqual(UsageTrends.retained(samples: dense, now: now), Array(dense.dropLast().reversed()))
    }

    func testFiveMinuteRefreshesPreserveEightDaysAndMidnightIncreasesForEveryWindow() throws {
        let table = try vectors()
        let rule = table.retention
        let day = 24 * 60
        let now = table.time(8 * day)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        var samples: [UsageSample] = []
        for minute in stride(from: 0, through: 8 * day, by: 5) {
            for id in rule.fiveMinuteWindows {
                samples.append(UsageSample(windowID: id, fetchedAt: table.time(minute), resetAt: nil,
                                           usedPercent: Double(minute / day)))
            }
        }
        let history = UsageTrends.retained(samples: samples, now: now)
        for id in rule.fiveMinuteWindows {
            let days = UsageTrends.daily(samples: history, windowID: id, now: now, calendar: calendar)
            XCTAssertEqual(days.map(\.percentagePoints), rule.dailyAtMidnightUTC, id)
        }
        XCTAssertEqual(history.count, samples.count)
    }

    func testOnlyMeasuredUsableWindowsEnterHistoryOnASuccessfulRead() throws {
        let table = try vectors()
        let rule = table.capture
        let windows = rule.windows.map {
            UsageWindow(id: $0.id, label: $0.id, category: .other, usedPercent: $0.used, periodSeconds: nil,
                        resetAt: table.time(10), exhausted: $0.exhausted, measured: $0.measured)
        }
        let cases: [(SnapshotStatus, [String])] = [(.ok, rule.ok), (.partial, rule.partial), (.failed, rule.failed)]
        for (status, ids) in cases {
            let snapshot = UsageSnapshot(accountID: "acct", fetchedAt: table.time(0), status: status, windows: windows)
            let expected = try ids.map { id in
                UsageSample(windowID: id, fetchedAt: table.time(0), resetAt: table.time(10),
                            usedPercent: try XCTUnwrap(rule.windows.first { $0.id == id }?.used))
            }
            XCTAssertEqual(UsageTrends.samples(snapshot: snapshot), expected, status.rawValue)
        }
    }
}
