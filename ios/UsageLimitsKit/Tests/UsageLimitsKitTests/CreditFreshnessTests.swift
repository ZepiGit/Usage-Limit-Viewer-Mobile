import XCTest
@testable import UsageLimitsKit

final class CreditFreshnessTests: XCTestCase {
    private struct VectorFile: Decodable {
        let vectors: [Vector]

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["description", "vectors"])
            let values = try decoder.container(keyedBy: Keys.self)
            _ = try values.decode(String.self, forKey: Keys("description"))
            vectors = try values.decode([Vector].self, forKey: Keys("vectors"))
        }
    }

    private struct Vector: Decodable {
        let name: String
        let at: Date?
        let amount: Decimal?
        let limitUntil: TimeInterval?
        let success: Date?
        let balance: Decimal?
        let cooldown: TimeInterval?

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "at", "amount", "limitUntil", "success", "balance", "cooldown"])
            let values = try decoder.container(keyedBy: Keys.self)
            func seconds(_ key: String) throws -> TimeInterval? {
                try values.decodeIfPresent(Int64.self, forKey: Keys(key)).map { Double($0) / 1_000 }
            }
            name = try values.decode(String.self, forKey: Keys("name"))
            at = try seconds("at").map(Date.init(timeIntervalSince1970:))
            amount = try values.decodeIfPresent(Decimal.self, forKey: Keys("amount"))
            limitUntil = try seconds("limitUntil")
            success = try seconds("success").map(Date.init(timeIntervalSince1970:))
            balance = try values.decodeIfPresent(Decimal.self, forKey: Keys("balance"))
            cooldown = try seconds("cooldown")
        }
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testEditingLegacyAccountKeepsItsIdentityAndReading() async throws {
        let directory = try temporaryDirectory()
        let json = """
        [{"account":{"id":"a","provider":"deepseek","label":"Work","credentialReference":"credit:a",
        "attributes":{},"sortOrder":0,"createdAt":"1970-01-01T00:00:10Z"},
        "snapshot":{"accountID":"a","balances":[{"currency":"USD","amount":"3"}],
        "fetchedAt":"1970-01-01T00:00:20Z","lastAttemptAt":"1970-01-01T00:00:20Z","status":"ok"}}]
        """
        try Data(json.utf8).write(to: directory.appendingPathComponent(CreditRepository.fileName))
        let repository = CreditRepository(directory: directory)
        let entries = try await repository.checkedEntries()
        let original = try XCTUnwrap(entries.first)
        let edited = try await repository.upsert(original.account.with(label: "Edited", lowThreshold: nil))
        XCTAssertNil(edited.instanceID)
        XCTAssertEqual(edited.pinKey, original.account.id)
        let reopened = try await CreditRepository(directory: directory).checkedEntries()
        XCTAssertEqual(reopened.first?.lastSuccessfulSync, Date(timeIntervalSince1970: 20))
        XCTAssertEqual(reopened.first?.account.label, "Edited")
    }

    func testReaddAtSameInstantRejectsOldBalanceAndCooldown() async throws {
        let repository = CreditRepository(directory: try temporaryDirectory())
        let time = Date(timeIntervalSince1970: 10)
        let original = try await repository.upsert(CreditAccount(
            id: "a", provider: .deepseek, label: "Work", credentialReference: "credit:a", createdAt: time))
        try await repository.remove(id: original.id)
        let replacement = try await repository.upsert(original)
        XCTAssertNotEqual(original.pinKey, replacement.pinKey)
        XCTAssertTrue(replacement.pinKey.hasPrefix("\(replacement.id)#"))
        try await repository.record(accountID: original.id, balances: [CreditBalance(currency: "USD", amount: 1)],
                                    error: nil, at: time, accountCreatedAt: time, accountInstanceID: original.instanceID)
        try await repository.record(accountID: original.id, balances: nil, error: "failed", at: time,
                                    rateLimitedUntil: 80, accountCreatedAt: time, accountInstanceID: original.instanceID)
        let entries = try await repository.checkedEntries()
        let entry = try XCTUnwrap(entries.first)
        XCTAssertNil(entry.snapshot)
        XCTAssertNil(entry.automaticSyncNotBefore)
    }

    func testMetadataRestorePreservesLaterReadAndRejectsStaleRollback() async throws {
        let directory = try temporaryDirectory()
        let repository = CreditRepository(directory: directory)
        let time = Date(timeIntervalSince1970: 10)
        let original = try await repository.upsert(CreditAccount(
            id: "a", provider: .deepseek, label: "Work", credentialReference: "credit:a", createdAt: time))
        let restored = original.with(label: "Renamed", lowThreshold: 5)
        try await repository.record(accountID: "a", balances: [CreditBalance(currency: "USD", amount: 3)],
                                    error: nil, at: time)
        try await repository.record(accountID: "a", balances: nil, error: "failed",
                                    at: time.addingTimeInterval(10), rateLimitedUntil: 80)
        try await repository.restoreMetadata([restored], replacing: [original])
        let reopened = CreditRepository(directory: directory)
        let entries = try await reopened.checkedEntries()
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.account.label, "Renamed")
        XCTAssertEqual(entry.account.instanceID, try XCTUnwrap(original.instanceID))
        XCTAssertEqual(entry.lastSuccessfulSync, time)
        XCTAssertEqual(entry.snapshot?.balances.first?.amount, 3)
        XCTAssertEqual(entry.automaticSyncNotBefore, 80)

        let edited = try await reopened.upsert(restored.with(label: "Latest", lowThreshold: nil))
        do {
            try await reopened.restoreMetadata([original], replacing: [restored])
            XCTFail("rollback overwrote a newer edit")
        } catch AccountStoreError.corrupt {}
        let accounts = await reopened.accounts()
        XCTAssertEqual(accounts, [edited])
    }

    func testReopenedEntriesDistinguishSuccessfulBalancesFromAttempts() async throws {
        let data = try Data(contentsOf: SharedVectors.file("credit-freshness.json"))
        let vectors = try SharedVectors.parse(VectorFile.self, from: data).vectors
        XCTAssertFalse(vectors.isEmpty)
        try await exercise(vectors, failedBalances: nil)
        try await exercise(vectors, failedBalances: [])
    }

    private func exercise(_ vectors: [Vector], failedBalances: [CreditBalance]?) async throws {
        let directory = try temporaryDirectory()
        let repository = CreditRepository(directory: directory)
        try await repository.upsert(CreditAccount(
            id: "a", provider: .deepseek, label: "Work", credentialReference: "credit:a", createdAt: Date(timeIntervalSince1970: 0)))
        for step in vectors {
            if let at = step.at {
                let balances = step.amount.map { [CreditBalance(currency: "USD", amount: $0)] } ?? failedBalances
                try await repository.record(accountID: "a", balances: balances, error: step.amount == nil ? "failed" : nil,
                                            at: at, rateLimitedUntil: step.limitUntil)
            }
            let entries = try await CreditRepository(directory: directory).checkedEntries()
            let entry = try XCTUnwrap(entries.first, step.name)
            XCTAssertEqual(entry.lastAttemptAt, step.at, step.name)
            XCTAssertEqual(entry.lastSuccessfulSync, step.success, step.name)
            XCTAssertEqual(entry.automaticSyncNotBefore, step.cooldown, step.name)
            XCTAssertEqual(entry.snapshot?.balances.first?.amount, step.balance, step.name)
            let live = await repository.entries()
            XCTAssertEqual(live, entries, step.name)
        }
    }
}
