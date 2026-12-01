import XCTest
import UsageLimitsKit

/// The Most Critical widget order, proven against the vector file Android's
/// `MostCriticalOrderVectorsTest` reads too. Expected lists were written by hand from the rule in
/// the file's description; the loader is strict, as in `OverviewOrderVectorsTests`.
final class MostCriticalOrderVectorsTests: XCTestCase {
    private static let file = SharedVectors.file("most-critical-order.json")

    private static func parse(_ data: Data) throws -> [Vector] {
        let vectors = try SharedVectors.parse(VectorFile.self, from: data).vectors
        guard !vectors.isEmpty else {
            throw VectorFileError(description: "the most critical order vector file holds no vectors")
        }
        return vectors
    }

    func testMostCriticalBuildAndExportSelectionFollowSharedOrder() throws {
        for vector in try Self.parse(Data(contentsOf: Self.file)) {
            let now = date(vector.now)
            let accounts = vector.accounts.map(\.usage)
            XCTAssertEqual(GlanceModel.build(accounts, now: now, scope: .mostCritical).accounts.map(\.id),
                vector.expected, "Build: \(vector.name)")
            // The legacy widgets re-select from the published export, which keeps the stored order.
            let published = GlanceSnapshotCodec.decode(
                try GlanceSnapshotCodec.encode(GlanceModel.build(accounts, now: now, scope: .allAccounts)))
            XCTAssertEqual(published.selecting(scope: .mostCritical, now: now).accounts.map(\.id),
                vector.expected, "Export: \(vector.name)")
        }
    }

    /// A floor, not a count kept in step with the file: a truncated file cannot pass.
    func testTheVectorFileCoversEveryCaseTheRuleNames() throws {
        XCTAssertGreaterThanOrEqual(try Self.parse(Data(contentsOf: Self.file)).count, 4)
    }

    func testARenamedKeyFailsTheSuiteInsteadOfSkippingTheVector() {
        let renamed = """
            {"description": "", "schema": "", "vectors": [{"name": "x", "now": 0, "expected": ["a"],
              "accounts": [{"id": "a", "createdAt": 0, "addedAt": 0,
                "reading": {"fetchedAt": 0, "status": "ok", "windows": []}}]}]}
            """
        XCTAssertThrowsError(try Self.parse(Data(renamed.utf8)))
    }

    func testAnEmptyVectorListFailsTheSuite() {
        XCTAssertThrowsError(try Self.parse(Data(#"{"description": "", "schema": "", "vectors": []}"#.utf8)))
    }

    private struct VectorFile: Decodable {
        let vectors: [Vector]

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["description", "schema", "vectors"])
            let c = try decoder.container(keyedBy: Keys.self)
            _ = try c.decode(String.self, forKey: Keys("description"))
            _ = try c.decode(String.self, forKey: Keys("schema"))
            vectors = try c.decode([Vector].self, forKey: Keys("vectors"))
        }
    }

    private struct Vector: Decodable {
        let name: String
        let now: Int64
        let accounts: [Account]
        let expected: [String]

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "now", "accounts", "expected"])
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: Keys("name"))
            now = try c.decode(Int64.self, forKey: Keys("now"))
            accounts = try c.decode([Account].self, forKey: Keys("accounts"))
            expected = try c.decode([String].self, forKey: Keys("expected"))
        }
    }

    private struct Account: Decodable {
        let id: String
        let createdAt: Int64
        let reading: Reading

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["id", "createdAt", "reading"])
            let c = try decoder.container(keyedBy: Keys.self)
            id = try c.decode(String.self, forKey: Keys("id"))
            createdAt = try c.decode(Int64.self, forKey: Keys("createdAt"))
            reading = try c.decode(Reading.self, forKey: Keys("reading"))
        }

        var usage: AccountUsage {
            AccountUsage(account: ProviderAccount(id: id, provider: .codex, externalAccountID: id,
                email: nil, displayName: nil, plan: nil, credentialReference: "",
                createdAt: date(createdAt), lastSuccessfulSync: nil),
                snapshot: UsageSnapshot(accountID: id, fetchedAt: date(reading.fetchedAt), status: reading.status,
                    windows: reading.windows.map(\.window)))
        }
    }

    private struct Reading: Decodable {
        let fetchedAt: Int64
        let status: SnapshotStatus
        let windows: [Window]

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["fetchedAt", "status", "windows"])
            let c = try decoder.container(keyedBy: Keys.self)
            fetchedAt = try c.decode(Int64.self, forKey: Keys("fetchedAt"))
            status = try c.decode(SnapshotStatus.self, forKey: Keys("status"))
            windows = try c.decode([Window].self, forKey: Keys("windows"))
        }
    }

    private struct Window: Decodable {
        let window: UsageWindow

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["id", "scope", "remainingPercent", "exhausted", "resetAt"])
            let c = try decoder.container(keyedBy: Keys.self)
            let id = try c.decode(String.self, forKey: Keys("id"))
            window = UsageWindow(id: id, label: id, category: .other,
                usedPercent: try c.decodeIfPresent(Double.self, forKey: Keys("remainingPercent")).map { 100 - $0 },
                periodSeconds: nil, resetAt: try c.decodeIfPresent(Int64.self, forKey: Keys("resetAt")).map(date),
                exhausted: try c.decode(Bool.self, forKey: Keys("exhausted")),
                scope: try c.decode(UsageScope.self, forKey: Keys("scope")))
        }
    }
}

private func date(_ milliseconds: Int64) -> Date {
    Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1000)
}
