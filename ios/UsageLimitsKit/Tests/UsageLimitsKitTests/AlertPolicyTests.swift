import XCTest
@testable import UsageLimitsKit

final class AlertPolicyTests: XCTestCase {
    private struct Vectors: Decodable {
        let description: String
        let usage: [UsageCase]
        let staleAfterSeconds: TimeInterval
        let episodes: [Episode]
    }

    private struct UsageCase: Decodable {
        let name: String
        let policy: AlertPolicy
        let now: String
        let zone: String
        let muted: Bool
        let quiet: Bool
        let allowed: Bool
    }

    private struct Episode: Decodable {
        let name: String
        let threshold: String?
        let steps: [Step]
    }

    private struct Step: Decodable {
        enum Status: String, Decodable { case ok, failed, missing }
        let now: TimeInterval
        let age: TimeInterval?
        let balances: [Balance]
        let status: Status?
        let policy: AlertPolicy?
        let active: Bool?
        let alert: Bool

        func snapshot(id: String) throws -> CreditSnapshot? {
            if status == .missing { return nil }
            return CreditSnapshot(
                accountID: id, balances: try balances.map { try $0.model() },
                fetchedAt: Date(timeIntervalSince1970: now - (age ?? 0)),
                status: status == .failed ? .failed : .ok)
        }
    }

    private struct Balance: Decodable {
        let amount: String
        let total: String?
        let currency: String?
        let label: String?
        let unlimited: Bool?
        let resetsAt: TimeInterval?

        func model() throws -> CreditBalance {
            let locale = Locale(identifier: "en_US_POSIX")
            return CreditBalance(
                currency: currency ?? "USD", amount: try XCTUnwrap(Decimal(string: amount, locale: locale)),
                total: try total.map { try XCTUnwrap(Decimal(string: $0, locale: locale)) },
                label: label, unlimited: unlimited ?? false, resetsAt: resetsAt.map(Date.init(timeIntervalSince1970:)))
        }
    }

    private func vectors() throws -> Vectors {
        try SharedVectors.parse(Vectors.self, from: Data(contentsOf: SharedVectors.file("alert-policy.json")))
    }

    private func usage(at now: Date, used: Double = 85) -> AccountSummary {
        let account = ProviderAccount(
            id: "a", provider: .xai, externalAccountID: "ext", email: nil, displayName: "Personal",
            plan: nil, credentialReference: "ref", createdAt: now, lastSuccessfulSync: now)
        let window = UsageWindow(id: "w", label: "Weekly", category: .weekly, usedPercent: used,
                                 periodSeconds: nil, resetAt: nil, exhausted: false)
        let snapshot = UsageSnapshot(accountID: account.id, fetchedAt: now, status: .ok,
                                     windows: [window], resetCreditCount: 1)
        return AccountSummary(AccountUsage(account: account, snapshot: snapshot))
    }

