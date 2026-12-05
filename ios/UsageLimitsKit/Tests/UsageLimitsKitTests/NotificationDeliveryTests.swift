import XCTest
@testable import UsageLimitsKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The one path from claiming notifications to posting them,
/// `UsageLimitsContainer.deliverNotifications`, which the foreground and the background pass both
/// take. The post handed in stands for Notification Center: it records what each post left
/// showing, and can be held or made to refuse, as iOS does while notifications are off.
final class NotificationDeliveryTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_757_000_000)
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("delivery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Answers the Codex usage read with the current figures and every other read with no
    /// credit rows, so the applicable count comes from the usage payload.
    private actor Provider: HTTPTransport {
        private var usedPercent: Double
        private var credits: Int

        init(usedPercent: Double, credits: Int) {
            self.usedPercent = usedPercent
            self.credits = credits
        }

        func set(credits: Int) { self.credits = credits }

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let body = request.url?.lastPathComponent == "usage" ? """
                { "plan_type": "plus",
                  "rate_limit": { "allowed": true, "limit_reached": false,
                    "primary_window": { "used_percent": \(usedPercent), "limit_window_seconds": 604800,
                                        "reset_after_seconds": 469200, "reset_at": 1757469200 },
                    "secondary_window": null },
                  "rate_limit_reset_credits": { "available_count": \(credits),
                                                "applicable_available_count": \(credits) } }
                """ : #"{"credits": []}"#
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://example.invalid")!,
                statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
            return (Data(body.utf8), response)
        }
    }

    /// What the posts left in Notification Center, in the order they landed.
    private actor Shade {
        private(set) var posted: [NotificationEvaluator.Event] = []

        func post(_ events: [NotificationEvaluator.Event]) { posted += events }

        /// The sentence showing under `key`: the last post with that identifier replaced the rest.
        func showing(_ key: String) -> String? { posted.last { $0.key == key }?.line }
    }

    /// Holds a post until the test lets it land.
    private actor Hold {
        private var released = false
        private var waiting: CheckedContinuation<Void, Never>?

        func wait() async {
            guard !released else { return }
            await withCheckedContinuation { waiting = $0 }
        }

        func release() {
            released = true
            waiting?.resume()
            waiting = nil
        }
    }

    private let account = ProviderAccount(
        id: "a", provider: .codex, externalAccountID: "ext-a", email: "a@example.com",
        displayName: nil, plan: nil, credentialReference: "ref-a",
        createdAt: Date(timeIntervalSince1970: 0), lastSuccessfulSync: nil)

    private static let credential = OAuthCredentials(
        accessToken: "synthetic-access", refreshToken: "synthetic-refresh")

    /// A container holding one Codex account, refreshed once.
    private func world(
        usedPercent: Double = 40,
        credits: Int,
        credentials: InMemoryCredentialStore = InMemoryCredentialStore(credentials: ["ref-a": NotificationDeliveryTests.credential])
    ) async throws -> (UsageLimitsContainer, Provider) {
        let provider = Provider(usedPercent: usedPercent, credits: credits)
        let subject = UsageLimitsContainer(
            directory: directory, credentials: credentials, transport: provider, now: { [now] in now })
        try await subject.add(account)
        _ = try await subject.refresh()
        return (subject, provider)
    }

    /// A foreground pass still posting "1 reset credit available" when a background pass has
    /// read two. Interleaved, the older post landed last and replaced the newer notice, and the
    /// ledger, remembering "2", never corrected it.
    func testTheNewerCountIsLeftShowingWhenAnOlderDeliveryIsStillPosting() async throws {
        try await SerialScheduling.run {
            let (subject, provider) = try await world(credits: 1)
            let shade = Shade()
            let hold = Hold()

            let older = Task {
                try await subject.deliverNotifications { events in
                    await hold.wait()
                    await shade.post(events)
                    return []
                }
            }
            await SerialScheduling.settle()

            let newer: Task<Void, Error>
            do {
                await provider.set(credits: 2)
                _ = try await subject.refresh()
                newer = Task {
                    try await subject.deliverNotifications { events in
                        await shade.post(events)
                        return []
                    }
                }
                // Everything that can run does: a newer delivery not made to wait has posted by now.
                await SerialScheduling.settle()
            } catch {
                await hold.release()
                throw error
            }

            await hold.release()
            try await older.value
            try await newer.value

            let showing = await shade.showing("a|credits-available")
            XCTAssertTrue(
                showing?.hasSuffix("2 reset credits available") == true,
                "Notification Center shows \(showing ?? "nothing")")
        }
    }

    /// A background refresh the system stops while it waits behind a foreground delivery.
    ///
    /// Its delivery ran in a task of its own, so cancelling the refresh did not reach it: it
    /// claimed and posted once the foreground post landed, and the expired run reported success.
    func testADeliveryCancelledWhileItWaitsClaimsNothingAndReportsTheCancellation() async throws {
        try await SerialScheduling.run {
            let (subject, provider) = try await world(credits: 1)
            let shade = Shade()
            let hold = Hold()

            let foreground = Task {
                try await subject.deliverNotifications { events in
                    await hold.wait()
                    await shade.post(events)
                    return []
                }
            }
            await SerialScheduling.settle()

            let background: Task<Void, Error>
            do {
                await provider.set(credits: 2)
                _ = try await subject.refresh()
                background = Task {
                    try await subject.deliverNotifications { events in
                        await shade.post(events)
                        return []
                    }
                }
                await SerialScheduling.settle()
            } catch {
                await hold.release()
                throw error
            }
            background.cancel()

            await hold.release()
            try await foreground.value
            do {
                try await background.value
                XCTFail("the stopped run must not report success")
            } catch is CancellationError {
                // Expected.
            }
            let showing = await shade.showing("a|credits-available")
            XCTAssertTrue(
                showing?.hasSuffix("1 reset credit available") == true,
                "the stopped run posted nothing; Notification Center shows \(showing ?? "nothing")")

            // Nothing was claimed for it, so the next delivery says what changed.
            try await subject.deliverNotifications { events in
                await shade.post(events)
                return []
            }
            let next = await shade.showing("a|credits-available")
            XCTAssertTrue(
                next?.hasSuffix("2 reset credits available") == true,
                "Notification Center shows \(next ?? "nothing")")
        }
    }

    /// A background refresh the system stops after its batch was claimed, while it is posting.
    ///
    /// The batch is posted all the same, since dropping it between the claim and the post would
    /// lose it for good; the run still reports that it was stopped, not that it succeeded.
    func testADeliveryCancelledWhilePostingFinishesItsPostAndReportsTheCancellation() async throws {
        try await SerialScheduling.run {
            let (subject, _) = try await world(credits: 1)
            let shade = Shade()
            let hold = Hold()

            let background = Task {
                try await subject.deliverNotifications { events in
                    await hold.wait()
                    await shade.post(events)
                    return []
                }
            }
            await SerialScheduling.settle()
            background.cancel()
            await hold.release()

            do {
                try await background.value
                XCTFail("the stopped run must not report success")
            } catch is CancellationError {
                // Expected.
            }
            let showing = await shade.showing("a|credits-available")
            XCTAssertTrue(
                showing?.hasSuffix("1 reset credit available") == true,
                "Notification Center shows \(showing ?? "nothing")")
        }
    }

    /// The account is disconnected while its notice is being posted, then signed in again with
    /// the same credit count.
    ///
    /// The post returned after the removal and recorded the notice as shown, putting back what
    /// the removal had cleared; the account added back under the same id then had its notice
    /// suppressed as already shown.
    func testANoticeInFlightWhenItsAccountIsRemovedDoesNotSilenceTheAccountAddedBack() async throws {
        try await SerialScheduling.run {
            let credentials = InMemoryCredentialStore(credentials: ["ref-a": Self.credential])
            let (subject, _) = try await world(credits: 1, credentials: credentials)
            let shade = Shade()
            let hold = Hold()

            let inFlight = Task {
                try await subject.deliverNotifications { events in
                    await hold.wait()
                    await shade.post(events)
                    return []
                }
            }
            await SerialScheduling.settle()
            do {
                try await subject.remove(id: "a")
            } catch {
                await hold.release()
                throw error
            }
            await hold.release()
            try await inFlight.value

            try await credentials.save(Self.credential, reference: "ref-a")
            try await subject.add(account)
            _ = try await subject.refresh()
            try await subject.deliverNotifications { events in
                await shade.post(events)
                return []
            }

            let notices = await shade.posted.filter { $0.key == "a|credits-available" }.map(\.line)
            XCTAssertEqual(notices.count, 2, "the account added back must be told about its credit: \(notices)")
        }
    }

    /// Notifications off and, from the post on, a ledger that cannot be written; then both recover.
    ///
    /// The notice was recorded as shown before the post and erased again when the system
    /// refused it. With that second write failing it stayed recorded, and once notifications and
    /// storage were back the unchanged notice was skipped although it had never been shown.
    func testANoticeRefusedWhileTheLedgerCannotBeWrittenIsStillOfferedOnceBothRecover() async throws {
        let (subject, _) = try await world(credits: 2)
        let shade = Shade()
        let ledgerFile = directory.appendingPathComponent("notifications.json")

        try await subject.deliverNotifications { events in
            // A directory where the file goes makes every later write of it fail.
            try? FileManager.default.removeItem(at: ledgerFile)
            try? FileManager.default.createDirectory(at: ledgerFile, withIntermediateDirectories: false)
            return events
        }

        try FileManager.default.removeItem(at: ledgerFile)
        try await subject.deliverNotifications { events in
            await shade.post(events)
            return []
        }

        let showing = await shade.showing("a|credits-available")
        XCTAssertTrue(
            showing?.hasSuffix("2 reset credits available") == true,
            "Notification Center shows \(showing ?? "nothing")")
    }

    /// Notifications off, then on again, with nothing about the account changed in between.
    func testANoticeRefusedWhileNotificationsAreOffIsOfferedOnceTheyAreBackOn() async throws {
        let (subject, _) = try await world(usedPercent: 95, credits: 2)
        let shade = Shade()

        // Off: the system refuses every request, the quota alert and the credit notice alike.
        try await subject.deliverNotifications { events in events }

        // On again. The credit notice was never seen, so it comes; the quota alert stays claimed,
        // as a claimed edge always does.
        try await subject.deliverNotifications { events in
            await shade.post(events)
            return []
        }
        let posted = await shade.posted.map(\.key)
        XCTAssertEqual(posted, ["a|credits-available"])
        let showing = await shade.showing("a|credits-available")
        XCTAssertTrue(
            showing?.hasSuffix("2 reset credits available") == true,
            "Notification Center shows \(showing ?? "nothing")")

        // Shown once, it is not repeated.
        try await subject.deliverNotifications { events in
            await shade.post(events)
            return []
        }
        let again = await shade.posted.count
        XCTAssertEqual(again, 1)
    }
}
