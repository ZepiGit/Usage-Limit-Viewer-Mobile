import XCTest
@testable import UsageLimitsKit

final class HistoryStorageTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    private func account(_ id: String = "a") -> ProviderAccount {
        ProviderAccount(id: id, provider: .codex, externalAccountID: id, email: nil, displayName: nil, plan: nil,
                        credentialReference: "ref-\(id)", createdAt: date(125), lastSuccessfulSync: nil)
    }

    private func repository(at now: Date) -> AccountRepository {
        AccountRepository(directory: directory, now: { now })
    }

    private struct StoredHistory: Decodable {
        let samples: [UsageSample]?
    }

    private struct Table: Decodable {
        let description: String
        let samples: [Sample]
        let steps: [Step]
    }

    private struct Sample: Decodable {
        let id: String
        let atMs: Int64
        let resetMs: Int64?
        let used: Double

        var sample: UsageSample {
            UsageSample(windowID: id, fetchedAt: date(atMs), resetAt: resetMs.map(date), usedPercent: used)
        }
    }

    private struct Window: Decodable {
        let id: String
        let resetMs: Int64?
        let used: Double?
        let measured: Bool

        var window: UsageWindow {
            UsageWindow(id: id, label: id, category: .other, usedPercent: used, periodSeconds: nil,
                        resetAt: resetMs.map(date), exhausted: false, measured: measured)
        }
    }

    private struct Step: Decodable {
        enum Operation: String, Decodable { case login, ok, partial, failed, failure }
        let name: String
        let operation: Operation
        let atMs: Int64
        let windows: [Window]
        let retryAfterMs: Int64?
        let measurementMs: Int64?
        let cooldownMs: Int64?
        let keep: [Int]

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "operation", "atMs", "windows", "retryAfterMs",
                                           "measurementMs", "cooldownMs", "keep"])
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: Keys("name"))
            operation = try c.decode(Operation.self, forKey: Keys("operation"))
            atMs = try c.decode(Int64.self, forKey: Keys("atMs"))
            windows = try c.decode([Window].self, forKey: Keys("windows"))
            retryAfterMs = try c.decodeIfPresent(Int64.self, forKey: Keys("retryAfterMs"))
            measurementMs = try c.decodeIfPresent(Int64.self, forKey: Keys("measurementMs"))
            cooldownMs = try c.decodeIfPresent(Int64.self, forKey: Keys("cooldownMs"))
            keep = try c.decode([Int].self, forKey: Keys("keep"))
        }

        func write(to repository: AccountRepository, account: ProviderAccount) async throws {
            let time = date(atMs)
            let retry = retryAfterMs.map { Double($0) / 1000 }
            switch operation {
            case .failure:
                let outcome: SyncOutcome = if let retry {
                    .rateLimited(accountID: account.id, message: "Rate limited", retryAfter: retry)
                } else {
                    .failure(accountID: account.id, message: "Offline")
                }
                try await repository.record(outcome, at: time)
            case .login:
                try await repository.upsert(account, initialUsage: UsageResult(windows: windows.map(\.window)), at: time)
            case .ok, .partial, .failed:
                let result = UsageResult(windows: windows.map(\.window),
                    status: try XCTUnwrap(SnapshotStatus(rawValue: operation.rawValue)),
                    rateLimit: retry.map { .init(retryAfter: $0) })
                try await repository.record(.success(accountID: account.id, result: result), at: time)
            }
        }
    }

    func testCommittedSamplesAttemptsAndCooldownsSurviveReopeningTheRegister() async throws {
        let data = try Data(contentsOf: SharedVectors.file("usage-history-storage.json"))
        let table = try SharedVectors.parse(Table.self, from: data)
        XCTAssertFalse(table.steps.isEmpty)
        let original = account()
        var store = repository(at: original.createdAt)
        try await store.upsert(original)
        for step in table.steps {
            try await step.write(to: store, account: original)
            store = repository(at: date(step.atMs))
            let entries = try await store.checkedUsage()
            let usage = try XCTUnwrap(entries.first, step.name)
            XCTAssertEqual(usage.account.createdAt, original.createdAt, step.name)
            XCTAssertEqual(usage.measurementAt, step.measurementMs.map(date), step.name)
            XCTAssertEqual(usage.account.lastSuccessfulSync, step.measurementMs.map(date), step.name)
            XCTAssertEqual(usage.snapshot?.lastAttemptAt, date(step.atMs), step.name)
            XCTAssertEqual(usage.automaticSyncNotBefore, step.cooldownMs.map { Double($0) / 1000 }, step.name)
            let expected = step.keep.map { table.samples[$0].sample }
            let samples = try await store.history(accountID: original.id)
            XCTAssertEqual(samples, expected, step.name)
            // A filtered read alone cannot tell whether old samples were actually removed.
            let file = try Data(contentsOf: directory.appendingPathComponent(AccountRepository.fileName))
            let records = try SnapshotJSON.decoder().decode([StoredHistory].self, from: file)
            XCTAssertEqual(records.first?.samples ?? [], expected, step.name)
        }
    }

    private var reading: UsageResult {
        UsageResult(windows: [UsageWindow(id: "a", label: "A", category: .other, usedPercent: 30,
                                         periodSeconds: nil, resetAt: nil, exhausted: false)])
    }

    func testLegacySnapshotIsNotBackfilledAndNewMeasurementsSurviveAnUpgrade() async throws {
        for status in ["ok", "failed"] {
            let legacy = """
            [{"account":{"id":"a","provider":"codex","externalAccountID":"a","credentialReference":"ref-a",
              "createdAt":"1970-01-01T00:00:00Z"},"automaticSyncNotBefore":900,
              "snapshot":{"accountID":"a","fetchedAt":"1970-01-01T00:00:01Z","status":"\(status)",
              "windows":[{"id":"a","label":"A","category":"weekly","usedPercent":35,"exhausted":false}]}}]
            """
            try Data(legacy.utf8).write(to: directory.appendingPathComponent(AccountRepository.fileName))
            let store = repository(at: date(2000))
            let entries = try await store.checkedUsage()
            let entry = try XCTUnwrap(entries.first)
            XCTAssertEqual(entry.snapshot?.windows.first?.usedPercent, 35)
            XCTAssertEqual(entry.measurementAt, date(1000))
            XCTAssertEqual(entry.automaticSyncNotBefore, 900)
            let empty = try await store.history(accountID: "a")
            XCTAssertTrue(empty.isEmpty)
            try await store.record(.success(accountID: "a", result: reading), at: date(2000))
            let samples = try await repository(at: date(2000)).history(accountID: "a")
            XCTAssertEqual(samples, [UsageSample(windowID: "a", fetchedAt: date(2000), resetAt: nil, usedPercent: 30)])
        }
    }

    func testReconnectKeepsHistoryButDisconnectRejectsAnOldInFlightReading() async throws {
        let now = date(1000)
        let store = repository(at: now)
        try await store.upsert(account(), initialUsage: reading)
        try await store.upsert(account("other"), initialUsage: reading)
        try await store.record(.rateLimited(accountID: "a", message: "Rate limited", retryAfter: nil), at: now)
        try await store.upsert(account())
        let entries = try await store.checkedUsage()
        let original = try XCTUnwrap(entries.first { $0.account.id == "a" })
        XCTAssertEqual(original.automaticSyncNotBefore, 901)
        let expected = [UsageSample(windowID: "a", fetchedAt: now, resetAt: nil, usedPercent: 30)]
        let samples = try await store.history(accountID: "a")
        XCTAssertEqual(samples, expected)
        let aged = try await repository(at: now.addingTimeInterval(UsageTrends.retention + 1)).history(accountID: "a")
        XCTAssertTrue(aged.isEmpty)
        try await store.remove(id: "a")
        try await store.upsert(account())
        try await store.record(.success(accountID: "a", result: reading), at: now,
                               accountCreatedAt: original.account.createdAt, accountInstanceID: original.account.instanceID)
        let reopened = repository(at: now)
        let replacement = try await reopened.history(accountID: "a")
        let other = try await reopened.history(accountID: "other")
        XCTAssertTrue(replacement.isEmpty)
        XCTAssertEqual(other, expected)
        let after = try await reopened.checkedUsage()
        let entry = try XCTUnwrap(after.first { $0.account.id == "a" })
        XCTAssertNil(entry.snapshot)
        XCTAssertNil(entry.automaticSyncNotBefore)
    }

    func testARejectedWriteDoesNotAdvanceTheSnapshotOrHistory() async throws {
        let store = repository(at: date(2000))
        try await store.upsert(account(), initialUsage: reading, at: date(1000))
        try await store.upsert(account("b"))
        let before = try await store.checkedUsage()
        let samples = try await store.history(accountID: "a")
        let file = directory.appendingPathComponent(AccountRepository.fileName)
        try FileManager.default.moveItem(at: file, to: directory.appendingPathComponent("saved"))
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        do {
            try await store.record(.success(accountID: "a", result: reading), at: date(2000))
            XCTFail("a directory cannot be replaced by an atomic file write")
        } catch is CocoaError {
            // File replacement can report different write errors on Darwin and Linux.
        }
        let after = try await store.checkedUsage()
        let afterSamples = try await store.history(accountID: "a")
        XCTAssertEqual(after, before)
        XCTAssertEqual(afterSamples, samples)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: directory.appendingPathComponent("saved"), to: file)
        try await store.record(.success(accountID: "b", result: reading), at: date(2000))
        let reopened = repository(at: date(2000))
        let recovered = try await reopened.history(accountID: "a")
        XCTAssertEqual(recovered, samples, "a later commit must not publish the rejected history")
    }
}

private func date(_ milliseconds: Int64) -> Date {
    Date(timeIntervalSince1970: Double(milliseconds) / 1000)
}
