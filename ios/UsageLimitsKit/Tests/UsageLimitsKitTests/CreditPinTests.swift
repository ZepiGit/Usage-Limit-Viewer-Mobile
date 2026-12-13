import XCTest
@testable import UsageLimitsKit

final class CreditPinTests: XCTestCase {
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
        let now: Date
        let staleAfter: TimeInterval
        let snapshot: CreditSnapshot?
        let expected: String

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "nowMs", "staleAfterMs", "fetchedAt", "resetsAt",
                                           "amount", "label", "unlimited", "failed", "expected"])
            let values = try decoder.container(keyedBy: Keys.self)
            func date(_ milliseconds: Int64) -> Date {
                Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
            }
            name = try values.decode(String.self, forKey: Keys("name"))
            now = date(try values.decode(Int64.self, forKey: Keys("nowMs")))
            staleAfter = Double(try values.decode(Int64.self, forKey: Keys("staleAfterMs"))) / 1_000
            expected = try values.decode(String.self, forKey: Keys("expected"))
            let fetchedAt = try values.decodeIfPresent(Int64.self, forKey: Keys("fetchedAt")).map(date)
            let reset = try values.decodeIfPresent(Int64.self, forKey: Keys("resetsAt")).map(date)
            let unlimited = try values.decode(Bool.self, forKey: Keys("unlimited"))
            let failed = try values.decode(Bool.self, forKey: Keys("failed"))
            let label = try values.decodeIfPresent(String.self, forKey: Keys("label"))
            let amount = try values.decodeIfPresent(String.self, forKey: Keys("amount")).map { text in
                guard let amount = CreditJSON.decimal(text: text) else {
                    throw VectorFileError(description: "Invalid credit amount: \(text)")
                }
                return amount
            }
            let balances = amount.map {
                [CreditBalance(currency: "USD", amount: $0, label: label, unlimited: unlimited, resetsAt: reset)]
            } ?? []
            // Deliberately omit the provider message: failure is a state, not the presence of prose.
            snapshot = fetchedAt.map { CreditSnapshot(accountID: "selected", balances: balances,
                fetchedAt: $0, status: failed ? .failed : .ok) }
        }
    }

    private func account(instance: String?) -> CreditAccount {
        CreditAccount(id: "selected", provider: .openrouter, label: "Work", credentialReference: "unused",
                      createdAt: Date(timeIntervalSince1970: 0), instanceID: instance)
    }

    func testSharedPinStatusAfterPublishingAndReadingTheWidgetFile() throws {
        let data = try Data(contentsOf: SharedVectors.file("credit-pin-status.json"))
        let vectors = try SharedVectors.parse(VectorFile.self, from: data).vectors
        XCTAssertFalse(vectors.isEmpty)
        for vector in vectors {
            let entry = CreditEntry(account: account(instance: "current"), snapshot: vector.snapshot)
            let snapshot = GlanceModel.build([], now: vector.now, scope: .allAccounts, staleAfter: vector.staleAfter,
                percentDisplay: .left, statusIconsEnabled: false, pinnedAccountIDs: [],
                lockScreenCreditID: PinnedAccounts.resolveCredit(key: entry.account.pinKey, credits: [entry]))
                .with(credits: GlanceModel.buildCredits([entry], now: vector.now, staleAfter: vector.staleAfter))
            let decoded = GlanceSnapshotCodec.decode(try GlanceSnapshotCodec.encode(snapshot))
            let credit = try XCTUnwrap(decoded.credits.first { $0.id == decoded.lockScreenCreditID }, vector.name)
            XCTAssertEqual(credit.pinStatus(at: vector.now, staleAfter: decoded.staleAfter).rawValue,
                           vector.expected, vector.name)
        }
    }

    func testOlderSnapshotsKeepTheirVerifiedSelectionWithoutTheUnavailableFlag() throws {
        let snapshot = GlanceModel.build([], now: Date(timeIntervalSince1970: 0), scope: .allAccounts,
                                         lockScreenCreditID: "selected")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: GlanceSnapshotCodec.encode(snapshot)) as? [String: Any])
        json.removeValue(forKey: "lockScreenCreditUnavailable")
        let decoded = GlanceSnapshotCodec.decode(try JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(decoded.lockScreenCreditID, "selected")
        XCTAssertFalse(decoded.lockScreenCreditUnavailable)
    }

    func testSelectionNamesAnInstallationAndNeverFallsBackToAnotherBalance() {
        let original = account(instance: "previous")
        let replacement = account(instance: "current")
        let legacy = account(instance: nil)
        let entries = [CreditEntry(account: replacement, snapshot: nil)]
        XCTAssertNil(PinnedAccounts.resolveCredit(key: nil, credits: entries))
        XCTAssertNil(PinnedAccounts.resolveCredit(key: original.pinKey, credits: entries))
        XCTAssertNil(PinnedAccounts.resolveCredit(key: legacy.pinKey, credits: entries))
        XCTAssertNil(PinnedAccounts.resolveCredit(key: replacement.pinKey, credits: []))
        XCTAssertEqual(PinnedAccounts.resolveCredit(key: replacement.pinKey, credits: entries), replacement.id)
        XCTAssertEqual(PinnedAccounts.resolveCredit(key: legacy.pinKey,
            credits: [CreditEntry(account: legacy, snapshot: nil)]), legacy.id)
    }

    func testResetMovesARealZeroBehindFreshMoneyButAnUnavailableZeroNeverLeads() throws {
        let now = Date(timeIntervalSince1970: 10)
        let reset = now.addingTimeInterval(30)
        let exhausted = GlanceCredit(id: "zero", title: "Zero", providerID: "openrouter",
            balances: [CreditBalance(currency: "USD", amount: 0, resetsAt: reset)],
            severity: .exhausted, baseSeverity: .exhausted, fetchedAt: now, statusMessage: nil)
        let unknown = GlanceCredit(id: "missing", title: "Unavailable", providerID: "deepseek",
            balances: [CreditBalance(currency: "CNY", amount: 0, label: "Unavailable")],
            severity: .exhausted, baseSeverity: .exhausted, fetchedAt: now, statusMessage: nil)
        let healthy = GlanceCredit(id: "healthy", title: "Healthy", providerID: "openrouter",
            balances: [CreditBalance(currency: "USD", amount: 35, resetsAt: now)],
            severity: .healthy, baseSeverity: .healthy, fetchedAt: now, statusMessage: nil)
        let home = GlanceSnapshot.empty.with(credits: [unknown, healthy, exhausted]).homeScreenCredits
        XCTAssertEqual(home.creditsByUrgency(at: now).map(\.id), ["zero", "healthy", "missing"])
        XCTAssertNil(try XCTUnwrap(home.credits.first { $0.id == "missing" }).headline)
        XCTAssertEqual(exhausted.staleDate(staleAfter: home.staleAfter), reset)
        XCTAssertEqual(healthy.staleDate(staleAfter: home.staleAfter), now.addingTimeInterval(home.staleAfter))
        XCTAssertEqual(home.creditsByUrgency(at: reset).map(\.id), ["healthy", "missing", "zero"])
        XCTAssertEqual(exhausted.pinStatus(at: reset, staleAfter: home.staleAfter), .stale)
    }
}
