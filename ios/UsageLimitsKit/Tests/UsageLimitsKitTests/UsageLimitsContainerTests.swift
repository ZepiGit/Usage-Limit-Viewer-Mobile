import XCTest
@testable import UsageLimitsKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The wiring, exercised end to end without a network or a keychain.
///
/// The container is the one place where the pieces meet, so it is where the mistakes that no
/// single unit test can see actually live: a credential deleted in the wrong order, a widget
/// snapshot that stops being written when the account list empties, a refresh that returns the
/// figures from before the sync it just ran. None of those is visible from inside the parts.
/// A clock a test can move, for the cases that are about time passing rather than a fixed
/// instant. `Sendable` by lock rather than by actor so a `@Sendable` now-closure can read it.
final class MovableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ start: Date) { current = start }
    var now: Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(by seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        current = current.addingTimeInterval(seconds)
    }
}

final class UsageLimitsContainerTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_757_000_000)
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("container-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Answers every request from a script, in order, repeating the last entry once the script
    /// runs out.
    ///
    /// Repeating rather than falling back to an empty 200, because the client retries a 5xx: a
    /// one-entry script of "the server is down" otherwise answers the retry with success, and a
    /// test written to prove a failure quietly proves nothing.
    private actor Transport: HTTPTransport {
        private var replies: [(status: Int, body: String)]
        private(set) var count = 0

        init(_ replies: [(status: Int, body: String)]) { self.replies = replies }

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            count += 1
            let reply: (status: Int, body: String)
            switch replies.count {
            case 0: reply = (status: 200, body: "{}")
            case 1: reply = replies[0]
            default: reply = replies.removeFirst()
            }
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://example.invalid")!,
                statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: [:])!
            return (Data(reply.body.utf8), response)
        }
    }

    /// A trimmed Codex usage body: one weekly window, 40% used.
    private let codexUsage = """
    { "plan_type": "plus",
      "rate_limit": { "allowed": true, "limit_reached": false,
        "primary_window": { "used_percent": 40, "limit_window_seconds": 604800,
                            "reset_after_seconds": 469200, "reset_at": 1757469200 },
        "secondary_window": null },
      "rate_limit_reset_credits": { "available_count": 0, "applicable_available_count": 0 } }
    """

    private func account(_ id: String = "a") -> ProviderAccount {
        ProviderAccount(
            id: id,
            provider: .codex,
            externalAccountID: "ext-\(id)",
            email: "\(id)@example.com",
            displayName: nil,
            plan: nil,
            credentialReference: "ref-\(id)",
            createdAt: Date(timeIntervalSince1970: 0),
            lastSuccessfulSync: nil)
    }

    private func container(
        _ replies: [(status: Int, body: String)],
        credentials: InMemoryCredentialStore = InMemoryCredentialStore(
            credentials: ["ref-a": OAuthCredentials(
                accessToken: "synthetic-access", refreshToken: "synthetic-refresh")])
    ) -> (UsageLimitsContainer, InMemoryCredentialStore) {
        (UsageLimitsContainer(
            directory: directory,
            credentials: credentials,
            transport: Transport(replies),
            now: { [now] in now }),
         credentials)
    }

    // MARK: - A refresh, end to end

    func testARefreshReachesTheProviderAndComesBackWithNumbers() async throws {
        // Every layer at once: the account cache, the credential store, the engine, the Codex
        // adapter, the parser. Each is tested alone; this is the only test that says they are
        // plugged into one another.
        let (subject, _) = container([(200, codexUsage), (200, #"{"credits": []}"#)])
        try await subject.add(account())

        let usage = try await subject.refresh()

        XCTAssertEqual(usage.count, 1)
        XCTAssertEqual(usage.first?.snapshot?.status, .ok)
        XCTAssertEqual(usage.first?.snapshot?.windows.first?.usedPercent, 40)
        XCTAssertEqual(usage.first?.account.plan, "Plus")
    }

    func testAProviderFailureLandsOnTheAccountRatherThanTheRun() async throws {
        // A dead provider is one red card, not a failed refresh. Throwing here would blank
        // three healthy accounts because a fourth was having a bad day.
        let (subject, _) = container([(500, "upstream is unwell")])
        try await subject.add(account())

        let usage = try await subject.refresh()

        XCTAssertEqual(usage.first?.snapshot?.status, .failed)
        XCTAssertNotNil(usage.first?.snapshot?.errorMessage)
    }

    func testTheReturnedUsageIsTheResultOfTheSyncThatJustRan() async throws {
        // Returned rather than left to the caller to re-read, because a re-read races the write
        // the sync just made and can answer with the figures from before it.
        let (subject, _) = container([(200, codexUsage), (200, #"{"credits": []}"#)])
        try await subject.add(account())

        let returned = try await subject.refresh()
        let reRead = await subject.usage()

        XCTAssertEqual(
            returned.first?.snapshot?.windows.first?.usedPercent,
            reRead.first?.snapshot?.windows.first?.usedPercent)
    }

    // MARK: - What the widget is told

    func testTheWidgetSnapshotIsWrittenWhereTheWidgetLooks() async throws {
        let (subject, _) = container([(200, codexUsage), (200, #"{"credits": []}"#)])
        try await subject.add(account())

        _ = try await subject.refresh()

        let published = GlanceSnapshotCodec.read(fromDirectory: directory)
        XCTAssertEqual(published.accountCount, 1)
        XCTAssertEqual(published.accounts.first?.rows.first?.remainingPercent, 60)
    }

    func testLastDropWinsAndAutomaticDoesNotMoveTheFirstPin() async throws {
        let (subject, credentials) = container([])
        for id in ["a", "b", "c"] { try await subject.add(account(id)) }
        try await subject.save(settings: AppSettings(statusIconsEnabled: true, pinnedAccountKeys: await subject.pinKeys(["a", "b", "c"])))
        try await SerialScheduling.run {
            let changes = subject.cliProxySync.changes
            await changes.acquire()
            let first = Task { try await subject.saveOverviewOrder(.manual(["b", "c", "a"])) }
            await SerialScheduling.settle()
            let last = Task { try await subject.saveOverviewOrder(.manual(["c", "b", "a"])) }
            await SerialScheduling.settle()
            let before = await subject.usage().map(\.account.id)
            changes.release()
            let results = await (first.result, last.result)
            try results.0.get()
            try results.1.get()
            XCTAssertEqual(before, ["a", "b", "c"])
        }
        let reopened = UsageLimitsContainer(directory: directory, credentials: credentials)
        let manual = await reopened.settings()
        XCTAssertTrue(manual.accountsManuallyOrdered)
        let published = GlanceSnapshotCodec.read(fromDirectory: directory)
        XCTAssertEqual(published.selecting(scope: .allAccounts, now: now).accounts.map(\.id), ["c", "b", "a"])
        XCTAssertEqual(PinnedAccountsCapture.capture(snapshot: published, at: now).accounts.first?.id, "c")

        try await reopened.saveOverviewOrder(.automatic)
        let automatic = GlanceSnapshotCodec.read(fromDirectory: directory)
        XCTAssertEqual(automatic.selecting(scope: .allAccounts, now: now).accounts.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(PinnedAccountsCapture.capture(snapshot: automatic, at: now).accounts.first?.id, "c")
        let saved = await SettingsStore(directory: directory).settings()
        let stored = await AccountRepository(directory: directory).accounts().map(\.id)
        XCTAssertFalse(saved.accountsManuallyOrdered)
        XCTAssertEqual(stored, ["c", "b", "a"])
    }

    func testFailedFlagWriteRollsBackTheRegisterAndLeavesWidgetUnchanged() async throws {
        let (subject, _) = container([])
        try await subject.add(account("a"))
        try await subject.add(account("b"))
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("settings.json"),
            withIntermediateDirectories: false)
        do {
            try await subject.saveOverviewOrder(.manual(["b", "a"]))
            XCTFail("The settings path is a directory")
        } catch { XCTAssertTrue(error is CocoaError, "\(error)") }
        let settings = await subject.settings()
        let live = await subject.usage().map(\.account.id)
        let reopened = await AccountRepository(directory: directory).accounts().map(\.id)
        XCTAssertFalse(settings.accountsManuallyOrdered)
        XCTAssertEqual(live, ["a", "b"])
        XCTAssertEqual(reopened, ["a", "b"])
        XCTAssertEqual(GlanceSnapshotCodec.read(fromDirectory: directory).accounts.map(\.id), ["a", "b"])
    }

    func testFailedRegisterWriteCannotEnableManualOrder() async throws {
        let (subject, _) = container([])
        try await subject.add(account("a"))
        try await subject.add(account("b"))
        let file = directory.appendingPathComponent(AccountRepository.fileName)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        do {
            try await subject.saveOverviewOrder(.manual(["b", "a"]))
            XCTFail("The register path is a directory")
        } catch { XCTAssertTrue(error is CocoaError, "\(error)") }
        let settings = await subject.settings()
        let live = await subject.usage().map(\.account.id)
        XCTAssertFalse(settings.accountsManuallyOrdered)
        XCTAssertEqual(live, ["a", "b"])
        XCTAssertEqual(GlanceSnapshotCodec.read(fromDirectory: directory).accounts.map(\.id), ["a", "b"])
    }

    func testSavingTheUsedModeRepublishesItToTheWidget() async throws {
        // The widget never reads settings, so the file is the only way a changed choice reaches
        // the home screen — and it must arrive without waiting for the next sync.
        let (subject, _) = container([(200, codexUsage), (200, #"{"credits": []}"#)])
        try await subject.add(account())
        XCTAssertEqual(GlanceSnapshotCodec.read(fromDirectory: directory).percentDisplay, .left)

        try await subject.save(settings: AppSettings(percentDisplay: .used))

        let published = GlanceSnapshotCodec.read(fromDirectory: directory)
        XCTAssertEqual(published.percentDisplay, .used)
        XCTAssertEqual(published.accountCount, 1)
    }

    func testSavingPinnedAccountsRepublishesTheirSettingsWithoutARefresh() async throws {
        let (subject, _) = container([])
        try await subject.add(account("a"))
        try await subject.add(account("b"))
        let initial = GlanceSnapshotCodec.read(fromDirectory: directory)
        XCTAssertFalse(initial.statusIconsEnabled)
        XCTAssertEqual(initial.pinnedAccountIDs, [])

        var settings = AppSettings(
            percentDisplay: .used, statusIconsEnabled: true, pinnedAccountKeys: await subject.pinKeys(["b", "a"]))
        try await subject.save(settings: settings)

        let enabled = GlanceSnapshotCodec.read(fromDirectory: directory)
        XCTAssertTrue(enabled.statusIconsEnabled)
        XCTAssertEqual(enabled.pinnedAccountIDs, ["a", "b"], "published in account order, as the widget selects them")
        XCTAssertEqual(enabled.percentDisplay, .used)
        XCTAssertEqual(enabled.accountCount, 2)

        settings.statusIconsEnabled = false
        try await subject.save(settings: settings)

        let disabled = GlanceSnapshotCodec.read(fromDirectory: directory)
        XCTAssertFalse(disabled.statusIconsEnabled)
        XCTAssertEqual(disabled.pinnedAccountIDs, ["a", "b"])
    }

    func testRemovingAnAccountReleasesOnlyItsPinInSettingsAndTheWidget() async throws {
        let (subject, credentials) = container([])
        try await subject.add(account("a"))
        try await subject.add(account("b"))
        let keys = await subject.pinKeys(["b", "a"])
        try await subject.save(settings: AppSettings(
            percentDisplay: .used, statusIconsEnabled: true, pinnedAccountKeys: [keys[0], keys[1], keys[1]]))

        try await subject.remove(id: "a")

        let settings = await subject.settings()
        XCTAssertTrue(settings.statusIconsEnabled)
        XCTAssertEqual(settings.pinnedAccountKeys, [keys[0]])
        XCTAssertEqual(settings.percentDisplay, .used)
        let published = GlanceSnapshotCodec.read(fromDirectory: directory)
        XCTAssertTrue(published.statusIconsEnabled)
        XCTAssertEqual(published.pinnedAccountIDs, ["b"])
        XCTAssertEqual(published.accounts.map(\.id), ["b"])

        let restarted = UsageLimitsContainer(
            directory: directory, credentials: credentials,
            transport: Transport([]), now: { [now] in now })
        let reopened = await restarted.settings()
        XCTAssertEqual(reopened.pinnedAccountKeys, [keys[0]])

        try await restarted.add(account("a"))
        XCTAssertEqual(GlanceSnapshotCodec.read(fromDirectory: directory).pinnedAccountIDs, ["b"])
    }

    func testAnEmptyAccountListIsStillPublished() async throws {
        // The tile has no other way to learn an account was removed. Skipping the publish
        // because there is nothing to sync leaves the home screen showing an account the user
        // deleted — with its last known numbers, indefinitely.
        let (subject, _) = container([(200, codexUsage), (200, #"{"credits": []}"#)])
        try await subject.add(account())
        _ = try await subject.refresh()
        XCTAssertFalse(GlanceSnapshotCodec.read(fromDirectory: directory).accounts.isEmpty)

        try await subject.remove(id: "a")

        XCTAssertTrue(GlanceSnapshotCodec.read(fromDirectory: directory).accounts.isEmpty)
    }

    func testARefreshOverAnUnreadableRegisterLeavesThePublishedSnapshotUntouched() async throws {
        // The plain read answers an undecodable register with no accounts. Publishing that
        // turned every tile into "No accounts yet" while the accounts still existed.
        let (subject, credentials) = container([(200, codexUsage), (200, #"{"credits": []}"#)])
        try await subject.add(account())
        _ = try await subject.refresh()
        let snapshotFile = directory.appendingPathComponent(GlanceSnapshotCodec.fileName)
        let published = try Data(contentsOf: snapshotFile)

        try Data("not json".utf8).write(to: directory.appendingPathComponent(AccountRepository.fileName))
        let duringFault = UsageLimitsContainer(
            directory: directory, credentials: credentials, transport: Transport([]), now: { [now] in now })
        _ = try await duringFault.refresh()

        XCTAssertEqual(try Data(contentsOf: snapshotFile), published)
        XCTAssertEqual(GlanceSnapshotCodec.read(fromDirectory: directory).accounts.map(\.id), ["a"])
    }

    func testACorruptCreditRegisterPreservesPublishedCreditsWithoutBlockingUsage() async throws {
        let (subject, credentials) = container([
            (200, #"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"8.00"}]}"#),
        ])
        let credit = try await subject.addCreditAccount(provider: .deepseek, key: "ds-secret")
        var settings = await subject.settings()
        settings.lockScreenCreditKey = credit.pinKey
        try await subject.save(settings: settings)
        guard case .loaded(let previous) = GlanceSnapshotCodec.loadCredits(fromDirectory: directory) else {
            return XCTFail("expected the initial credit publication")
        }
        let registerFile = directory.appendingPathComponent(CreditRepository.fileName)
        let register = try Data(contentsOf: registerFile)
        try Data("not json".utf8).write(to: registerFile)
        let restarted = UsageLimitsContainer(
            directory: directory, credentials: credentials, transport: Transport([]), now: { [now] in now })

        try await restarted.add(account())

        let published = GlanceSnapshotCodec.read(fromDirectory: directory)
        XCTAssertEqual(published.accounts.map(\.id), ["a"])
        XCTAssertEqual(published.credits, previous.credits)
        XCTAssertEqual(previous.lockScreenCreditID, credit.id)
        XCTAssertNil(published.lockScreenCreditID)
        XCTAssertTrue(published.lockScreenCreditUnavailable)
        XCTAssertFalse(String(decoding: try GlanceSnapshotCodec.encode(published), as: UTF8.self).contains(credit.pinKey))

        try register.write(to: registerFile)
        await restarted.publishCurrent()
        let recovered = GlanceSnapshotCodec.read(fromDirectory: directory)
        XCTAssertEqual(recovered.lockScreenCreditID, credit.id)
        XCTAssertFalse(recovered.lockScreenCreditUnavailable)
        try await restarted.removeCreditAccount(id: credit.id)
        XCTAssertEqual(GlanceSnapshotCodec.loadCredits(fromDirectory: directory), .empty)
    }

    func testUnreadableCreditRegisterKeepsThePinStateEvenWithoutCachedBalances() async throws {
        let (subject, _) = container([])
        try Data("not json".utf8).write(to: directory.appendingPathComponent(CreditRepository.fileName))
        var settings = await subject.settings()
        settings.lockScreenCreditKey = "private-id#instance"
        try await subject.save(settings: settings)
        guard case .loaded(let snapshot) = GlanceSnapshotCodec.loadCredits(fromDirectory: directory) else {
            return XCTFail("the accessory must be able to distinguish an unavailable pin from no balances")
        }
        XCTAssertTrue(snapshot.credits.isEmpty)
        XCTAssertTrue(snapshot.lockScreenCreditUnavailable)
        XCTAssertNil(snapshot.lockScreenCreditID)

        settings.lockScreenCreditKey = nil
        try await subject.save(settings: settings)
        XCTAssertEqual(GlanceSnapshotCodec.loadCredits(fromDirectory: directory), .empty)
    }

    func testACorruptCreditRegisterAndACorruptSnapshotStillPublishUsage() async throws {
        // With no readable balances anywhere there is nothing to keep, and skipping the
        // publication would leave every tile on the corrupt file for good.
        let (_, credentials) = container([])
        try Data("not json".utf8).write(to: directory.appendingPathComponent(CreditRepository.fileName))
        try Data("not json".utf8).write(to: directory.appendingPathComponent(GlanceSnapshotCodec.fileName))
        let restarted = UsageLimitsContainer(
            directory: directory, credentials: credentials, transport: Transport([]), now: { [now] in now })

        try await restarted.add(account())

        let published = GlanceSnapshotCodec.read(fromDirectory: directory)
        XCTAssertEqual(published.accounts.map(\.id), ["a"])
        XCTAssertTrue(published.credits.isEmpty)
    }

    func testARegisterThatRecoversBeforeTheCheckedReadPublishesItsAccounts() async throws {
        // The plain read failed and answered no accounts; the register became readable before
        // the publish checked it. Publishing the earlier empty list showed "No accounts yet" at
        // the moment the accounts could be read again.
        let (subject, credentials) = container([(200, codexUsage), (200, #"{"credits": []}"#)])
        try await subject.add(account())
        let registerFile = directory.appendingPathComponent(AccountRepository.fileName)
        let register = try Data(contentsOf: registerFile)

        try Data("not json".utf8).write(to: registerFile)
        let duringFault = UsageLimitsContainer(
            directory: directory, credentials: credentials, transport: Transport([]), now: { [now] in now })
        let readDuringFault = await duringFault.usage()
        XCTAssertTrue(readDuringFault.isEmpty)
        try register.write(to: registerFile)
        try FileManager.default.removeItem(at: directory.appendingPathComponent(GlanceSnapshotCodec.fileName))

        await duringFault.publishCurrent()

        XCTAssertEqual(GlanceSnapshotCodec.read(fromDirectory: directory).accounts.map(\.id), ["a"])
    }

    func testARefreshOverARegisterThatReadsEmptyStillPublishesTheEmptySnapshot() async throws {
        let (subject, credentials) = container([(200, codexUsage), (200, #"{"credits": []}"#)])
        try await subject.add(account())
        _ = try await subject.refresh()
        XCTAssertFalse(GlanceSnapshotCodec.read(fromDirectory: directory).accounts.isEmpty)

        try Data("[]".utf8).write(to: directory.appendingPathComponent(AccountRepository.fileName))
        let emptied = UsageLimitsContainer(
            directory: directory, credentials: credentials, transport: Transport([]), now: { [now] in now })
        _ = try await emptied.refresh()

        XCTAssertTrue(GlanceSnapshotCodec.read(fromDirectory: directory).accounts.isEmpty)
    }

    /// Answers the fast account at once and holds the slow one until its task is cancelled.
    private struct SlowAccountTransport: HTTPTransport {
        let usage: String
        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            if request.value(forHTTPHeaderField: "Authorization")?.contains("slow") == true {
                try await Task.sleep(nanoseconds: 60_000_000_000)
            }
            let body = request.value(forHTTPHeaderField: "OpenAI-Beta") == nil ? usage : #"{"credits": []}"#
            let response = HTTPURLResponse(url: request.url ?? URL(string: "https://example.invalid")!,
                statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
            return (Data(body.utf8), response)
        }
    }

    func testACancelledRefreshStillPublishesTheAccountsItRecorded() async throws {
        // A background task that runs out of time cancels the sync after some accounts were
        // already recorded. Skipping the publish left the widget on the previous generation
        // while the app's own cache held the new numbers.
        let subject = UsageLimitsContainer(
            directory: directory,
            credentials: InMemoryCredentialStore(credentials: [
                "ref-a": OAuthCredentials(accessToken: "fast", refreshToken: "r"),
                "ref-b": OAuthCredentials(accessToken: "slow", refreshToken: "r")]),
            transport: SlowAccountTransport(usage: codexUsage),
            now: { [now] in now })
        try await subject.add(account("a"))
        try await subject.add(account("b"))

        let refresh = Task { try await subject.refresh() }
        for _ in 0..<500 {
            if await subject.usage().first(where: { $0.account.id == "a" })?.snapshot != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        refresh.cancel()
        _ = try? await refresh.value

        let published = GlanceSnapshotCodec.read(fromDirectory: directory)
        XCTAssertEqual(published.accounts.first { $0.id == "a" }?.rows.first?.remainingPercent, 60)
    }

    func testTheWidgetFileHoldsNoTokenMaterial() async throws {
        // It lives in a container a second process reads, so this is worth asserting rather
        // than assuming.
        let (subject, _) = container([(200, codexUsage), (200, #"{"credits": []}"#)])
        try await subject.add(account())
        _ = try await subject.refresh()

        let contents = try String(
            contentsOf: directory.appendingPathComponent(GlanceSnapshotCodec.fileName),
            encoding: .utf8)

        XCTAssertFalse(contents.contains("synthetic-access"))
        XCTAssertFalse(contents.contains("synthetic-refresh"))
    }

    // MARK: - Signing in

    /// A JWT payload carrying the claims Codex's profile reads. Synthetic throughout.
    private func idToken() throws -> String {
        let claims: [String: Any] = [
            "sub": "user-1", "email": "someone@example.com",
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "acct-1", "chatgpt_plan_type": "plus",
            ],
        ]
        let encoded = try JSONSerialization
            .data(withJSONObject: claims, options: [.sortedKeys])
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "header.\(encoded).signature"
    }

    func testSigningInStoresBothTheAccountAndItsCredentials() async throws {
        // The end of the flow that makes every other part of the app reachable. An account with
        // no credential is a row that can never sync and offers no way to repair itself.
        let token = try idToken()
        let (subject, credentials) = container([
            (200, #"{"user_code": "ABCD", "device_auth_id": "d-1"}"#),
            (200, #"{"authorization_code": "code-1", "code_verifier": "v-1"}"#),
            (200, #"{"access_token": "acc", "refresh_token": "ref", "id_token": "\#(token)", "expires_in": 3600}"#),
        ], credentials: InMemoryCredentialStore())

        let challenge = try await subject.beginLogin(provider: .codex)
        let account = try await subject.completeLogin(provider: .codex, challenge: challenge)

        XCTAssertEqual(challenge.userCode, "ABCD")
        XCTAssertEqual(account.externalAccountID, "acct-1")
        XCTAssertEqual(account.email, "someone@example.com")
        XCTAssertEqual(account.plan, "Plus")
        // The account id scopes team and enterprise quota, and travels as a header on the usage
        // call — so it has to survive from the sign-in that learned it.
        XCTAssertEqual(account.attributes["chatgpt_account_id"], "acct-1")

        let stored = try await credentials.load(reference: account.credentialReference)
        XCTAssertEqual(stored?.accessToken, "acc")
    }

    func testSigningInAgainUpdatesTheAccountRatherThanDuplicatingIt() async throws {
        // Re-authenticating changes the tokens, not the identity. A second row for the same
        // account would double every figure the overview adds up.
        let token = try idToken()
        let replies: [(status: Int, body: String)] = [
            (200, #"{"user_code": "ABCD", "device_auth_id": "d-1"}"#),
            (200, #"{"authorization_code": "code-1", "code_verifier": "v-1"}"#),
            (200, #"{"access_token": "acc", "id_token": "\#(token)", "expires_in": 3600}"#),
            (200, #"{"user_code": "EFGH", "device_auth_id": "d-2"}"#),
            (200, #"{"authorization_code": "code-2", "code_verifier": "v-2"}"#),
            (200, #"{"access_token": "acc-2", "id_token": "\#(token)", "expires_in": 3600}"#),
        ]
        let (subject, _) = container(replies, credentials: InMemoryCredentialStore())

        let first = try await subject.beginLogin(provider: .codex)
        _ = try await subject.completeLogin(provider: .codex, challenge: first)
        let second = try await subject.beginLogin(provider: .codex)
        _ = try await subject.completeLogin(provider: .codex, challenge: second)

        let usage = await subject.usage()
        XCTAssertEqual(usage.count, 1)
    }

    func testAProviderAPhoneCannotSignIntoSaysSoRatherThanFailingLater() async throws {
        let (subject, _) = container([])

        do {
            _ = try await subject.beginLogin(provider: .claude)
            XCTFail("Claude cannot be signed into from here")
        } catch let error as DeviceLoginError {
            guard case .unsupportedOnThisPlatform(let reason) = error else {
                return XCTFail("expected unsupportedOnThisPlatform, got \(error)")
            }
            XCTAssertFalse(reason.isEmpty)
        }
    }

    // MARK: - Spending a reset credit

    /// A Codex payload holding two credits, of which the provider says NONE applies right now.
    private let creditsHeldButNoneApplicable = """
    { "plan_type": "plus",
      "rate_limit": { "allowed": false, "limit_reached": true,
        "primary_window": { "used_percent": 100, "limit_window_seconds": 18000,
                            "reset_after_seconds": 3600, "reset_at": 1757003600 } },
      "rate_limit_reset_credits": { "available_count": 2, "applicable_available_count": 0 } }
    """

    /// The same account with one credit the provider says can be applied.
    private let creditApplicable = """
    { "plan_type": "plus",
      "rate_limit": { "allowed": false, "limit_reached": true,
        "primary_window": { "used_percent": 100, "limit_window_seconds": 18000,
                            "reset_after_seconds": 3600, "reset_at": 1757003600 } },
      "rate_limit_reset_credits": { "available_count": 2, "applicable_available_count": 1 } }
    """

    func testTheApplicableCountSurvivesIntoTheSnapshot() async throws {
        // The client reads this off the one source that reports it. Losing it at the model
        // boundary leaves the redeem control gated on the HELD count, which is the exact bug
        // that reading it was meant to fix.
        let (subject, _) = container([
            (200, creditsHeldButNoneApplicable), (200, #"{"credits": [], "available_count": 2}"#),
        ])
        try await subject.add(account())

        let usage = try await subject.refresh()

        XCTAssertEqual(usage.first?.snapshot?.heldResetCredits, 2)
        XCTAssertEqual(usage.first?.snapshot?.spendableResetCredits, 0)
    }

    func testCreditsHeldButNotApplicableCannotBeSpent() async throws {
        // Two credits in the balance and none that applies. Offering the spend would take one
        // against a refusal the user watches their balance absorb.
        let (subject, _) = container([
            (200, creditsHeldButNoneApplicable), (200, #"{"credits": [], "available_count": 2}"#),
        ])
        try await subject.add(account())
        _ = try await subject.refresh()

        do {
            _ = try await subject.redeemResetCredit(accountID: "a")
            XCTFail("a credit that does not apply must not be spent")
        } catch let error as UsageLimitsContainer.ResetCreditError {
            XCTAssertEqual(error, .noneApplicable)
        }
    }

    func testAnApplicableCreditIsSpentAndTheAccountRefreshed() async throws {
        let (subject, _) = container([
            (200, creditApplicable), (200, #"{"credits": [], "available_count": 2}"#),
            (200, "{}"),                                        // the redemption itself
            (200, creditApplicable), (200, #"{"credits": [], "available_count": 1}"#),
        ])
        try await subject.add(account())
        _ = try await subject.refresh()

        let usage = try await subject.redeemResetCredit(accountID: "a")

        XCTAssertEqual(usage.first?.snapshot?.status, .ok)
    }

    func testAnExpiredTokenIsRenewedBeforeTheCreditIsSpent() async throws {
        // Redemption loaded the stored pair and sent it as-is. Leave the app open past the
        // access token's expiry, tap redeem, and it failed with 401 while a perfectly usable
        // refresh token sat in the store — the user told their credit could not be spent for
        // a reason entirely inside this app, on the one action where that is least acceptable.
        //
        // Which is why the clock moves here rather than the credential starting expired: the
        // token has to be good enough for the first sync and stale by the time the button is
        // pressed, and that is precisely an app left open for an hour.
        let clock = MovableClock(now)
        let expiring = OAuthCredentials(
            accessToken: "first-access",
            refreshToken: "live-refresh",
            expiresAt: now.addingTimeInterval(1800))
        let store = InMemoryCredentialStore(credentials: ["ref-a": expiring])
        let transport = Transport([
            (200, creditApplicable), (200, #"{"credits": [], "available_count": 2}"#),
            (200, #"{"access_token":"fresh-access","refresh_token":"live-refresh","expires_in":3600}"#),
            (200, "{}"),                                        // the redemption itself
            (200, creditApplicable), (200, #"{"credits": [], "available_count": 1}"#),
        ])
        let subject = UsageLimitsContainer(
            directory: directory,
            credentials: store,
            transport: transport,
            now: { clock.now })

        try await subject.add(account())
        _ = try await subject.refresh()

        // An hour passes with the app open. The stored access token is now past its expiry.
        clock.advance(by: 3600)

        let usage = try await subject.redeemResetCredit(accountID: "a")

        XCTAssertEqual(usage.first?.snapshot?.status, .ok)
        let stored = try await store.load(reference: "ref-a")
        XCTAssertEqual(stored?.accessToken, "fresh-access",
                       "the renewed pair must be the one that was persisted and sent")
    }

    func testARefusedRenewalAsksForANewSignInInsteadOfDenyingTheCredit() async throws {
        let clock = MovableClock(now)
        let store = InMemoryCredentialStore(credentials: ["ref-a": OAuthCredentials(
            accessToken: "first-access", refreshToken: "revoked-refresh",
            expiresAt: now.addingTimeInterval(1800))])
        let subject = UsageLimitsContainer(
            directory: directory,
            credentials: store,
            transport: Transport([
                (200, creditApplicable), (200, #"{"credits": [], "available_count": 2}"#),
                (401, #"{"error":"invalid_grant"}"#),
            ]),
            now: { clock.now })
        try await subject.add(account())
        _ = try await subject.refresh()
        clock.advance(by: 3600)

        do {
            _ = try await subject.redeemResetCredit(accountID: "a")
            XCTFail("a revoked sign-in cannot spend a credit")
        } catch {
            XCTAssertEqual(error.localizedDescription, NotificationEvaluator.signInExpiredMessage)
        }
    }

    func testAnUnknownAccountCannotSpendAnything() async throws {
        let (subject, _) = container([])

        do {
            _ = try await subject.redeemResetCredit(accountID: "ghost")
            XCTFail("there is no such account")
        } catch let error as UsageLimitsContainer.ResetCreditError {
            XCTAssertEqual(error, .notAvailable)
        }
    }

    // MARK: - Notifications

    /// A payload whose 5-hour window is nearly spent, so the evaluator has something to say.
    private let codexLow = """
    { "plan_type": "plus",
      "rate_limit": { "allowed": true, "limit_reached": false,
        "primary_window": { "used_percent": 95, "limit_window_seconds": 18000,
                            "reset_after_seconds": 3600, "reset_at": 1757003600 },
        "secondary_window": null } }
    """

    func testAnEdgeIsOfferedOnceAndNotAgain() async throws {
        // The property the whole ledger exists for. Re-deriving from the snapshot would say
        // "low quota" every thirty minutes for as long as the account stayed low, which is what
        // makes people switch notifications off.
        let (subject, _) = container([(200, codexLow), (200, #"{"credits": []}"#)])
        try await subject.add(account())
        _ = try await subject.refresh()

        let first = try await subject.pendingNotifications()
        let second = try await subject.pendingNotifications()

        XCTAssertFalse(first.isEmpty)
        XCTAssertTrue(second.isEmpty)
    }

    func testAClaimSurvivesTheProcessThatMadeIt() async throws {
        // A background refresh runs in a fresh process. Without the file, every one of them
        // would re-announce the same edge.
        let (subject, credentials) = container([(200, codexLow), (200, #"{"credits": []}"#)])
        try await subject.add(account())
        _ = try await subject.refresh()
        _ = try await subject.pendingNotifications()

        let restarted = UsageLimitsContainer(
            directory: directory, credentials: credentials,
            transport: Transport([]), now: { [now] in now })

        let again = try await restarted.pendingNotifications()
        XCTAssertTrue(again.isEmpty)
    }

    func testAnAlertTheUserTurnedOffIsNotOffered() async throws {
        let (subject, _) = container([(200, codexLow), (200, #"{"credits": []}"#)])
        try await subject.add(account())
        _ = try await subject.refresh()

        var settings = AppSettings()
        settings.notifications.notifyBelow20Percent = false
        settings.notifications.notifyBelow10Percent = false
        settings.notifications.notifyOnExhausted = false
        try await subject.save(settings: settings)

        let pending = try await subject.pendingNotifications()
        XCTAssertTrue(pending.isEmpty, "offered: \(pending.map(\.key))")
    }

    func testSettingsSurviveTheProcess() async throws {
        let (subject, credentials) = container([])
        try await subject.save(settings: AppSettings(syncIntervalMinutes: 180))

        let restarted = UsageLimitsContainer(
            directory: directory, credentials: credentials,
            transport: Transport([]), now: { [now] in now })

        let minutes = await restarted.settings().syncIntervalMinutes
        XCTAssertEqual(minutes, 180)
    }

    func testRemovingAnAccountClearsWhatWasSaidAboutIt() async throws {
        // Re-added under the same id, it would otherwise inherit records saying every edge had
        // already been announced, and stay silent while genuinely low.
        // Four replies: usage and credits for each of the two refreshes below.
        let (subject, credentials) = container([
            (200, codexLow), (200, #"{"credits": []}"#),
            (200, codexLow), (200, #"{"credits": []}"#),
        ])
        try await subject.add(account())
        _ = try await subject.refresh()
        let before = try await subject.pendingNotifications()
        XCTAssertFalse(before.isEmpty)

        try await subject.remove(id: "a")
        // Re-adding an account means signing in again, so the credential comes back with it —
        // `remove` deleted it, which is the behaviour a neighbouring test pins.
        try await credentials.save(
            OAuthCredentials(accessToken: "synthetic-access", refreshToken: "synthetic-refresh"),
            reference: "ref-a")
        try await subject.add(account())
        _ = try await subject.refresh()

        let after = try await subject.pendingNotifications()
        XCTAssertFalse(after.isEmpty, "nothing offered for the re-added account")
    }

    // MARK: - Removing an account

    func testRemovingAnAccountRemovesItsCredentialToo() async throws {
        // A keychain entry nothing references is invisible, unreachable, and still grants access
        // to a paid account.
        let (subject, credentials) = container([])
        try await subject.add(account())

        try await subject.remove(id: "a")

        let left = try await credentials.load(reference: "ref-a")
        XCTAssertNil(left)
        let accounts = await subject.usage()
        XCTAssertTrue(accounts.isEmpty)
    }

    func testAFailedPinSaveStillRemovesTheAccountClearsItsLedgerAndPublishes() async throws {
        let (subject, credentials) = container([
            (200, codexLow), (200, #"{"credits": []}"#),
            (200, codexLow), (200, #"{"credits": []}"#),
        ])
        try await subject.add(account())
        _ = try await subject.refresh()
        let pinned = await subject.pinKeys(["a"])
        try await subject.save(settings: AppSettings(statusIconsEnabled: true, pinnedAccountKeys: pinned))
        let settings = await subject.settings()
        XCTAssertEqual(settings.pinnedAccountKeys, pinned)
        let before = try await subject.pendingNotifications()
        XCTAssertFalse(before.isEmpty)
        XCTAssertEqual(GlanceSnapshotCodec.read(fromDirectory: directory).accounts.map(\.id), ["a"])

        // Fail the pin write after preferences are cached, without blocking the other files.
        let settingsFile = directory.appendingPathComponent("settings.json")
        try FileManager.default.removeItem(at: settingsFile)
        try FileManager.default.createDirectory(at: settingsFile, withIntermediateDirectories: false)

        do {
            try await subject.remove(id: "a")
        } catch {
            XCTFail("pin cleanup must not fail an otherwise completed removal: \(error)")
        }

        let usage = await subject.usage()
        XCTAssertTrue(usage.isEmpty)
        let credential = try await credentials.load(reference: "ref-a")
        XCTAssertNil(credential)
        XCTAssertTrue(GlanceSnapshotCodec.read(fromDirectory: directory).accounts.isEmpty)

        try await credentials.save(
            OAuthCredentials(accessToken: "synthetic-access", refreshToken: "synthetic-refresh"),
            reference: "ref-a")
        try await subject.add(account())
        _ = try await subject.refresh()
        let after = try await subject.pendingNotifications()
        XCTAssertFalse(after.isEmpty, "ledger cleanup must let a re-added account announce its low quota")

        // The settings file still cannot be written. The account added again is a new instance,
        // which the pin made for the removed one does not name, so it is not pinned.
        let republished = GlanceSnapshotCodec.read(fromDirectory: directory)
        XCTAssertEqual(republished.accounts.map(\.id), ["a"])
        XCTAssertTrue(PinnedAccountsCapture.capture(snapshot: republished, at: now).accounts.isEmpty,
            "a removed account must not reappear in the pinned widget without being pinned again")
        let inUse = await subject.settings()
        XCTAssertEqual(inUse.pinnedAccountKeys, [])
    }

    func testAPinWhoseRemovalNeverReachedDiskDoesNotSelectTheSameAccountAddedAgainAfterARestart() async throws {
        let (subject, credentials) = container([])
        try await subject.add(account())
        try await subject.save(settings: AppSettings(statusIconsEnabled: true, pinnedAccountKeys: await subject.pinKeys(["a"])))
        let settingsFile = directory.appendingPathComponent("settings.json")
        let pinnedBytes = try Data(contentsOf: settingsFile)

        try await subject.remove(id: "a")
        try await subject.add(account())
        // Every settings write in between failed and left the previous valid file in place.
        try pinnedBytes.write(to: settingsFile)

        let restarted = UsageLimitsContainer(
            directory: directory, credentials: credentials, transport: Transport([]), now: { [now] in now })
        _ = try await restarted.refresh()

        let published = GlanceSnapshotCodec.read(fromDirectory: directory)
        XCTAssertEqual(published.accounts.map(\.id), ["a"])
        XCTAssertTrue(PinnedAccountsCapture.capture(snapshot: published, at: now).accounts.isEmpty,
            "a pin made for the removed account must not select the account added again")
    }

    func testAnUnreadableRegisterDuringAReconnectKeepsTheExistingPin() async throws {
        let (subject, credentials) = container([])
        try await subject.add(account())
        try await subject.save(settings: AppSettings(statusIconsEnabled: true, pinnedAccountKeys: await subject.pinKeys(["a"])))
        let registerFile = directory.appendingPathComponent(AccountRepository.fileName)
        let register = try Data(contentsOf: registerFile)

        try Data("not json".utf8).write(to: registerFile)
        let duringFault = UsageLimitsContainer(
            directory: directory, credentials: credentials, transport: Transport([]), now: { [now] in now })
        do {
            try await duringFault.add(account())
            XCTFail("a reconnect on top of an unreadable register must not be persisted")
        } catch {}

        try register.write(to: registerFile)
        let recovered = UsageLimitsContainer(
            directory: directory, credentials: credentials, transport: Transport([]), now: { [now] in now })
        _ = try await recovered.refresh()

        let published = GlanceSnapshotCodec.read(fromDirectory: directory)
        XCTAssertEqual(PinnedAccountsCapture.capture(snapshot: published, at: now).accounts.map(\.id), ["a"],
            "a failed reconnect must not cost the existing account its pin")
    }

    func testReconnectingAnAccountThatStillExistsKeepsItsPin() async throws {
        let (subject, _) = container([(200, codexLow), (200, #"{"credits": []}"#)])
        try await subject.add(account())
        try await subject.save(settings: AppSettings(statusIconsEnabled: true, pinnedAccountKeys: await subject.pinKeys(["a"])))

        try await subject.add(account())
        _ = try await subject.refresh()

        let settings = await subject.settings()
        let key = await subject.pinKeys(["a"])
        XCTAssertEqual(settings.pinnedAccountKeys, key)
        let snapshot = GlanceSnapshotCodec.read(fromDirectory: directory)
        XCTAssertEqual(PinnedAccountsCapture.capture(snapshot: snapshot, at: now).accounts.map(\.id), ["a"])
    }

    func testAFailedCredentialDeleteLeavesTheAccountVisible() async throws {
        // The recoverable order. If the delete fails the user still sees the account and can
        // try again; the other order leaves an orphaned credential nothing can ever reach.
        let refusing = RefusingCredentialStore()
        let subject = UsageLimitsContainer(
            directory: directory, credentials: refusing,
            transport: Transport([]), now: { [now] in now })
        try await subject.add(account())

        do {
            try await subject.remove(id: "a")
            XCTFail("the delete failed; the removal must not report success")
        } catch {
            // expected
        }

        let accounts = await subject.usage()
        XCTAssertEqual(accounts.count, 1)
    }

    // MARK: - Reinstall

    func testAReinstallCanForgetCredentialsThatOutlivedTheApp() async throws {
        // Keychain items survive the app being deleted while everything in the container does
        // not. Without this, a user who deletes the app to revoke its access and later
        // reinstalls finds every paid account still connected, with no sign-in.
        let (subject, credentials) = container([])

        try await subject.purgeCredentialsFromPreviousInstall()

        let left = try await credentials.load(reference: "ref-a")
        XCTAssertNil(left)
    }

    // MARK: - The install check

    func testAReinstallDoesNotInheritTheCredentialsOfThePreviousInstall() async throws {
        // Keychain items outlive the app being deleted; the container does not. A user who
        // deletes the app to revoke its access and reinstalls therefore arrives with an empty
        // container and a keychain still holding every token. `purgeCredentialsFromPreviousInstall`
        // was written for exactly this and then never called from anywhere, so the guarantee was
        // documented and absent.
        let store = InMemoryCredentialStore(
            credentials: ["ref-a": OAuthCredentials(
                accessToken: "left-behind", refreshToken: "left-behind-refresh")])
        let (subject, _) = container([], credentials: store)

        try await subject.prepareForUse()

        let references = try await store.allReferences()
        XCTAssertEqual(references, [], "a fresh container means a reinstall: nothing carries over")
    }

    func testAnExistingInstallKeepsItsAccountsWhenTheMarkerFirstAppears() async throws {
        // The half that makes the purge safe to ship. Every installation that predates the
        // marker also lacks one, so "no marker means purge" would sign out every existing user
        // on the upgrade that introduced it. An existing accounts file is what distinguishes an
        // install already in use from a genuinely new container.
        let store = InMemoryCredentialStore(
            credentials: ["ref-a": OAuthCredentials(
                accessToken: "synthetic-access", refreshToken: "synthetic-refresh")])
        let (subject, _) = container([], credentials: store)
        try await subject.add(account())

        // A second container over the same directory: the app relaunching after the upgrade.
        let upgraded = UsageLimitsContainer(
            directory: directory,
            credentials: store,
            transport: Transport([]),
            now: { [now] in now })
        try await upgraded.prepareForUse()

        let references = try await store.allReferences()
        XCTAssertEqual(references, ["ref-a"], "an install with accounts must not be purged")
        let accounts = await upgraded.usage()
        XCTAssertEqual(accounts.count, 1)
    }

    func testTheInstallCheckRunsOnceAndIsNotRepeatedAfterALogin() async throws {
        // The marker is what stops the purge running a second time. Without it, the next launch
        // would find no marker again and wipe the credentials the user has just signed in with.
        let store = InMemoryCredentialStore(credentials: [:])
        let (subject, _) = container([], credentials: store)
        try await subject.prepareForUse()

        try await subject.add(account())

        let relaunched = UsageLimitsContainer(
            directory: directory,
            credentials: store,
            transport: Transport([]),
            now: { [now] in now })
        try await relaunched.prepareForUse()

        let accounts = await relaunched.usage()
        XCTAssertEqual(accounts.count, 1, "the marker must survive to the next launch")
    }

    /// Refuses to delete, so the ordering inside `remove` can be observed.
    private actor RefusingCredentialStore: CredentialStore {
        private struct Refused: Error {}
        private var stored: [String: OAuthCredentials] = [:]

        func load(reference: String) async throws -> OAuthCredentials? { stored[reference] }
        func save(_ credentials: OAuthCredentials, reference: String) async throws {
            stored[reference] = credentials
        }
        func updateIfPresent(
            _ credentials: OAuthCredentials, reference: String
        ) async throws -> Bool {
            guard stored[reference] != nil else { return false }
            stored[reference] = credentials
            return true
        }
        func delete(reference: String) async throws { throw Refused() }
        func removeAll() async throws { throw Refused() }
        func allReferences() async throws -> [String] { Array(stored.keys) }
    }
    // MARK: - Signing in with a pasted key

    private static let kimiUsage = #"""
        {"user_id": "kimi-user-7", "usage": [
          {"name": "5h limit", "used": 30, "limit": 100, "reset_time": 1757003600}
        ]}
        """#

    /// The account is filed under the id KIMI states, not under a digest of the key.
    ///
    /// The difference only shows up later, which is why it needs a test rather than a reading:
    /// a user who rotates their key in the console comes back with a different digest, so a
    /// digest-named account is a SECOND account for the same subscription — with the first left
    /// behind holding a key that no longer works. This fails against the version that always
    /// digested.
    func testAPastedKeyAccountIsNamedByTheProviderNotByTheKey() async throws {
        let (subject, _) = container([(200, Self.kimiUsage)])

        let account = try await subject.completePastedKeyLogin(provider: .kimi, key: "sk-synthetic-1")

        XCTAssertEqual(account.externalAccountID, "kimi-user-7")
        XCTAssertEqual(account.provider, .kimi)
    }

    /// The same subscription, a rotated key: one account, not two.
    func testRotatingTheKeyKeepsOneAccount() async throws {
        let (subject, _) = container([(200, Self.kimiUsage), (200, Self.kimiUsage)])

        _ = try await subject.completePastedKeyLogin(provider: .kimi, key: "sk-synthetic-1")
        _ = try await subject.completePastedKeyLogin(provider: .kimi, key: "sk-synthetic-2")

        let ids = await subject.usage().map(\.account.id)
        XCTAssertEqual(ids, ["kimi:kimi-user-7"], "a rotated key must not mint a second account")
    }

    /// A payload that names nobody still has to produce a stable account, and the only thing
    /// left to derive one from is the key itself — one way, never reversible into it.
    func testAPayloadWithoutAnIdentityFallsBackToADigestOfTheKey() async throws {
        let anonymous = #"{"usage": [{"name": "5h limit", "used": 30, "limit": 100}]}"#
        let (subject, _) = container([(200, anonymous)])

        let account = try await subject.completePastedKeyLogin(provider: .kimi, key: "sk-synthetic-1")

        XCTAssertEqual(
            account.externalAccountID, UsageLimitsContainer.pastedKeyIdentity("sk-synthetic-1"))
        // Worked out apart from the app: 64-bit FNV-1a over the key's UTF-8 bytes, unpadded
        // lowercase hex (the leading zero digit is dropped). A changed digest would file every
        // key-only account under a new id after an update, so the value itself is pinned.
        XCTAssertEqual(account.externalAccountID, "key-d32f55f860827d3")
        XCTAssertFalse(
            account.externalAccountID.contains("sk-synthetic-1"),
            "the key itself must never become the account id")
    }

}
