import XCTest
@testable import UsageLimitsKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class CreditDeliveryTests: XCTestCase {
    private let time = Date(timeIntervalSince1970: 1_757_000_000)
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private struct LowBalance: HTTPTransport {
        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let response = try XCTUnwrap(HTTPURLResponse(
                url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(#"{"credits":{"current_balance":2,"currency":"USD"}}"#.utf8), response)
        }
    }

    private func container() -> UsageLimitsContainer {
        UsageLimitsContainer(directory: directory, credentials: InMemoryCredentialStore(),
                             transport: LowBalance(), now: { [time] in time })
    }

    private actor Center {
        private(set) var posted: [NotificationEvaluator.Event] = []

        func accept(_ events: [NotificationEvaluator.Event]) -> [NotificationEvaluator.Event] {
            posted += events
            return []
        }
    }

    @discardableResult
    private func balance(_ amount: Decimal, age: TimeInterval = 0, in app: UsageLimitsContainer) async throws -> CreditAccount {
        let account = CreditAccount(id: "a", provider: .fal, label: "Studio", credentialReference: "credit:a", createdAt: time)
        let reading = CreditSnapshot(
            accountID: account.id, balances: [CreditBalance(currency: "USD", amount: amount)],
            fetchedAt: time.addingTimeInterval(-age))
        return try await app.creditRepository.upsert(account, snapshot: reading)
    }

    private func enabled() async throws -> UsageLimitsContainer {
        let app = container()
        var settings = AppSettings()
        settings.notifications.alertPolicy.notifyOnLowCredit = true
        try await app.save(settings: settings)
        return app
    }

    func testDismissedEpisodeSurvivesRestartAndUnreadableRegisterUntilRecovery() async throws {
        let first = try await enabled()
        let center = Center()
        try await balance(3, age: 4, in: first)
        try await first.deliverNotifications { await center.accept($0) }
        let initial = await center.posted
        XCTAssertEqual(initial.map(\.line), ["Studio · prepaid balance is low"])
        XCTAssertEqual(initial.first?.creditAccountID, "a")
        XCTAssertEqual(initial.first?.isStanding, false)

        let file = directory.appendingPathComponent(CreditRepository.fileName)
        let saved = try Data(contentsOf: file)
        try Data("corrupt".utf8).write(to: file)
        let reopened = container()
        try await reopened.deliverNotifications { await center.accept($0) }
        try saved.write(to: file)
        try await balance(2, age: 3, in: reopened)
        try await reopened.deliverNotifications { await center.accept($0) }
        let afterRecoveryOfStorage = await center.posted
        XCTAssertEqual(afterRecoveryOfStorage, initial, "an unreadable register is not a deletion")

        try await balance(9, age: 2, in: reopened)
        try await reopened.deliverNotifications { await center.accept($0) }
        try await balance(1, age: 1, in: reopened)
        try await reopened.deliverNotifications { await center.accept($0) }
        let posted = await center.posted
        XCTAssertEqual(posted.map(\.key), ["credit:a|low-credit", "credit:a|low-credit"])
    }

    func testRefusedAndQuietCrossingsDoNotReplayWhenDeliveryResumes() async throws {
        let app = try await enabled()
        let center = Center()
        try await balance(2, age: 5, in: app)
        try await app.deliverNotifications { events in
            XCTAssertEqual(events.map(\.creditAccountID), ["a"])
            return events
        }
        try await balance(1, age: 4, in: app)
        try await app.deliverNotifications { await center.accept($0) }
        try await balance(10, age: 3, in: app)
        try await app.deliverNotifications { await center.accept($0) }

        var settings = await app.settings()
        let calendar = Calendar.autoupdatingCurrent
        let minute = calendar.component(.hour, from: time) * 60 + calendar.component(.minute, from: time)
        settings.notifications.alertPolicy.quietHoursEnabled = true
        settings.notifications.alertPolicy.quietStartMinute = minute
        settings.notifications.alertPolicy.quietEndMinute = (minute + 1) % 1440
        try await app.save(settings: settings)
        try await balance(2, age: 2, in: app)
        try await app.deliverNotifications { await center.accept($0) }
        settings.notifications.alertPolicy.quietHoursEnabled = false
        try await app.save(settings: settings)
        try await balance(1, age: 1, in: app)
        try await app.deliverNotifications { await center.accept($0) }
        let posted = await center.posted
        XCTAssertEqual(posted, [])
    }

    func testDeletionDropsThePinOverrideAndEpisodeBeforeTheSameKeyIsAddedBack() async throws {
        let app = try await enabled()
        let account = try await balance(2, in: app)
        var settings = await app.settings()
        settings.notifications.alertPolicy.accountOverrides = ["credit:a": true, "credit:b": false, "a": false]
        settings.lockScreenCreditKey = account.pinKey
        try await app.save(settings: settings)
        guard case .loaded(let snapshot) = GlanceSnapshotCodec.loadCredits(fromDirectory: directory) else {
            return XCTFail("a credit-only register must publish its selected account")
        }
        XCTAssertEqual(snapshot.lockScreenCreditID, account.id)
        let initial = try await app.pendingNotifications()
        XCTAssertEqual(initial.map(\.creditAccountID), [account.id])
        try await app.removeCreditAccount(id: account.id)

        let reopened = container()
        let stored = await reopened.settings()
        XCTAssertNil(stored.lockScreenCreditKey)
        XCTAssertEqual(stored.notifications.alertPolicy.accountOverrides, ["credit:b": false, "a": false])
        try await balance(2, in: reopened)
        let next = try await reopened.pendingNotifications()
        XCTAssertEqual(next.map(\.creditAccountID), [account.id])
    }

    func testDeletionWaitsUntilTheClaimedCreditAlertHasBeenPosted() async throws {
        try await SerialScheduling.run {
            let app = try await enabled()
            let account = try await balance(2, in: app)
            let center = Center()
            let (gate, release) = AsyncStream<Void>.makeStream()
            let delivery = Task {
                try await app.deliverNotifications { events in
                    for await _ in gate {}
                    return await center.accept(events)
                }
            }
            await SerialScheduling.settle()
            let removal = Task { try await app.removeCreditAccount(id: account.id) }
            await SerialScheduling.settle()
            let duringPost = await app.credits()
            release.finish()
            let delivered = await delivery.result
            let removed = await removal.result
            try delivered.get()
            try removed.get()

            XCTAssertEqual(duringPost.map(\.id), [account.id], "deletion must not overtake a held post")
            let posted = await center.posted
            XCTAssertEqual(posted.compactMap(\.creditAccountID), [account.id])
            let remaining = await app.credits()
            XCTAssertTrue(remaining.isEmpty)
            let later = try await app.pendingNotifications()
            XCTAssertTrue(later.isEmpty)
        }
    }

    func testReaddingAfterInterruptedDeletionDoesNotInheritTheEpisodeOrOverride() async throws {
        let app = try await enabled()
        let original = try await app.addCreditAccount(provider: .fal, key: "same-key")
        let rule = "credit:\(original.id)"
        var settings = await app.settings()
        settings.notifications.alertPolicy.accountOverrides = [rule: false, "credit:other": true]
        settings.lockScreenCreditKey = original.pinKey
        try await app.save(settings: settings)
        let suppressed = try await app.pendingNotifications()
        XCTAssertTrue(suppressed.isEmpty)
        let reconnected = try await app.addCreditAccount(provider: .fal, key: "same-key")
        let unchanged = await app.settings()
        XCTAssertEqual(reconnected.pinKey, original.pinKey)
        XCTAssertEqual(unchanged, settings)

        // The row was deleted, then the process died before either cleanup write.
        try await app.creditRepository.remove(id: original.id)
        let reopened = container()
        let replacement = try await reopened.addCreditAccount(provider: .fal, key: "same-key")
        XCTAssertEqual(replacement.id, original.id)
        XCTAssertNotEqual(replacement.pinKey, original.pinKey)
        let restarted = container()
        let kept = await restarted.settings()
        XCTAssertNil(kept.lockScreenCreditKey)
        XCTAssertEqual(kept.notifications.alertPolicy.accountOverrides, ["credit:other": true])
        let alerts = try await restarted.pendingNotifications()
        XCTAssertEqual(alerts.compactMap(\.creditAccountID), [original.id], "even the same timestamp is a new episode")
    }

    func testFailedOverrideCleanupCanBeRetriedWithoutInstallingAMutedReplacement() async throws {
        let app = try await enabled()
        let original = try await app.addCreditAccount(provider: .fal, key: "same-key")
        var settings = await app.settings()
        settings.notifications.alertPolicy.accountOverrides["credit:\(original.id)"] = false
        try await app.save(settings: settings)
        let file = directory.appendingPathComponent("settings.json")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        try await app.removeCreditAccount(id: original.id)
        do {
            try await app.addCreditAccount(provider: .fal, key: "same-key")
            XCTFail("a replacement must not inherit the override that could not be cleared")
        } catch {
            let entries = try await app.checkedCredits()
            XCTAssertTrue(entries.isEmpty)
        }
        try FileManager.default.removeItem(at: file)
        try await app.addCreditAccount(provider: .fal, key: "same-key")
        let alerts = try await app.pendingNotifications()
        XCTAssertEqual(alerts.compactMap(\.creditAccountID), [original.id])
    }

    func testFailedClaimDoesNotPostOrSpendTheEpisodeInMemory() async throws {
        let app = try await enabled()
        let center = Center()
        try await balance(2, in: app)
        let file = directory.appendingPathComponent("notifications.json")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        do {
            try await app.deliverNotifications { await center.accept($0) }
            XCTFail("an unwritable ledger must reject the claim")
        } catch {
            let posted = await center.posted
            XCTAssertTrue(posted.isEmpty)
        }
        try FileManager.default.removeItem(at: file)
        try await app.deliverNotifications { await center.accept($0) }
        let posted = await center.posted
        XCTAssertEqual(posted.map(\.creditAccountID), ["a"])
    }
}