    func testSharedLocalTimeAndOverrideCasesGovernEdgesAndStandingFindings() throws {
        let cases = try vectors().usage
        XCTAssertFalse(cases.isEmpty)
        let iso = ISO8601DateFormatter()
        for vector in cases {
            let now = try XCTUnwrap(iso.date(from: vector.now))
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: vector.zone))
            var settings = NotificationSettings()
            settings.alertPolicy = vector.policy
            if vector.muted { settings.mutedAccountIDs.insert("a") }
            XCTAssertEqual(vector.policy.isQuiet(at: now, calendar: calendar), vector.quiet, vector.name)
            let result = NotificationEvaluator.evaluate(
                accounts: [usage(at: now)], settings: settings, states: [:], now: now, calendar: calendar)
            let edge = try XCTUnwrap(result.events.first, vector.name)
            XCTAssertEqual(!edge.line.isEmpty, vector.allowed, vector.name)
            XCTAssertEqual(!result.standing.isEmpty, vector.allowed, vector.name)
            XCTAssertEqual(result.states.first?.lowQuotaActive, true, vector.name)
        }
    }

    func testQuietRecoveryRearmsUsageWithoutRepostingDismissedStandingFindings() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        var settings = NotificationSettings()
        settings.alertPolicy.quietHoursEnabled = true
        var memory = NotificationLedger.Stored()
        func sync(_ second: TimeInterval, used: Double) -> [NotificationEvaluator.Event] {
            let now = Date(timeIntervalSince1970: second)
            let outcome = NotificationEvaluator.evaluate(
                accounts: [usage(at: now, used: used)], settings: settings,
                states: Dictionary(uniqueKeysWithValues: memory.states.map { ($0.accountId, $0) }),
                now: now, calendar: calendar)
            return NotificationLedger.advance(&memory, with: outcome, at: now)
        }
        let initial = sync(12 * 3600, used: 85)
        XCTAssertEqual(initial.filter(\.isStanding).count, 1)
        XCTAssertEqual(initial.filter { !$0.isStanding }.count, 1)
        NotificationLedger.record(initial, in: &memory)
        XCTAssertTrue(sync(22 * 3600, used: 10).isEmpty)
        XCTAssertEqual(memory.states.first?.lowQuotaActive, false)
        XCTAssertTrue(sync(23 * 3600, used: 85).isEmpty)
        XCTAssertEqual(memory.states.first?.lowQuotaActive, true)
        XCTAssertTrue(sync(31 * 3600, used: 85).isEmpty)
        XCTAssertTrue(sync(32 * 3600, used: 10).isEmpty)
        let next = sync(33 * 3600, used: 85)
        XCTAssertEqual(next.count, 1)
        XCTAssertEqual(next.first?.isStanding, false)
    }

    func testSharedPrepaidEpisodesAlertOnlyOnFreshUnsuppressedCrossings() throws {
        let file = try vectors()
        XCTAssertFalse(file.episodes.isEmpty)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        var enabled = AlertPolicy()
        enabled.notifyOnLowCredit = true
        for episode in file.episodes {
            XCTAssertFalse(episode.steps.isEmpty, episode.name)
            let account = CreditAccount(
                id: "a", provider: .xai, label: "Personal", credentialReference: "ref",
                attributes: episode.threshold.map { [CreditAccount.lowThresholdKey: $0] } ?? [:],
                createdAt: Date(timeIntervalSince1970: 0))
            var states: [String: CreditAlertState] = [:]
            for (index, step) in episode.steps.enumerated() {
                let entry = CreditEntry(account: account, snapshot: try step.snapshot(id: account.id))
                let result = CreditAlertEvaluator.evaluate(
                    entries: [entry], policy: step.policy ?? enabled, states: states,
                    now: Date(timeIntervalSince1970: step.now), staleAfter: file.staleAfterSeconds, calendar: calendar)
                let context = "\(episode.name), step \(index + 1)"
                XCTAssertEqual(result.states[account.id]?.active, step.active, context)
                XCTAssertEqual(result.alerts.map(\.id), step.alert ? [account.id] : [], context)
                states = result.states
            }
        }
    }

    func testAnUnreadableRegisterKeepsClaimsButRemovalOnlyRearmsTheRemovedAccount() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSince1970: 1_757_000_000)
        let entries = ["a", "b"].map { id in
            CreditEntry(account: CreditAccount(id: id, provider: .xai, label: id, credentialReference: "ref", createdAt: now),
                        snapshot: CreditSnapshot(accountID: id, balances: [CreditBalance(currency: "USD", amount: 1)],
                                                 fetchedAt: now))
        }
        var settings = NotificationSettings()
        settings.alertPolicy.notifyOnLowCredit = true
        let ledger = NotificationLedger(directory: directory, now: { now })
        let first = try await ledger.evaluateAndClaim(
            accounts: [], settings: settings, percentDisplay: .left, credits: entries)
        XCTAssertEqual(first.compactMap(\.creditAccountID), ["a", "b"])
        _ = try await ledger.evaluateAndClaim(accounts: [], settings: settings, percentDisplay: .left, credits: nil)

        let reopened = NotificationLedger(directory: directory, now: { now })
        let repeated = try await reopened.evaluateAndClaim(
            accounts: [], settings: settings, percentDisplay: .left, credits: entries)
        XCTAssertTrue(repeated.isEmpty)
        try await reopened.forget(accountID: "credit:a")
        let added = try await reopened.evaluateAndClaim(
            accounts: [], settings: settings, percentDisplay: .left, credits: entries)
        XCTAssertEqual(added.compactMap(\.creditAccountID), ["a"])
    }

    func testLegacyAndInvalidPoliciesDoNotResetIndependentNotificationSettings() throws {
        let decoder = JSONDecoder()
        let legacy = Data(#"{"notifyOnExhausted":false,"mutedAccountIDs":["a"]}"#.utf8)
        var settings = try decoder.decode(NotificationSettings.self, from: legacy)
        XCTAssertFalse(settings.notifyOnExhausted)
        XCTAssertEqual(settings.mutedAccountIDs, ["a"])
        XCTAssertEqual(settings.alertPolicy, AlertPolicy())
        settings.alertPolicy.providerOverrides["credit:xai"] = false
        settings.alertPolicy.accountOverrides["credit:a"] = true
        settings.alertPolicy.notifyOnLowCredit = true
        settings.alertPolicy.quietHoursEnabled = true
        settings.alertPolicy.quietStartMinute = 540
        let data = try JSONEncoder().encode(settings)
        XCTAssertEqual(try decoder.decode(NotificationSettings.self, from: data), settings)

        for raw in [#"{"quietStartMinute":-1}"#, #"{"quietEndMinute":1440}"#] {
            XCTAssertThrowsError(try decoder.decode(AlertPolicy.self, from: Data(raw.utf8)))
            let damaged = Data("{\"alertPolicy\":\(raw),\"mutedAccountIDs\":[\"a\"]}".utf8)
            let restored = try decoder.decode(NotificationSettings.self, from: damaged)
            XCTAssertEqual(restored.mutedAccountIDs, ["a"])
            XCTAssertEqual(restored.alertPolicy, AlertPolicy())
        }
    }
}
