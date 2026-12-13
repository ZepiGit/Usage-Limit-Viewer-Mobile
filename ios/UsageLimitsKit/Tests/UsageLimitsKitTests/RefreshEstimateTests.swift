import XCTest
@testable import UsageLimitsKit

final class RefreshEstimateTests: XCTestCase {
    private struct File: Decodable {
        let description: String
        let readingRule: String
        let readingNow: TimeInterval
        let readingMinutes: Int
        let readings: [Reading]
        let vectors: [Vector]
    }

    private struct Reading: Decodable {
        let name: String
        let status: SnapshotStatus
        let lastSuccessfulSync: TimeInterval?
        let fetchedAt: TimeInterval
        let lastAttemptAt: TimeInterval
        let hasWindow: Bool
        let resetCreditCount: Int?
        let measurement: TimeInterval?
        let next: TimeInterval

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "status", "lastSuccessfulSync", "fetchedAt", "lastAttemptAt",
                "hasWindow", "resetCreditCount", "measurement", "next"])
            let values = try decoder.container(keyedBy: Keys.self)
            name = try values.decode(String.self, forKey: Keys("name"))
            status = try values.decode(SnapshotStatus.self, forKey: Keys("status"))
            lastSuccessfulSync = try values.decodeIfPresent(TimeInterval.self, forKey: Keys("lastSuccessfulSync"))
            fetchedAt = try values.decode(TimeInterval.self, forKey: Keys("fetchedAt"))
            lastAttemptAt = try values.decode(TimeInterval.self, forKey: Keys("lastAttemptAt"))
            hasWindow = try values.decode(Bool.self, forKey: Keys("hasWindow"))
            resetCreditCount = try values.decodeIfPresent(Int.self, forKey: Keys("resetCreditCount"))
            measurement = try values.decodeIfPresent(TimeInterval.self, forKey: Keys("measurement"))
            next = try values.decode(TimeInterval.self, forKey: Keys("next"))
        }
    }

    func testFailedAttemptsAdvanceEstimateWithoutInventingMeasurements() throws {
        let data = try Data(contentsOf: SharedVectors.file("refresh-estimate.json"))
        let file = try SharedVectors.parse(File.self, from: data)
        XCTAssertFalse(file.readings.isEmpty)
        let window = UsageWindow(id: "week", label: "Week", category: .weekly, usedPercent: 40,
            periodSeconds: nil, resetAt: nil, exhausted: false)
        for reading in file.readings {
            let account = ProviderAccount(id: "a", provider: .codex, externalAccountID: "a", email: nil,
                displayName: nil, plan: nil, credentialReference: "ref", createdAt: .distantPast,
                lastSuccessfulSync: reading.lastSuccessfulSync.map(Date.init(timeIntervalSince1970:)))
            let snapshot = UsageSnapshot(accountID: account.id, fetchedAt: Date(timeIntervalSince1970: reading.fetchedAt),
                status: reading.status, windows: reading.hasWindow ? [window] : [], resetCreditCount: reading.resetCreditCount,
                lastAttemptAt: Date(timeIntervalSince1970: reading.lastAttemptAt))
            let usage = AccountUsage(account: account, snapshot: snapshot)
            XCTAssertEqual(usage.measurementAt?.timeIntervalSince1970, reading.measurement, reading.name)
            let estimate = RefreshEstimate(lastAttemptAt: usage.snapshot?.lastAttemptAt,
                intervalMinutes: file.readingMinutes, notBefore: usage.automaticSyncNotBefore,
                now: Date(timeIntervalSince1970: file.readingNow))
            XCTAssertEqual(estimate.nextAt?.timeIntervalSince1970, reading.next, reading.name)
        }
    }

    private struct Vector: Decodable {
        let name: String
        let now: TimeInterval
        let attempt: TimeInterval?
        let minutes: Int
        let deadline: TimeInterval?
        let next: TimeInterval?
        let cooldown: TimeInterval?

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "now", "attempt", "minutes", "deadline", "next", "cooldown"])
            let values = try decoder.container(keyedBy: Keys.self)
            name = try values.decode(String.self, forKey: Keys("name"))
            now = try values.decode(TimeInterval.self, forKey: Keys("now"))
            attempt = try values.decodeIfPresent(TimeInterval.self, forKey: Keys("attempt"))
            minutes = try values.decode(Int.self, forKey: Keys("minutes"))
            deadline = try values.decodeIfPresent(TimeInterval.self, forKey: Keys("deadline"))
            next = try values.decodeIfPresent(TimeInterval.self, forKey: Keys("next"))
            cooldown = try values.decodeIfPresent(TimeInterval.self, forKey: Keys("cooldown"))
        }
    }

    func testIntervalEstimatesRespectCooldownAndOmitPassedTimes() throws {
        let data = try Data(contentsOf: SharedVectors.file("refresh-estimate.json"))
        let vectors = try SharedVectors.parse(File.self, from: data).vectors
        XCTAssertFalse(vectors.isEmpty)
        for vector in vectors {
            let estimate = RefreshEstimate(lastAttemptAt: vector.attempt.map(Date.init(timeIntervalSince1970:)),
                intervalMinutes: vector.minutes, notBefore: vector.deadline, now: Date(timeIntervalSince1970: vector.now))
            XCTAssertEqual(estimate.nextAt?.timeIntervalSince1970, vector.next, vector.name)
            XCTAssertEqual(estimate.cooldownUntil?.timeIntervalSince1970, vector.cooldown, vector.name)
        }
    }
}
