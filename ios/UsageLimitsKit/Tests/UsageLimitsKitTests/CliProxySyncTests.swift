import XCTest
@testable import UsageLimitsKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Holds whoever waits until it is opened.
private actor Hold {
    private var isOpen = false
    private var held: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if !isOpen { await withCheckedContinuation { held.append($0) } }
    }

    func open() {
        isOpen = true
        held.forEach { $0.resume() }
        held = []
    }

    /// Waits as a connection does, which also ends when its task is cancelled.
    nonisolated func connection() async throws {
        await withTaskCancellationHandler { await wait() } onCancel: { Task { await open() } }
        try Task.checkCancellation()
    }
}

/// The time of the app under test. The unchecked conformance is sound because of the lock.
private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ start: Date) { value = start }

    var now: Date { lock.withLock { value } }
    func advance(minutes: Double) { lock.withLock { value += minutes * 60 } }
}

/// One Claude file on the server.
private struct ServerFile: Sendable {
    var id: String
    var stableID: String
    var organization = "org-one"
    var email = "ada@example.test"
    /// Whether the list names the address, and not only the provider.
    var listsEmail = true
    var disabled = false
    var needsSignIn = false
    /// When the server last wrote it; nil for a server that does not say.
    var revision: String?
    /// What the list and the profile say about the plan.
    var tier: String?
    /// Makes it a Codex file of this workspace.
    var codexWorkspace: String?

    static let one = ServerFile(id: "one.json", stableID: "uuid-one")
    static let two = ServerFile(id: "two.json", stableID: "uuid-two", email: "bob@example.test")

    func with(_ change: (inout ServerFile) -> Void) -> ServerFile {
        var copy = self
        change(&copy)
        return copy
    }
}

/// Plays the CLIProxyAPI server and Anthropic.
private actor World: HTTPTransport {
    var files: [ServerFile] = []
    /// Nil is a failed connection.
    var status: Int? = 200
    var errorBody = ""
    /// Who a direct sign-in belongs to.
    var direct = ServerFile.one
    var directProfileStatus = 200
    var listHold: Hold?
    var usageHold: Hold?
    var profileHold: Hold?
    var directHold: Hold?
    /// The files whose identity request the server cannot pass on.
    var failedProfiles: Set<String> = []
    /// The files whose usage the server cannot read.
    var failedUsages: Set<String> = []
    var failedUsageStatus = 502
    /// The files `usageHold` is for; nil is all of them.
    var heldUsages: Set<String>?
    /// What the provider answers to an identity request through the server.
    var profileStatus = 200
    /// What the provider answers to a usage request through the server.
    var usageStatus = 200
    /// What it answers to an account signed in directly.
    var directUsageStatus = 200
    var hasMore = false
    private(set) var lists = 0
    private(set) var calls: [String] = []
    private(set) var directRequests: [(url: String, authorization: String?)] = []

    func set(files: [ServerFile]) { self.files = files }
    func set(status: Int?, body: String = "") { (self.status, errorBody) = (status, body) }
    func set(direct: ServerFile) { self.direct = direct }
    func set(hasMore: Bool) { self.hasMore = hasMore }
    func fail(profiles: Set<String>) { failedProfiles = profiles }
    func fail(usages: Set<String>, status: Int = 502) { (failedUsages, failedUsageStatus) = (usages, status) }
    func set(profileStatus: Int) { self.profileStatus = profileStatus }
    func set(usageStatus: Int) { self.usageStatus = usageStatus }
    func set(directProfileStatus: Int) { self.directProfileStatus = directProfileStatus }
    func set(directUsageStatus: Int) { self.directUsageStatus = directUsageStatus }
    func hold(
        list: Hold? = nil, usage: Hold? = nil, of usages: Set<String>? = nil, profile: Hold? = nil, direct: Hold? = nil
    ) {
        (listHold, usageHold, profileHold, directHold) = (list, usage, profile, direct)
        heldUsages = usages
    }

    private static func json(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    private static func profile(_ file: ServerFile) throws -> String {
        var organization = ["uuid": file.organization]
        organization["rate_limit_tier"] = file.tier
        return try json(["account": ["uuid": file.stableID, "email": file.email], "organization": organization])
    }

    private static let usage = #"{"five_hour":{"utilization":21.0},"seven_day":{"utilization":63.0}}"#

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let reply: (status: Int?, body: String)
        if url.host?.hasSuffix(".example.test") != true {
            try await directHold?.connection()
            reply = try answerDirectly(request, url: url.absoluteString)
        } else if url.path.hasSuffix("/credentials") {
            lists += 1
            try await listHold?.connection()
            reply = try (status, status == 200 && errorBody.isEmpty ? list() : errorBody)
        } else {
            let call = try cliProxyBody(request)
            let index = try XCTUnwrap(call["auth_index"] as? String)
            let target = try XCTUnwrap(call["url"] as? String)
            calls.append(index + " " + target)
            let file = try XCTUnwrap(files.first { $0.id == index })
            let isProfile = target == ProviderEndpoints.Claude.profileURL
            let isHeld = isProfile || heldUsages?.contains(index) != false
            if isHeld { try await (isProfile ? profileHold : usageHold)?.connection() }
            if (isProfile ? failedProfiles : failedUsages).contains(index) {
                reply = (isProfile ? 502 : failedUsageStatus, "")
            } else {
                let body = try isProfile ? Self.profile(file) : Self.usage
                reply = (200, try Self.json(["status_code": isProfile ? profileStatus : usageStatus, "body": body]))
            }
        }
        guard let status = reply.status, let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])
        else { throw URLError(.cannotConnectToHost) }
        return (Data(reply.body.utf8), response)
    }

    private func list() throws -> String {
        var entries: [[String: Any]] = files.map { file in
            var entry: [String: Any] = [
                "id": file.id, "type": "claude", "auth_index": file.id, "email": file.listsEmail ? file.email : "",
                "disabled": file.disabled, "requires_sign_in": file.needsSignIn, "source": "file",
            ]
            entry["modtime"] = file.revision
            entry["rate_limit_tier"] = file.tier
            if let workspace = file.codexWorkspace {
                entry["type"] = "codex"
                entry["id_token"] = ["chatgpt_account_id": workspace]
            }
            return entry
        }
        entries.append(["id": "key.json", "type": "gemini", "disabled": false])
        return try Self.json(hasMore ? ["files": entries, "has_more": true] : ["files": entries])
    }

    private func answerDirectly(_ request: URLRequest, url: String) throws -> (status: Int?, body: String) {
        directRequests.append((url, request.value(forHTTPHeaderField: "Authorization")))
        switch url {
        case ProviderEndpoints.Claude.tokenURL: return (200, #"{"access_token":"direct-access","expires_in":3600}"#)
        case ProviderEndpoints.Claude.profileURL: return (directProfileStatus, try Self.profile(direct))
        default: return (directUsageStatus, Self.usage)
        }
    }
}

/// Records what is read and can refuse to save a sign-in.
private actor Vault: CredentialStore {
    struct Refused: Error {}
    private var stored: [String: OAuthCredentials] = [:]
    private(set) var loads: [String] = []
    private var refusesSaves = false
    private var loadError: (any Error)?
    private var deleteHold: Hold?
    private var deletesBeforeHold = false

    /// - Parameter deleted: whether the item is already gone while the deletion is held.
    func hold(delete hold: Hold, deleted: Bool) { (deleteHold, deletesBeforeHold) = (hold, deleted) }
    func refuseSaves() { refusesSaves = true }
    func fail(loads error: (any Error)?) { loadError = error }
    func forgetLoads() { loads = [] }

    func load(reference: String) async throws -> OAuthCredentials? {
        loads.append(reference)
        if let loadError { throw loadError }
        return stored[reference]
    }
    func save(_ credentials: OAuthCredentials, reference: String) async throws {
        if refusesSaves { throw Refused() }
        stored[reference] = credentials
    }
    func updateIfPresent(_ credentials: OAuthCredentials, reference: String) async throws -> Bool {
        guard stored[reference] != nil else { return false }
        stored[reference] = credentials
        return true
    }
    func delete(reference: String) async throws {
        if deletesBeforeHold { stored[reference] = nil }
        await deleteHold?.wait()
        stored[reference] = nil
    }
    func removeAll() async throws { stored = [:] }
    func allReferences() async throws -> [String] { stored.keys.sorted() }
}

final class CliProxySyncTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_757_000_000)
    private var clock: Clock!
    private var directory: URL!
    private var world: World!
    private var vault: Vault!
    private static let address = "https://proxy.example.test"

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("cliproxy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        clock = Clock(now)
        world = World()
        vault = Vault()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var presets: WidgetPresetStore {
        WidgetPresetStore(fileURL: directory.appendingPathComponent("widgets.json"))
    }

    /// A new one over the same files is a restart.
    private func app() -> UsageLimitsContainer {
        UsageLimitsContainer(
            directory: directory, credentials: vault, transport: world, presets: presets,
            now: { [clock] in clock!.now })
    }

    private func connected(_ files: [ServerFile] = [.one]) async throws -> UsageLimitsContainer {
        await world.set(files: files)
        let app = app()
        let result = try await app.cliProxy.connect(address: Self.address, key: cliProxyTestKey)
        XCTAssertEqual(result, .answered(.complete))
        return app
    }

    private func ids(_ app: UsageLimitsContainer) async -> [String] { await app.usage().map(\.account.id) }

    private func register() throws -> Data {
        try Data(contentsOf: directory.appendingPathComponent(AccountRepository.fileName))
    }

    private func signIn(_ app: UsageLimitsContainer) async throws -> ProviderAccount {
        try await app.completeLoopbackLogin(
            code: "code-one", challenge: try await app.beginLoopbackLogin(provider: .claude))
    }

    private func claude(
        _ id: String, external: String, reference: String, attributes: [String: String] = [:]
    ) -> ProviderAccount {
        ProviderAccount(
            id: id, provider: .claude, externalAccountID: external, email: nil, displayName: nil, plan: nil,
            credentialReference: reference, createdAt: now, lastSuccessfulSync: nil, attributes: attributes)
    }

    private func addDirect(_ app: UsageLimitsContainer, attributes: [String: String] = [:]) async throws {
        try await vault.save(OAuthCredentials(accessToken: "direct-access"), reference: "claude:uuid-one")
        try await app.add(claude("claude:uuid-one", external: "uuid-one", reference: "claude:uuid-one", attributes: attributes))
    }

    // MARK: What the list decides

    func testAnAccountIsHiddenAndComesBackWithItsHistoryAndPin() async throws {
        let app = try await connected()
        let first = await app.usage()
        let account = try XCTUnwrap(first.first?.account)
        XCTAssertEqual(first.count, 1)
        XCTAssertTrue(account.isCliProxy)
        XCTAssertEqual(first.first?.snapshot?.windows.map(\.usedPercent), [21, 63])
        XCTAssertEqual(account.credentialReference, "cliproxy:none")
        XCTAssertEqual(Set(account.attributes.keys), ["source", "cliproxyCredentials", "stableId", "workspace"])
        let history = try await app.repository.history(accountID: account.id)
        XCTAssertFalse(history.isEmpty)
        try await app.save(settings: AppSettings(statusIconsEnabled: true, pinnedAccountKeys: [account.pinKey]))

        for gone in [[ServerFile.one.with { $0.disabled = true }], []] {
            await world.set(files: gone)
            let refreshed = try await app.refresh()
            XCTAssertEqual(refreshed, [])
            let published = GlanceSnapshotCodec.read(fromDirectory: directory)
            XCTAssertEqual(published.accounts, [])
            XCTAssertEqual(published.pinnedAccountIDs, [])
            let hidden = try await app.pinKeys().hidden
            XCTAssertEqual(hidden, [account.pinKey])
            let settings = await app.settings()
            XCTAssertEqual(settings.pinnedAccountKeys, [account.pinKey])
        }

        await world.set(files: [.one])
        let back = try await app.refresh()
        XCTAssertEqual(back.map(\.account.id), [account.id])
        XCTAssertEqual(back.first?.account.pinKey, account.pinKey)
        let kept = try await app.repository.history(accountID: account.id)
        XCTAssertEqual(kept, history)
        XCTAssertEqual(GlanceSnapshotCodec.read(fromDirectory: directory).pinnedAccountIDs, [account.id])
    }

    func testNoFailedListChangesAnAccount() async throws {
        let failures: [(status: Int?, body: String, outcome: CliProxyOutcome)] = [
            (401, "", .keyRejected), (403, #"{"error":"IP banned"}"#, .banned),
            (403, #"{"error":"remote management disabled"}"#, .remoteDisabled), (403, "", .blocked),
            (404, "", .notFound), (302, "", .redirected), (500, "", .serverError), (nil, "", .unreachable),
            (200, "<html>", .invalidResponse),
        ]
        let app = try await connected()
        let before = try register()
        for failure in failures {
            let name = failure.outcome.rawValue
            await world.set(status: 200)
            _ = try await app.cliProxy.test()
            await world.set(status: failure.status, body: failure.body)
            let calls = await world.calls.count
            let lists = await world.lists
            _ = try await app.refresh()

            XCTAssertEqual(try register(), before, name)
            let state = await app.cliProxy.state()
            XCTAssertEqual(state.outcome, failure.outcome, name)
            XCTAssertEqual(state.checkedAt, now, name)
            let callsAfter = await world.calls.count
            let listsAfter = await world.lists
            XCTAssertEqual(callsAfter, calls, name)
            XCTAssertEqual(listsAfter, lists + 1, name)
        }
    }

    /// Break the `failure` that `pass` returns: nothing is reported. Break `origin == .user` in
    /// `refreshWithReport`: an automatic refresh and one after a sign-in report it too.
    func testOnlyARefreshTheUserAskedForReportsAFailedServer() async throws {
        let failures: [(status: Int?, body: String, message: CliProxyMessage)] = [
            (401, "", .keyRejected), (403, #"{"error":"IP banned"}"#, .banned),
            (403, #"{"error":"remote management disabled"}"#, .remoteDisabled), (403, "", .blocked),
            (404, "", .notFound), (302, "", .redirected), (500, "", .serverError), (nil, "", .unreachable),
            (200, "<html>", .invalidResponse),
        ]
        let app = try await connected()
        func reported(_ origin: RefreshOrigin = .user) async throws -> String? {
            try await app.refreshWithReport(for: origin).serverFailure
        }
        let good = try await reported()
        XCTAssertNil(good)
        for failure in failures {
            let name = failure.message.rawValue
            await world.set(status: 200)
            _ = try await app.cliProxy.test()
            await world.set(status: failure.status, body: failure.body)
            for origin in [RefreshOrigin.automatic, .signIn] {
                let silent = try await reported(origin)
                XCTAssertNil(silent, "\(name), \(origin)")
            }
            // After a rejected key or a ban this one sends nothing and still has to say why.
            let manual = try await reported()
            XCTAssertEqual(manual, failure.message.text, name)
        }

        await world.set(status: 200)
        _ = try await app.cliProxy.test()
        await world.set(hasMore: true)
        let incomplete = try await reported()
        XCTAssertNil(incomplete, "the accounts were read")

        try await vault.delete(reference: "cliproxy-management-key")
        let silent = try await reported(.automatic)
        XCTAssertNil(silent)
        let lost = try await reported()
        XCTAssertEqual(lost, "The stored key could not be read. Enter it again.")

        try await app.cliProxy.removeServer()
        let none = try await reported()
        XCTAssertNil(none, "no server")
    }

    /// Break `signedIn` in `AccountRepository.merge`: the account still asks for the sign-in the
    /// server has by now.
    func testAnAccountRepairedOnTheServerAsksForNoSignInAfterAnotherFailure() async throws {
        let app = try await connected()
        let known = await app.usage()
        let account = try XCTUnwrap(known.first?.account)
        try await app.save(settings: AppSettings(statusIconsEnabled: true, pinnedAccountKeys: [account.pinKey]))
        await world.set(files: [ServerFile.one.with { $0.needsSignIn = true }])
        _ = try await app.refresh()
        let said = try await deliver(app)
        XCTAssertEqual(said.map(\.line), ["a***@example.test needs a new sign-in in CLIProxyAPI"])

        await world.set(files: [.one])
        for status in [429, 500] {
            await world.set(usageStatus: status)
            let usage = try await app.refresh()
            let snapshot = try XCTUnwrap(usage.first?.snapshot)
            XCTAssertEqual(snapshot.connectionStatus, .unknown, "\(status)")
            XCTAssertNotEqual(snapshot.errorMessage, CliProxyMessage.signInRequired.text, "\(status)")
            let again = try await deliver(app)
            XCTAssertEqual(again, [], "\(status)")
            XCTAssertEqual(pinnedText(), "Error", "\(status)")
        }
    }

    /// Break `signedIn` in `AccountRepository.merge`: the hint stays as long as the pause. Drop
    /// `unconfirmed` from the stored state in `reconcile`: it stays after the pause of the next pass
    /// too.
    func testARepairedSignInEndsItsHintDuringARateLimitPause() async throws {
        let original = ServerFile.one.with { $0.revision = "2026-01-01T10:00:00Z" }
        let app = try await connected([original])
        await world.set(usageStatus: 429)
        let limited = try await app.refresh()
        let deadline = try XCTUnwrap(limited.first?.automaticSyncNotBefore)
        await world.set(files: [original.with { $0.needsSignIn = true }])
        clock.advance(minutes: 1)
        let needed = try await app.refresh(automatic: true)
        let before = try XCTUnwrap(needed.first?.snapshot)
        XCTAssertEqual(before.connectionStatus, .reconnectRequired)
        XCTAssertEqual(before.errorMessage, CliProxyMessage.signInRequired.text)

        // Written again, but nobody can say yet whose sign-in it is.
        let repaired = original.with { $0.revision = "2026-01-02T10:00:00Z" }
        await world.set(files: [repaired])
        await world.fail(profiles: ["one.json"])
        clock.advance(minutes: 1)
        let doubtful = try await app.refresh(automatic: true)
        XCTAssertEqual(doubtful.first?.snapshot?.connectionStatus, .reconnectRequired)
        let marked = await app.cliProxy.state().accounts.map(\.status)
        XCTAssertEqual(marked, [.needsSignIn])
        let attempt = clock.now

        await world.fail(profiles: [])
        clock.advance(minutes: 1)
        let calls = await world.calls.count
        let after = try await app.refresh(automatic: true)
        let sent = await world.calls.dropFirst(calls)
        XCTAssertEqual(Array(sent), ["one.json " + ProviderEndpoints.Claude.profileURL], "no usage is read")
        let snapshot = try XCTUnwrap(after.first?.snapshot)
        XCTAssertEqual(snapshot.connectionStatus, .unknown)
        XCTAssertEqual(snapshot.errorMessage, CliProxyMessage.relayFailed.text, "another failure stays")
        XCTAssertEqual(snapshot.windows, before.windows)
        XCTAssertEqual(snapshot.fetchedAt, before.fetchedAt)
        XCTAssertEqual(snapshot.lastAttemptAt, attempt)
        XCTAssertEqual(after.first?.automaticSyncNotBefore, deadline)

        // The same without a failure in between: the sentence goes too.
        await world.set(files: [repaired.with { $0.needsSignIn = true }])
        _ = try await app.refresh(automatic: true)
        await world.set(files: [repaired])
        let clean = try await app.refresh(automatic: true)
        XCTAssertEqual(clean.first?.snapshot?.connectionStatus, .unknown)
        XCTAssertNil(clean.first?.snapshot?.errorMessage)
        let statuses = await app.cliProxy.state().accounts.map(\.status)
        XCTAssertEqual(statuses, [.synced])
    }

    /// Drop `unresolved` from `uncertain` in `reconcile`: the hint and the mark in Settings go although
    /// nobody could say whose file it is.
    func testAnUnresolvedFileTakesNoSignInHintBack() async throws {
        // Such a file is not asked who it is, so nothing is remembered.
        let app = try await connected([ServerFile.one.with { $0.needsSignIn = true }])
        let needed = await app.usage()
        XCTAssertEqual(needed.first?.snapshot?.connectionStatus, .reconnectRequired)
        func statuses() async -> [CliProxyAccountEntry.Status] { await app.cliProxy.state().accounts.map(\.status) }

        await world.set(files: [.one])
        await world.fail(profiles: ["one.json"])
        await world.fail(usages: ["one.json"])
        let calls = await world.calls.count
        let unresolved = try await app.refresh()
        let sent = await world.calls.dropFirst(calls)
        XCTAssertEqual(
            Array(sent), [ProviderEndpoints.Claude.profileURL, ProviderEndpoints.Claude.usageURL].map { "one.json " + $0 })
        XCTAssertEqual(unresolved.map(\.account.id), needed.map(\.account.id))
        XCTAssertEqual(unresolved.first?.snapshot?.connectionStatus, .reconnectRequired)
        let marked = await statuses()
        XCTAssertEqual(marked, [.needsSignIn])

        // A reading decides as always, and the pass that identifies the file ends the mark.
        await world.fail(usages: [])
        let read = try await app.refresh()
        XCTAssertEqual(read.first?.snapshot?.status, .ok)
        XCTAssertNotEqual(read.first?.snapshot?.connectionStatus, .reconnectRequired)
        await world.fail(profiles: [])
        _ = try await app.refresh()
        let repaired = await statuses()
        XCTAssertEqual(repaired, [.synced])
    }

    /// Break `signedIn` in `AccountRepository.merge`: the account comes back with the old hint.
    func testAnAccountRepairedWhileItWasHiddenAsksForNoSignIn() async throws {
        let app = try await connected()
        await world.set(files: [ServerFile.one.with { $0.needsSignIn = true }])
        let needed = try await app.refresh()
        XCTAssertEqual(needed.first?.snapshot?.connectionStatus, .reconnectRequired)
        await world.set(files: [])
        let hidden = try await app.refresh()
        XCTAssertEqual(hidden.count, 0)

        await world.set(files: [.one])
        await world.fail(usages: ["one.json"])
        let back = try await app.refresh()
        XCTAssertEqual(back.map(\.account.id), needed.map(\.account.id))
        XCTAssertEqual(back.first?.snapshot?.connectionStatus, .unknown)
    }

    /// Take the hidden rows out of `unsettled` in `reconcile`: Settings says synced, while the account
    /// still asks for the sign-in.
    func testANeededSignInIsRememberedWhileTheAccountIsHidden() async throws {
        let needy = ServerFile.one.with { $0.needsSignIn = true }
        let app = try await connected([needy])
        func statuses() async -> [CliProxyAccountEntry.Status] { await app.cliProxy.state().accounts.map(\.status) }
        await world.set(files: [needy.with { $0.disabled = true }])
        let none = try await app.refresh()
        XCTAssertEqual(none.count, 0)
        let hidden = await statuses()
        XCTAssertEqual(hidden, [.hidden])

        await world.set(files: [.one])
        await world.fail(profiles: ["one.json"])
        await world.fail(usages: ["one.json"])
        let back = try await app.refresh()
        XCTAssertEqual(back.map { $0.snapshot?.connectionStatus }, [.reconnectRequired])
        let marked = await statuses()
        XCTAssertEqual(marked, [.needsSignIn])

        await world.fail(profiles: [])
        _ = try await app.refresh()
        let identified = await statuses()
        XCTAssertEqual(identified, [.synced])
    }

    func testARefreshAfterASignInReadsAccountsInARateLimitPause() async throws {
        let app = try await connected()
        await world.set(usageStatus: 429)
        _ = try await app.refresh()
        await world.set(usageStatus: 200)
        let paused = try await app.refreshWithReport(for: .automatic).usage
        XCTAssertEqual(paused.first?.snapshot?.status, .failed)
        let read = try await app.refreshWithReport(for: .signIn).usage
        XCTAssertEqual(read.first?.snapshot?.status, .ok)
    }

    private func pinnedText() -> String? {
        let pinned = PinnedAccountsCapture.capture(
            snapshot: GlanceSnapshotCodec.read(fromDirectory: directory), at: now).accounts
        return PinnedAccountText.inlineRow(pinned, texts: EnglishPinnedAccountTexts())?.text
    }

    /// Break `withoutConnection` in `AccountRepository`: the user has just signed in, and a new
    /// alert says that the account needs to be reconnected.
    func testADirectSignInEndsTheNoticeAboutTheOneOnTheServer() async throws {
        let app = try await connected()
        let known = await app.usage()
        let account = try XCTUnwrap(known.first?.account)
        try await app.save(settings: AppSettings(statusIconsEnabled: true, pinnedAccountKeys: [account.pinKey]))
        await world.set(files: [ServerFile.one.with { $0.needsSignIn = true }])
        _ = try await app.refresh()
        let said = try await deliver(app)
        XCTAssertEqual(said.map(\.line), ["a***@example.test needs a new sign-in in CLIProxyAPI"])
        let needed = await app.usage()
        let before = try XCTUnwrap(needed.first?.snapshot)
        XCTAssertEqual(before.connectionStatus, .reconnectRequired)

        let hold = Hold()
        await world.hold(list: hold)
        try await SerialScheduling.run {
            let pass = Task { _ = try await app.refresh() }
            await SerialScheduling.settle()
            let direct = try await self.signIn(app)
            XCTAssertEqual(direct.id, account.id)
            let news = try await self.deliver(app)
            XCTAssertEqual(news, [])
            XCTAssertEqual(self.pinnedText(), "Error")
            let usage = await app.usage()
            let after = try XCTUnwrap(usage.first?.snapshot)
            XCTAssertEqual(after.connectionStatus, .unknown)
            XCTAssertNil(after.errorMessage)
            XCTAssertEqual(after.status, before.status)
            XCTAssertEqual(after.windows, before.windows)
            XCTAssertEqual(after.fetchedAt, before.fetchedAt)
            XCTAssertEqual(after.lastAttemptAt, before.lastAttemptAt)
            await hold.open()
            try await pass.value
        }
        let still = try await deliver(app)
        XCTAssertEqual(still, [])

        await world.set(directUsageStatus: 401)
        _ = try await app.refresh()
        let expired = try await deliver(app)
        XCTAssertEqual(expired.map(\.line), ["a***@example.test needs to be reconnected"])
        XCTAssertEqual(pinnedText(), "Sign-in expired")
    }

    /// Clear only from synced to direct in `Stored.resave`: after the 429 the app asks for a new
    /// sign-in on the server, where nothing is wrong.
    func testARestoredAccountTheServerTakesOverAsksForNoSignIn() async throws {
        let app = app()
        let archive = try BackupArchive(
            accounts: [claude("x", external: "uuid-one", reference: "x")], credits: [], settings: AppSettings(),
            layouts: [])
        try await app.restoreBackup(archive, presets: presets)
        let stored = await app.usage()
        let restored = try XCTUnwrap(stored.first?.account)
        try await app.save(settings: AppSettings(statusIconsEnabled: true, pinnedAccountKeys: [restored.pinKey]))
        _ = try await app.refresh()
        let said = try await deliver(app)
        XCTAssertEqual(said.map(\.line), ["uuid-one needs to be reconnected"])
        XCTAssertEqual(pinnedText(), "Sign-in expired")

        await world.set(files: [.one])
        await world.set(usageStatus: 429)
        let result = try await app.cliProxy.connect(address: Self.address, key: cliProxyTestKey)
        XCTAssertEqual(result, .answered(.complete))
        let usage = await app.usage()
        XCTAssertEqual(usage.map(\.account.id), [restored.id])
        XCTAssertEqual(usage.first?.account.isCliProxy, true)
        XCTAssertEqual(usage.first?.snapshot?.errorMessage, StoredMessage.rateLimitedPauseMessage)
        XCTAssertEqual(usage.first?.snapshot?.connectionStatus, .unknown)
        let news = try await deliver(app)
        XCTAssertEqual(news, [])
        XCTAssertEqual(pinnedText(), "Error")

        // One that is really needed there is still announced.
        await world.set(files: [ServerFile.one.with { $0.needsSignIn = true }])
        _ = try await app.refresh()
        let needed = try await deliver(app)
        XCTAssertEqual(needed.map(\.line), ["uuid-one needs a new sign-in in CLIProxyAPI"])
    }

    /// Break `changesSides` in `AccountRepository`: always true, the rows that stay lose their
    /// connection too; for one direction only, the other one keeps it.
    ///
    /// Break the comparison with `synced` in `apply`: the late reading asks for a sign-in again.
    func testOnlyAChangeOfSidesClearsTheConnection() async throws {
        let app = app()
        for (wasSynced, isSynced) in [(true, false), (false, true), (true, true), (false, false)] {
            for isMerged in [true, false] {
                let name = "synced \(wasSynced) to \(isSynced), merged \(isMerged)"
                func row(synced: Bool, email: String) -> ProviderAccount {
                    ProviderAccount(
                        id: name, provider: .claude, externalAccountID: "one", email: email, displayName: nil,
                        plan: nil, credentialReference: "one", createdAt: now, lastSuccessfulSync: nil,
                        attributes: synced ? ["source": "cliproxy"] : [:])
                }
                let message = wasSynced ? CliProxyMessage.signInRequired.text : NotificationEvaluator.signInExpiredMessage
                try await app.repository.upsert(row(synced: wasSynced, email: "ada@example.test"))
                try await app.repository.record(.failure(accountID: name, message: message), at: now)
                let new = row(synced: isSynced, email: "new@example.test")
                if isMerged { try await app.repository.merge([new]) } else { try await app.repository.upsert(new) }

                let usage = await app.usage().first { $0.account.id == name }
                XCTAssertEqual(usage?.account.email, "new@example.test", name)
                let isCleared = wasSynced != isSynced
                XCTAssertEqual(usage?.snapshot?.connectionStatus, isCleared ? .unknown : .reconnectRequired, name)
                XCTAssertEqual(usage?.snapshot?.errorMessage, isCleared ? nil : message, name)

                guard isSynced, !wasSynced else { continue }
                // A direct reading that was under way when the row changed.
                await RepositorySink(repository: app.repository).record(
                    .failure(accountID: name, message: message), at: now, accountCreatedAt: now,
                    accountInstanceID: usage?.account.instanceID)
                let late = await app.usage().first { $0.account.id == name }
                XCTAssertEqual(late, usage, name)
            }
        }
    }

    func testAnAccountThatNeedsASignInOnTheServerStaysAndIsNotAskedFor() async throws {
        let app = try await connected()
        await world.set(files: [ServerFile.one.with { $0.needsSignIn = true }])
        let calls = await world.calls.count
        let usage = try await app.refresh()
        XCTAssertEqual(usage.first?.snapshot?.errorMessage, CliProxyMessage.signInRequired.text)
        XCTAssertEqual(usage.first?.snapshot?.connectionStatus, .reconnectRequired)
        XCTAssertEqual(usage.first?.snapshot?.windows.count, 2)
        let after = await world.calls.count
        XCTAssertEqual(after, calls)
        let state = await app.cliProxy.state()
        XCTAssertEqual(state.accounts.map(\.status), [.needsSignIn])
        XCTAssertEqual(state.accounts.map(\.maskedEmail), ["a***@example.test"])
        XCTAssertEqual(state.unsupported, [CliProxyUnsupportedType(type: "gemini", count: 1)])

        // Hidden and back, the same notice is not news.
        let said = try await deliver(app)
        XCTAssertEqual(said.map(\.line), ["a***@example.test needs a new sign-in in CLIProxyAPI"])
        await world.set(files: [])
        _ = try await app.refresh()
        let whileHidden = try await deliver(app)
        XCTAssertEqual(whileHidden, [])
        await world.set(files: [ServerFile.one.with { $0.needsSignIn = true }])
        _ = try await app.refresh()
        let again = try await deliver(app)
        XCTAssertEqual(again, [])
    }

    private actor Posts {
        var events: [NotificationEvaluator.Event] = []
        func add(_ new: [NotificationEvaluator.Event]) { events += new }
    }

    private func deliver(_ app: UsageLimitsContainer) async throws -> [NotificationEvaluator.Event] {
        let posts = Posts()
        try await app.deliverNotifications { events in
            await posts.add(events)
            return []
        }
        return await posts.events
    }

    /// What a delivery took back, one entry for each time it was asked to.
    private actor Withdrawals {
        private(set) var ids: [Set<String>] = []
        func add(_ new: Set<String>) { ids.append(new) }
    }

    /// Break `await withdraw(hidden)` in `claimNotifications`: nothing is handed out.
    func testTheNotificationsOfHiddenAccountsAreTakenBackAlsoInQuietHours() async throws {
        let app = try await connected([.one, .two])
        let accounts = await app.usage().map(\.account)
        let hidden = try XCTUnwrap(accounts.first { $0.email == "ada@example.test" })
        let withdrawals = Withdrawals()
        func deliver() async throws {
            try await app.deliverNotifications(post: { _ in [] }, withdraw: { await withdrawals.add($0) })
        }
        try await deliver()
        let before = await withdrawals.ids
        XCTAssertEqual(before, [], "nothing is hidden")

        await world.set(files: [.two])
        _ = try await app.refresh()
        try await deliver()
        let after = await withdrawals.ids
        XCTAssertEqual(after, [[hidden.id]])

        var settings = AppSettings()
        settings.notifications.alertPolicy.quietHoursEnabled = true
        settings.notifications.alertPolicy.quietStartMinute = 0
        settings.notifications.alertPolicy.quietEndMinute = 24 * 60 - 1
        try await app.save(settings: settings)
        try await deliver()
        let quiet = await withdrawals.ids
        XCTAssertEqual(quiet, [[hidden.id], [hidden.id]])
    }

    /// What Notification Center shows, by account.
    private actor Shade {
        private(set) var shown: Set<String> = []
        func post(_ events: [NotificationEvaluator.Event]) { shown.formUnion(events.map(\.accountId)) }
        func withdraw(_ ids: Set<String>) { shown.subtract(ids) }
    }

    /// Break `withdrawLater` in `forgetRow`: the line of the removed account stays.
    func testRemovingASyncedAccountTakesItsNotificationsBack() async throws {
        try await removeWhilePosting { app, id in try await app.remove(id: id) }
    }

    /// Break `withdrawLater` in `forgetServer`: the line of its account stays.
    func testRemovingTheServerTakesTheNotificationsOfItsAccountsBack() async throws {
        try await removeWhilePosting { app, _ in try await app.cliProxy.removeServer() }
    }

    /// Keep the ids only in memory instead of in the ledger: nothing is withdrawn after the restart.
    /// Clear them before `withdraw` in `claimNotifications`: they are gone while it runs.
    func testAWithdrawalOutlivesTheEndOfTheApp() async throws {
        let directory = try XCTUnwrap(self.directory)
        let withdrawals = Withdrawals()
        let remembered = Withdrawals()
        func deliver(_ app: UsageLimitsContainer) async throws {
            try await app.deliverNotifications(post: { _ in [] }, withdraw: {
                await withdrawals.add($0)
                await remembered.add(await NotificationLedger(directory: directory).withdrawals)
            })
        }
        for isServer in [false, true] {
            let app = try await connected()
            let known = await ids(app)
            let id = try XCTUnwrap(known.first)
            let before = await withdrawals.ids
            if isServer { try await app.cliProxy.removeServer() } else { try await app.remove(id: id) }

            try await deliver(self.app())
            let expected = before + [[id]]
            let taken = await withdrawals.ids
            XCTAssertEqual(taken, expected)
            let during = await remembered.ids
            XCTAssertEqual(during, expected)
            try await deliver(self.app())
            let once = await withdrawals.ids
            XCTAssertEqual(once, expected)
            if !isServer { try await app.cliProxy.removeServer() }
        }
    }

    /// Break the change in memory in `withdrawLater`: nothing is withdrawn.
    func testARemovalWithoutAWritableLedgerStillWithdraws() async throws {
        let app = try await connected()
        let known = await ids(app)
        let id = try XCTUnwrap(known.first)
        _ = try await deliver(app)
        let unblock = try block(directory.appendingPathComponent("notifications.json"))
        try await app.remove(id: id)
        let left = await ids(app)
        XCTAssertEqual(left, [])
        try unblock()
        let withdrawals = Withdrawals()
        try await app.deliverNotifications(post: { _ in [] }, withdraw: { await withdrawals.add($0) })
        let taken = await withdrawals.ids
        XCTAssertEqual(taken, [[id]])
    }

    /// Withdraw `remembered` as it is in `claimNotifications`: the account that is back loses its own.
    func testAnAccountThatIsBackUnderItsIDKeepsItsNotifications() async throws {
        let app = try await connected()
        let known = await ids(app)
        let id = try XCTUnwrap(known.first)
        try await app.remove(id: id)
        try await app.repository.upsert(claude(id, external: "uuid-one", reference: "x"))
        let withdrawals = Withdrawals()
        for _ in 1...2 {
            try await app.deliverNotifications(post: { _ in [] }, withdraw: { await withdrawals.add($0) })
        }
        let taken = await withdrawals.ids
        XCTAssertEqual(taken, [])
        let left = await NotificationLedger(directory: directory).withdrawals
        XCTAssertEqual(left, [])
    }

    /// The removal overtakes a delivery that is posting, and the next one falls into quiet hours.
    /// Withdraw at the removal instead of in the next delivery: the late post puts the line back.
    private func removeWhilePosting(
        _ remove: @escaping @Sendable (UsageLimitsContainer, String) async throws -> Void
    ) async throws {
        let app = try await connected([ServerFile.two.with { $0.needsSignIn = true }])
        let synced = await ids(app)
        let id = try XCTUnwrap(synced.first)
        // Without a stored sign-in, so it has a line of its own.
        try await app.add(claude("direct", external: "uuid-one", reference: "missing"))
        _ = try await app.refresh()

        let shade = Shade()
        let hold = Hold()
        try await SerialScheduling.run {
            let posting = Task {
                try await app.deliverNotifications(
                    post: { events in
                        await hold.wait()
                        await shade.post(events)
                        return []
                    },
                    withdraw: { await shade.withdraw($0) })
            }
            await SerialScheduling.settle()
            try await remove(app, id)
            let next = Task {
                try await app.deliverNotifications(
                    post: { events in
                        await shade.post(events)
                        return []
                    },
                    withdraw: { await shade.withdraw($0) })
            }
            var settings = await app.settings()
            settings.notifications.alertPolicy.quietHoursEnabled = true
            settings.notifications.alertPolicy.quietStartMinute = 0
            settings.notifications.alertPolicy.quietEndMinute = 24 * 60 - 1
            try await app.save(settings: settings)
            await SerialScheduling.settle()
            let early = await shade.shown
            XCTAssertEqual(early, [])
            await hold.open()
            try await posting.value
            try await next.value
        }
        let left = await shade.shown
        XCTAssertEqual(left, ["direct"])
    }

    /// Break `pinKeys` by reading `usage()` first and `allUsage()` for the hidden ones after it: for
    /// one of the turns the account is in neither, and its pin is gone.
    func testAPinSurvivesAnAccountThatComesBackWhilePinning() async throws {
        let app = app()
        let shown = claude("back", external: "cliproxy:one", reference: "cliproxy:none", attributes: ["source": "cliproxy"])
        try await app.repository.upsert(shown)
        try await app.repository.upsert(claude("other", external: "uuid-two", reference: "x"))
        let accounts = await app.usage().map(\.account)
        let back = try XCTUnwrap(accounts.first { $0.id == "back" })
        let other = try XCTUnwrap(accounts.first { $0.id == "other" })
        try await SerialScheduling.run {
            for turns in 0..<30 {
                try await app.repository.merge([back.hiddenByCliProxy()])
                let pinning = Task { try await app.pins(adding: other.pinKey, to: [back.pinKey]) }
                let returning = Task {
                    for _ in 0..<turns { await Task.yield() }
                    try await app.repository.merge([back])
                }
                let pins = try await pinning.value
                try await returning.value
                XCTAssertEqual(pins, [back.pinKey, other.pinKey], "after \(turns) turns")
            }
        }
    }

    // MARK: The key

    /// Break the comparison with the stored key in `connect`: the automatic pass sends it again.
    func testTheStoredKeyTypedAgainIsATest() async throws {
        let app = try await connected()
        await world.set(status: 401)
        let result = try await app.cliProxy.connect(address: Self.address, key: cliProxyTestKey)
        XCTAssertEqual(result, .answered(.keyRejected))
        let lists = await world.lists
        _ = try await app.refresh(automatic: true)
        let after = await world.lists
        XCTAssertEqual(after, lists)
        let state = await app.cliProxy.state()
        XCTAssertEqual(state.outcome, .keyRejected)
        XCTAssertTrue(state.held)
    }

    /// Break the last `catch` around the load in `save`: the rollback deletes the stored key.
    func testAKeyThatCannotBeReadNowIsNotReplaced() async throws {
        struct Locked: Error {}
        let app = try await connected()
        let file = app.cliProxySync.store.fileURL
        let state = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        await vault.fail(loads: Locked())
        let locked = try await app.cliProxy.connect(address: Self.address, key: "another-key")
        XCTAssertEqual(locked, .storageFailed)
        await vault.fail(loads: nil)
        let kept = try await vault.load(reference: "cliproxy-management-key")
        XCTAssertEqual(kept?.accessToken, cliProxyTestKey)

        // One that can never be read is replaced.
        try FileManager.default.removeItem(at: file)
        try state.write(to: file)
        await vault.fail(loads: CredentialStoreError.decodingFailed)
        let replaced = try await app.cliProxy.connect(address: Self.address, key: "another-key")
        XCTAssertEqual(replaced, .answered(.complete))
        await vault.fail(loads: nil)
        let new = try await vault.load(reference: "cliproxy-management-key")
        XCTAssertEqual(new?.accessToken, "another-key")
    }

    /// Break `case .banned?` in `CliProxyGate.maySend`: a held pass sends. Break the repeated ban
    /// in `replaces`: the passes after the test send too early. Break `state.checkedAt = time` in
    /// `CliProxyStateStore.record`: the time stays.
    func testABanHoldsEveryPassForThirtyMinutesFromTheLastOne() async throws {
        for automatic in [true, false] {
            let name = automatic ? "automatic" : "manual"
            let app = try await connected()
            func check() async -> Date? { await app.cliProxy.state().checkedAt }
            clock.advance(minutes: 1)
            await world.set(status: 403, body: #"{"error":"IP banned"}"#)
            _ = try await app.refresh(automatic: automatic)
            let banned = await check()
            XCTAssertEqual(banned, clock.now, name)

            clock.advance(minutes: 29.5)
            var lists = await world.lists
            _ = try await app.refresh(automatic: automatic)
            var after = await world.lists
            XCTAssertEqual(after, lists, name)
            let unchanged = await check()
            XCTAssertEqual(unchanged, banned, name)

            let outcome = try await app.cliProxy.test()
            XCTAssertEqual(outcome, .banned, name)
            let again = await check()
            XCTAssertEqual(again, clock.now, name)
            clock.advance(minutes: 29.5)
            lists = await world.lists
            _ = try await app.refresh(automatic: automatic)
            after = await world.lists
            XCTAssertEqual(after, lists, "\(name): counted from the first ban")

            clock.advance(minutes: 0.5)
            await world.set(status: 200)
            _ = try await app.refresh(automatic: automatic)
            after = await world.lists
            XCTAssertEqual(after, lists + 1, "\(name): the ban is over")
            let state = await app.cliProxy.state()
            XCTAssertEqual(state.outcome, .complete, name)
            XCTAssertEqual(state.checkedAt, clock.now, name)
            try await app.cliProxy.removeServer()
        }
    }

    /// Break `passes.acquire()` in `exclusively`: the second list request leaves while the first
    /// is held. Break `store.record` in the gate: the later passes send again.
    func testARejectedKeyIsSentOnceWhateverAsks() async throws {
        let app = try await connected()
        await world.set(status: 401)
        let before = await world.lists
        let hold = Hold()
        await world.hold(list: hold)
        try await SerialScheduling.run {
            let passes = (1...3).map { number in Task { _ = try await app.refresh(automatic: number == 1) } }
            await SerialScheduling.settle()
            let whileHeld = await self.world.lists
            XCTAssertEqual(whileHeld, before + 1)
            await hold.open()
            for pass in passes { try await pass.value }
        }
        _ = try await app.refresh()
        let restarted = self.app()
        _ = try await restarted.refresh()
        _ = try await restarted.refresh(automatic: true)
        let after = await world.lists
        XCTAssertEqual(after, before + 1)
        let held = await restarted.cliProxy.state().held
        XCTAssertTrue(held)

        await world.set(status: 200)
        let outcome = try await restarted.cliProxy.test()
        XCTAssertEqual(outcome, .complete)
    }

    func testAKeyIsStoredOnlyAfterTheServerAcceptedIt() async throws {
        let app = try await connected()
        let known = await app.cliProxy.state()
        await world.set(status: 401)
        let rejected = try await app.cliProxy.connect(address: Self.address, key: "another-key")
        XCTAssertEqual(rejected, .answered(.keyRejected))
        let lists = await world.lists
        let missing = try await app.cliProxy.connect(address: "https://other.example.test", key: " ")
        XCTAssertEqual(missing, .keyMissing)
        let invalid = try await app.cliProxy.connect(address: "http://proxy.example.test", key: "another-key")
        XCTAssertEqual(invalid, .invalidAddress(.insecure))
        let listsAfter = await world.lists
        XCTAssertEqual(listsAfter, lists)

        let stored = try await vault.load(reference: "cliproxy-management-key")
        XCTAssertEqual(stored?.accessToken, cliProxyTestKey)
        let state = await app.cliProxy.state()
        XCTAssertEqual(state, known)

        await world.set(status: 200)
        await vault.refuseSaves()
        let unstored = try await app.cliProxy.connect(address: Self.address, key: "another-key")
        XCTAssertEqual(unstored, .storageFailed)
        let kept = await app.cliProxy.state()
        XCTAssertEqual(kept, known)
    }

    func testNoFileAndNoTextHoldsTheKey() async throws {
        let app = try await connected()
        await world.set(status: 401, body: cliProxyTestKey)
        _ = try await app.refresh()
        var texts = [String(reflecting: await app.cliProxy.state())]
        texts += await app.usage().compactMap { $0.snapshot?.errorMessage }
        let files = try XCTUnwrap(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil))
        var names: [String] = []
        while let file = files.nextObject() as? URL {
            guard let data = try? Data(contentsOf: file) else { continue }
            names.append(file.lastPathComponent)
            texts.append(String(decoding: data, as: UTF8.self))
        }
        XCTAssertTrue(names.contains(CliProxyStateStore.fileName))
        XCTAssertTrue(names.contains(AccountRepository.fileName))
        for text in texts { XCTAssertFalse(text.contains(cliProxyTestKey), text) }
    }

    func testTheInstallCheckKeepsTheKeyOfAServerWithoutAccounts() async throws {
        _ = try await connected([])
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(AccountRepository.fileName).path))
        try FileManager.default.removeItem(at: directory.appendingPathComponent("install-marker"))
        try await app().prepareForUse()
        let kept = try await vault.allReferences()
        XCTAssertEqual(kept, ["cliproxy-management-key"])

        try await app().purgeCredentialsFromPreviousInstall()
        let left = try await vault.allReferences()
        XCTAssertEqual(left, [])
    }

    // MARK: Order

    /// The list answer belongs to a server that was replaced meanwhile, and would hide the account.
    /// Break the generation comparison in `CliProxyStateStore.record`: the outcome is stored. The
    /// ones in `identify` and `reconcile` cover for each other here, so breaking one of them changes
    /// nothing; without both the account is hidden.
    func testAnAnswerForAnOlderServerWritesNothing() async throws {
        let app = try await connected()
        let store = app.cliProxySync.store
        for address in [Self.address, "https://other.example.test"] {
            let old = try await store.document()
            var changed = try XCTUnwrap(old)
            changed.address = address
            changed.generation = UUID().uuidString
            changed.outcome = nil
            changed.checkedAt = nil
            let server = changed
            let before = try register()
            await world.set(files: [])
            let hold = Hold()
            await world.hold(list: hold)
            try await SerialScheduling.run {
                let pass = Task { _ = try await app.refresh() }
                await SerialScheduling.settle()
                try await store.replace(with: server)
                await hold.open()
                try await pass.value
            }
            await world.hold()
            XCTAssertEqual(try register(), before, address)
            let state = await app.cliProxy.state()
            XCTAssertNil(state.outcome, address)
        }
    }

    /// Break the generation comparison in `CliProxySink.storeWaiting`: the reading is stored.
    func testAReadingForAnOlderServerIsNotStored() async throws {
        let hold = Hold()
        await world.hold(usage: hold)
        await world.set(files: [.one])
        let app = app()
        let store = app.cliProxySync.store
        try await SerialScheduling.run {
            let connect = Task { _ = try await app.cliProxy.connect(address: Self.address, key: cliProxyTestKey) }
            await SerialScheduling.settle()
            let current = try await store.document()
            var server = try XCTUnwrap(current)
            server.generation = UUID().uuidString
            try await store.replace(with: server)
            await hold.open()
            try await connect.value
        }
        let usage = await app.usage()
        XCTAssertEqual(usage.count, 1)
        XCTAssertNil(usage.first?.snapshot)
    }

    /// Break the sort in `reconcile`: the order is that of the file ids. Sort by the last success:
    /// the account that failed goes before the one that was read as long ago.
    func testTheAccountThatWaitedLongestIsReadFirst() async throws {
        func file(_ name: String) -> ServerFile {
            ServerFile(id: name + ".json", stableID: "uuid-" + name, email: name + "@example.test")
        }
        let app = try await connected([file("a"), file("b")])

        // Only the first is listed, and its reading fails.
        clock.advance(minutes: 10)
        await world.set(files: [file("a")])
        await world.set(hasMore: true)
        await world.fail(usages: ["a.json"])
        _ = try await app.refresh()

        clock.advance(minutes: 10)
        await world.set(files: [file("a"), file("b"), file("c")])
        await world.set(hasMore: false)
        await world.fail(usages: [])
        let before = await world.calls.count
        try await SerialScheduling.run { _ = try await app.refresh() }
        let usageCalls = await world.calls.dropFirst(before).filter { $0.hasSuffix(ProviderEndpoints.Claude.usageURL) }
        XCTAssertEqual(
            usageCalls.map { String($0.prefix(6)) }, ["c.json", "b.json", "a.json"],
            "never read, then the oldest attempt")
    }

    // MARK: Writing the readings

    private func files(_ count: Int) -> [ServerFile] {
        (0..<count).map { number in
            let name = String(format: "f%02d", number)
            return ServerFile(id: name + ".json", stableID: "uuid-" + name, email: name + "@example.test")
        }
    }

    /// How many accounts have a reading made at the current time of the clock.
    private func readNow(_ app: UsageLimitsContainer) async -> Int {
        await app.usage().filter { $0.snapshot?.lastAttemptAt == clock.now }.count
    }

    /// Break the group in `CliProxySink.record`, by storing after each reading: twelve writes.
    /// Store only at the end: nothing is stored while the last two are held.
    func testTheReadingsOfAPassAreWrittenInGroups() async throws {
        let app = try await connected(files(12))
        clock.advance(minutes: 10)
        let hold = Hold()
        await world.hold(usage: hold, of: ["f10.json", "f11.json"])
        let before = await app.repository.writes
        try await SerialScheduling.run {
            let pass = Task { _ = try await app.refresh() }
            await SerialScheduling.settle()
            let first = await app.repository.writes
            XCTAssertEqual(first, before + 1)
            let stored = await self.readNow(app)
            XCTAssertEqual(stored, 10)
            await hold.open()
            try await pass.value
        }
        let after = await app.repository.writes
        XCTAssertEqual(after, before + 2)
        let stored = await readNow(app)
        XCTAssertEqual(stored, 12)
    }

    /// Break either `storeWaiting` in `apply`: the four finished readings are lost, after a
    /// cancellation without the one in the `catch`, after a stop without the other one.
    func testAPassThatEndsEarlyStoresWhatItHasRead() async throws {
        for isCancelled in [true, false] {
            let name = isCancelled ? "cancelled" : "stopped by the server"
            await world.hold()
            await world.fail(usages: [])
            let app = try await connected(files(5))
            clock.advance(minutes: 10)
            let hold = Hold()
            await world.hold(usage: hold, of: ["f04.json"])
            let before = await app.repository.writes
            await SerialScheduling.run {
                let pass = Task { _ = try await app.refresh() }
                await SerialScheduling.settle()
                let waiting = await app.repository.writes
                XCTAssertEqual(waiting, before, name)
                if isCancelled {
                    pass.cancel()
                } else {
                    await self.world.fail(usages: ["f04.json"], status: 401)
                    await hold.open()
                }
                _ = await pass.result
            }
            let after = await app.repository.writes
            XCTAssertEqual(after, before + 1, name)
            let stored = await readNow(app)
            XCTAssertEqual(stored, 4, name)
        }
    }

    /// Break the generation comparison in `CliProxySink.storeWaiting`: the readings of the replaced
    /// server are stored. After a removal the missing rows keep them out as well.
    func testReadingsThatWaitAreDroppedWithTheirServer() async throws {
        for isRemoved in [false, true] {
            let name = isRemoved ? "removed" : "replaced"
            await world.hold()
            let app = try await connected(files(5))
            clock.advance(minutes: 10)
            let hold = Hold()
            await world.hold(usage: hold, of: ["f04.json"])
            let store = app.cliProxySync.store
            let before = try register()
            try await SerialScheduling.run {
                let pass = Task { _ = try await app.refresh() }
                await SerialScheduling.settle()
                if isRemoved {
                    try await app.cliProxy.removeServer()
                } else {
                    let current = try await store.document()
                    var server = try XCTUnwrap(current)
                    server.generation = UUID().uuidString
                    try await store.replace(with: server)
                    await hold.open()
                }
                try await pass.value
            }
            if isRemoved {
                let left = try await app.repository.allUsage()
                XCTAssertEqual(left, [], name)
            } else {
                XCTAssertEqual(try register(), before, name)
            }
        }
    }

    /// Break the loop in `AccountRepository.record(_:synced:)`, by returning at the first reading that
    /// does not apply: the last account has no reading.
    func testAReadingThatNoLongerAppliesLeavesTheOthersOfItsGroup() async throws {
        let app = app()
        let source = ["source": "cliproxy"]
        for id in ["gone", "replaced", "direct", "good"] {
            try await app.repository.upsert(claude(
                id, external: "cliproxy:" + id, reference: "cliproxy:none", attributes: id == "direct" ? [:] : source))
        }
        let accounts = await app.usage().map(\.account)
        func readings(_ ids: Set<String>) -> [SyncReading] {
            accounts.filter { ids.contains($0.id) }.map { account in
                SyncReading(
                    outcome: .success(accountID: account.id, result: UsageResult()), time: now,
                    accountCreatedAt: account.createdAt,
                    accountInstanceID: account.id == "replaced" ? "another" : account.instanceID)
            }
        }
        try await app.repository.remove(id: "gone")
        let before = await app.repository.writes
        try await app.repository.record(readings(["gone", "replaced", "direct"]), synced: true)
        let none = await app.repository.writes
        XCTAssertEqual(none, before, "nothing applies")

        // The one that applies is last.
        try await app.repository.record(readings(["gone", "replaced", "direct"]) + readings(["good"]), synced: true)
        let after = await app.repository.writes
        XCTAssertEqual(after, before + 1)
        let read = await app.usage().filter { $0.snapshot != nil }.map(\.account.id)
        XCTAssertEqual(read, ["good"])
    }

    /// Break `if !hasServer` in `refreshAfterSignIn`: with a server the page waits for it. Without
    /// the wait the page closes before the figures are there.
    func testAfterASignInOnlyAServerlessPageWaitsForTheFigures() async throws {
        for hasServer in [false, true] {
            let app = self.app()
            if hasServer { _ = try await app.cliProxy.connect(address: Self.address, key: cliProxyTestKey) }
            let hold = Hold()
            await SerialScheduling.run {
                let closed = Flag()
                let refreshed = Flag()
                let page = Task { @MainActor in
                    await app.refreshAfterSignIn(show: { _ in }, refresh: {
                        await hold.wait()
                        await refreshed.set()
                    })
                    closed.isSet = true
                }
                await SerialScheduling.settle()
                XCTAssertEqual(closed.isSet, hasServer)
                XCTAssertFalse(refreshed.isSet)
                await hold.open()
                await page.value
                await SerialScheduling.settle()
                XCTAssertTrue(refreshed.isSet, "the refresh goes on alone")
            }
        }
    }

    /// Break `show(usage)` in `refreshAfterSignIn`: the page closes without the new account.
    func testANewAccountIsShownWhileAnEarlierPassStillWaitsForTheServer() async throws {
        let app = try await connected([.two])
        let hold = Hold()
        await world.hold(list: hold)
        let shown = Readings()
        try await SerialScheduling.run {
            let pass = Task { try await app.refresh() }
            await SerialScheduling.settle()
            let account = try await self.signIn(app)
            let refreshed = Flag()
            await app.refreshAfterSignIn(show: { await shown.add($0) }, refresh: {
                _ = try? await app.refresh()
                await refreshed.set()
            })
            let lists = await shown.all
            XCTAssertEqual(lists.count, 1)
            XCTAssertEqual(lists.first?.contains { $0.account.id == account.id }, true)
            await hold.open()
            let ended = try await pass.value
            XCTAssertTrue(ended.contains { $0.account.id == account.id }, "the earlier pass does not take it away")
            await SerialScheduling.settle()
            XCTAssertTrue(refreshed.isSet)
        }
    }

    private actor Readings {
        private(set) var all: [[AccountUsage]] = []
        func add(_ usage: [AccountUsage]) { all.append(usage) }
    }

    /// Break `publishCurrent` in the task group of `refresh`: the widget file has no reading yet.
    /// Break `beforeServer?(usage)` there: the screen gets none.
    func testADirectAccountIsReadAndPublishedWhileTheServerHangs() async throws {
        let app = try await connected([.two])
        try await addDirect(app, attributes: ["workspace": "org-one"])
        let directory = try XCTUnwrap(self.directory)
        func published() -> Date? {
            GlanceSnapshotCodec.read(fromDirectory: directory).accounts.first { $0.id == "claude:uuid-one" }?.fetchedAt
        }
        XCTAssertNil(published())
        let hold = Hold()
        await world.hold(list: hold)
        let readings = Readings()
        try await SerialScheduling.run {
            let pass = Task { _ = try await app.refresh { await readings.add($0) } }
            await SerialScheduling.settle()
            XCTAssertEqual(published(), self.now)
            let shown = await readings.all
            XCTAssertEqual(shown.count, 1)
            let usage = shown.first?.first { $0.account.id == "claude:uuid-one" }
            XCTAssertEqual(usage?.snapshot?.windows.count, 2)
            await hold.open()
            try await pass.value
        }
        let after = await readings.all.count
        XCTAssertEqual(after, 1)
    }

    /// Break `guard isServerRunning` in `refresh`, or start it with true: without a server there is
    /// one too many.
    func testNothingIsPublishedTwiceWithoutAServerOrAfterItAnswered() async throws {
        let app = app()
        try await addDirect(app, attributes: ["workspace": "org-one"])
        let readings = Readings()
        // Held, the look for a server ends after everything else.
        let changes = app.cliProxySync.changes
        await changes.acquire()
        try await SerialScheduling.run {
            let pass = Task { _ = try await app.refresh { await readings.add($0) } }
            await SerialScheduling.settle()
            changes.release()
            try await pass.value
        }
        let alone = await readings.all.count
        XCTAssertEqual(alone, 0, "no server")

        await world.set(files: [.two])
        _ = try await app.cliProxy.connect(address: Self.address, key: cliProxyTestKey)
        let hold = Hold()
        await world.hold(direct: hold)
        try await SerialScheduling.run {
            let pass = Task { _ = try await app.refresh { await readings.add($0) } }
            await SerialScheduling.settle()
            await hold.open()
            try await pass.value
        }
        let answered = await readings.all.count
        XCTAssertEqual(answered, 0, "the server was first")
    }

    @MainActor private final class Flag {
        var isSet = false
        func set() { isSet = true }
    }

    /// Break `cancelRunning?()` in `removeServer`: `ended` is still false.
    func testRemovingTheServerEndsAHangingPassAndForgetsItsAccounts() async throws {
        let app = try await connected([.two])
        try await addDirect(app, attributes: ["workspace": "org-one"])
        let all = await app.usage().map(\.account)
        let synced = try XCTUnwrap(all.first(where: \.isCliProxy))
        var settings = AppSettings(pinnedAccountKeys: all.map(\.pinKey))
        settings.notifications.mutedAccountIDs = Set(all.map(\.id))
        settings.notifications.alertPolicy.accountOverrides = [synced.id: false]
        try await app.save(settings: settings)

        let hold = Hold()
        await world.hold(list: hold)
        try await SerialScheduling.run {
            let ended = Flag()
            let pass = Task { @MainActor in
                _ = try await app.refresh()
                ended.isSet = true
            }
            await SerialScheduling.settle()
            try await app.cliProxy.removeServer()
            await SerialScheduling.settle()
            XCTAssertTrue(ended.isSet)
            await hold.open()
            try await pass.value
        }

        let left = await ids(app)
        XCTAssertEqual(left, ["claude:uuid-one"])
        let hidden = try await app.pinKeys().hidden
        XCTAssertEqual(hidden, [])
        let references = try await vault.allReferences()
        XCTAssertEqual(references, ["claude:uuid-one"])
        let state = await app.cliProxy.state()
        XCTAssertEqual(state, CliProxyState())
        let kept = await app.settings()
        XCTAssertEqual(kept.pinnedAccountKeys, all.filter { !$0.isCliProxy }.map(\.pinKey))
        XCTAssertEqual(kept.notifications.mutedAccountIDs, ["claude:uuid-one"])
        XCTAssertEqual(kept.notifications.alertPolicy.accountOverrides, [:])
        let lists = await world.lists
        _ = try await app.refresh()
        let after = await world.lists
        XCTAssertEqual(after, lists)
    }

    /// The deletion of the key is held, so that the waiting pass starts before the removal is stored.
    ///
    /// Break the second `cancelRunning?()`, in `forgetServer`: with the key still there the waiting
    /// pass hangs, and the new connection behind it. Return the sentence of
    /// `.keyUnavailable` in `runAlone` without `failure`: with the key gone it is reported.
    func testAPassThatWaitedEndsWithTheRemovedServer() async throws {
        for isKeyGone in [false, true] {
            let name = isKeyGone ? "the key is gone" : "the key is still there"
            let app = try await connected()
            let deletion = Hold()
            await vault.hold(delete: deletion, deleted: isKeyGone)
            // One each, because a cancelled connection opens its hold.
            let first = Hold()
            let second = Hold()
            let before = await world.lists
            try await SerialScheduling.run {
                await self.world.hold(list: first)
                let running = Task { try await app.refreshWithReport(for: .automatic) }
                await SerialScheduling.settle()
                await self.world.hold(list: second)
                let ended = Flag()
                let waiting = Task { @MainActor in
                    let report = try await app.refreshWithReport()
                    ended.isSet = true
                    return report
                }
                await SerialScheduling.settle()
                let removal = Task { try await app.cliProxy.removeServer() }
                await SerialScheduling.settle()
                let sent = await self.world.lists
                XCTAssertEqual(sent, before + (isKeyGone ? 1 : 2), name)

                await deletion.open()
                try await removal.value
                await SerialScheduling.settle()
                XCTAssertTrue(ended.isSet, name)
                let after = await self.world.lists
                XCTAssertEqual(after, sent, name)

                await self.world.hold()
                let isBack = Flag()
                let connect = Task { @MainActor in
                    let result = try await app.cliProxy.connect(
                        address: "https://other.example.test", key: "another-key")
                    isBack.isSet = true
                    return result
                }
                await SerialScheduling.settle()
                XCTAssertTrue(isBack.isSet, name)

                await second.open()
                let report = try await waiting.value
                XCTAssertNil(report.serverFailure, name)
                _ = try await running.value
                let result = try await connect.value
                XCTAssertEqual(result, .answered(.complete), name)
            }
            try await app.cliProxy.removeServer()
        }
    }

    // MARK: Removing and signing in

    func testARemovedAccountStaysAwayUntilItIsRestored() async throws {
        let app = try await connected()
        let known = await ids(app)
        await vault.forgetLoads()
        try await app.remove(id: try XCTUnwrap(known.first))
        _ = try await app.refresh()
        let gone = await ids(app)
        XCTAssertEqual(gone, [])

        let restarted = self.app()
        _ = try await restarted.refresh()
        let stillGone = await ids(restarted)
        XCTAssertEqual(stillGone, [])
        let entries = await restarted.cliProxy.state().accounts
        XCTAssertEqual(entries.map(\.status), [.removed])

        try await restarted.cliProxy.restoreAccount(id: try XCTUnwrap(entries.first?.id))
        let back = await restarted.usage()
        XCTAssertEqual(back.count, 1)
        XCTAssertEqual(back.first?.snapshot?.windows.count, 2)
        let loads = await vault.loads
        XCTAssertEqual(Set(loads), ["cliproxy-management-key"], "a synced account has no credential to read")
    }

    func testAnAccountSignedInDirectlyGetsNoSecondRow() async throws {
        let app = app()
        _ = try await signIn(app)
        await world.set(files: [.one])
        _ = try await app.cliProxy.connect(address: Self.address, key: cliProxyTestKey)
        let accounts = await app.usage().map(\.account)
        XCTAssertEqual(accounts.map(\.id), ["claude:uuid-one"])
        XCTAssertEqual(accounts.first?.attributes, ["workspace": "org-one"])
        let state = await app.cliProxy.state()
        XCTAssertEqual(state.accounts.map(\.status), [.direct])
    }

    func testASyncedAccountBecomesDirect() async throws { try await takeOver(hidden: false) }

    func testAHiddenAccountBecomesDirectAndVisible() async throws { try await takeOver(hidden: true) }

    private func takeOver(hidden: Bool) async throws {
        let app = try await connected()
        let usageBefore = await app.usage()
        let synced = try XCTUnwrap(usageBefore.first?.account)
        let history = try await app.repository.history(accountID: synced.id)
        try await app.save(settings: AppSettings(pinnedAccountKeys: [synced.pinKey]))
        if hidden {
            await world.set(files: [])
            let none = try await app.refresh()
            XCTAssertEqual(none, [])
        }

        let account = try await signIn(app)
        XCTAssertEqual(account.id, synced.id)
        XCTAssertEqual(account.externalAccountID, "uuid-one")
        XCTAssertEqual(account.attributes, ["workspace": "org-one"])
        XCTAssertNotEqual(account.credentialReference, "cliproxy:none")
        let credential = try await vault.load(reference: account.credentialReference)
        XCTAssertEqual(credential?.accessToken, "direct-access")

        await world.set(files: [.one])
        let usage = try await app.refresh()
        XCTAssertEqual(usage.map(\.account.id), [synced.id])
        XCTAssertEqual(usage.first?.account.isCliProxy, false)
        XCTAssertEqual(usage.first?.account.pinKey, synced.pinKey)
        let kept = try await app.repository.history(accountID: synced.id)
        XCTAssertEqual(kept, history)
    }

    /// Break the attribute in `place`, or its reading for a direct row in `CliProxyRow`: the other
    /// account counts as the one signed in here and never appears.
    func testASignInWithoutAnIDKeepsTheOneOfTheSyncedAccount() async throws {
        let app = try await connected()
        let known = await ids(app)
        await world.set(direct: ServerFile.one.with { ($0.stableID, $0.organization) = ("", "") })
        for _ in 1...2 {
            let account = try await signIn(app)
            XCTAssertEqual([account.id], known)
            XCTAssertEqual(account.externalAccountID, "ada@example.test")
            XCTAssertEqual(account.attributes, ["stableId": "uuid-one"])
        }

        let restarted = self.app()
        await world.set(files: [ServerFile.one.with { ($0.id, $0.stableID) = ("other.json", "uuid-two") }])
        let usage = try await restarted.refresh()
        XCTAssertEqual(usage.count, 2)
        XCTAssertEqual(usage.filter { !$0.account.isCliProxy }.map(\.account.id), known)
        XCTAssertEqual(usage.first(where: \.account.isCliProxy)?.account.attributes["stableId"], "uuid-two")
    }

    /// Drop `isInDoubt` from step (a) or (c) in `CliProxySignIn.find`: the sign-in, which can be that of
    /// the synced account, replaces the credential of the one stored under the address. (a) finds it
    /// without an organization, (c) with one.
    func testASignInThatCouldBeTheSyncedAccountReplacesNoCredential() async throws {
        let address = "ada@example.test"
        for organization in ["", "org-one"] {
            let app = try await connected()
            await world.set(direct: ServerFile.one.with { ($0.stableID, $0.organization) = ("", organization) })
            let first = try await signIn(app)
            XCTAssertEqual(first.externalAccountID, address, organization)
            XCTAssertEqual(first.attributes["stableId"], "uuid-one", organization)
            XCTAssertEqual(first.attributes["workspace"], organization.isEmpty ? nil : organization)
            try await vault.save(OAuthCredentials(accessToken: "first-access"), reference: first.credentialReference)
            await world.set(files: [ServerFile.one.with {
                ($0.id, $0.stableID, $0.organization) = ("other.json", "uuid-two", "org-two")
            }])
            let both = try await app.refresh()
            XCTAssertEqual(both.count, 2, organization)

            await world.set(direct: ServerFile.one.with { ($0.stableID, $0.organization) = ("", "") })
            let second = try await signIn(app)
            XCTAssertEqual(second.externalAccountID, address + "/" + CreditAccount.shortDigest(address), organization)
            let kept = try await vault.load(reference: first.credentialReference)
            XCTAssertEqual(kept?.accessToken, "first-access", organization)
            let left = await ids(app)
            XCTAssertEqual(Set(left), Set(both.map(\.account.id) + [second.id]), organization)
            XCTAssertEqual(left.count, 3, organization)

            try await app.cliProxy.removeServer()
            for id in [first.id, second.id] { try await app.remove(id: id) }
        }
    }

    /// Look only at synced rows in `isInDoubt`: the sign-in, which can be that of the second account,
    /// replaces the credential of the first.
    func testASignInThatCouldBeAnotherDirectAccountReplacesNoCredential() async throws {
        let app = app()
        var known: [ProviderAccount] = []
        for (stableID, organization) in [("", "org-one"), ("uuid-two", "org-two")] {
            await world.set(direct: ServerFile.one.with { ($0.stableID, $0.organization) = (stableID, organization) })
            let account = try await signIn(app)
            try await vault.save(OAuthCredentials(accessToken: organization), reference: account.credentialReference)
            known.append(account)
        }
        XCTAssertEqual(known.map(\.externalAccountID), ["ada@example.test", "uuid-two"])

        await world.set(direct: ServerFile.one.with { ($0.stableID, $0.organization) = ("", "") })
        let third = try await signIn(app)
        for (account, token) in zip(known, ["org-one", "org-two"]) {
            let kept = try await vault.load(reference: account.credentialReference)
            XCTAssertEqual(kept?.accessToken, token)
        }
        let left = await ids(app)
        XCTAssertEqual(left.sorted(), (known.map(\.id) + [third.id]).sorted())
        XCTAssertEqual(left.count, 3)
    }

    /// Break the address step in `CliProxySignIn.find`: the second sign-in makes a second entry.
    func testAnIDThatAppearsOrIsMissingMakesNoSecondEntry() async throws {
        let named = ServerFile.one
        let unnamed = named.with { ($0.stableID, $0.organization) = ("", "") }
        for (first, second) in [(unnamed, named), (named, unnamed)] {
            let app = app()
            await world.set(direct: first)
            let before = try await signIn(app)
            _ = try await app.refresh()
            let history = try await app.repository.history(accountID: before.id)
            XCTAssertFalse(history.isEmpty)
            let pinKeys = try await app.pinKeys().visible

            await world.set(direct: second)
            let after = try await signIn(app)
            let stored = await app.usage().map(\.account)
            XCTAssertEqual(stored.map(\.id), [before.id])
            XCTAssertEqual(stored.map(\.pinKey), pinKeys)
            XCTAssertEqual(after.externalAccountID, before.externalAccountID)
            XCTAssertEqual(after.attributes["workspace"], "org-one")
            let isUnderAddress = before.externalAccountID == "ada@example.test"
            XCTAssertEqual(after.attributes["stableId"], isUnderAddress ? "uuid-one" : nil)
            let kept = try await app.repository.history(accountID: before.id)
            XCTAssertEqual(kept, history)
            try await app.remove(id: before.id)
        }
    }

    func testAFailedCredentialWriteLeavesTheRowAsItWas() async throws {
        let app = try await connected()
        let before = try register()
        await vault.refuseSaves()
        do {
            _ = try await signIn(app)
            XCTFail("the sign-in was not stored")
        } catch {
            XCTAssertTrue(error is Vault.Refused, "\(error)")
        }
        XCTAssertEqual(try register(), before)
        let accounts = await app.usage().map(\.account)
        XCTAssertEqual(accounts.map(\.isCliProxy), [true])
    }

    /// The restored row and the synced one are the same account; the sign-in shows it.
    func testAMergedRowPassesOnItsPinMuteAndLayout() async throws {
        let app = app()
        try await app.repository.upsert(claude(
            "synced", external: "cliproxy:one", reference: "cliproxy:none",
            attributes: ["source": "cliproxy", "stableId": "uuid-one", "workspace": "org-one"]))
        try await app.repository.upsert(claude(
            "restored", external: "uuid-one/" + CreditAccount.shortDigest("org-one"), reference: "restore:one"))
        let accounts = await app.usage().map(\.account)
        let restored = try XCTUnwrap(accounts.first { $0.id == "restored" })
        let synced = try XCTUnwrap(accounts.first { $0.id == "synced" })
        var settings = AppSettings(pinnedAccountKeys: [restored.pinKey])
        settings.notifications.mutedAccountIDs = ["restored"]
        settings.notifications.alertPolicy.accountOverrides = ["restored": false]
        try await app.save(settings: settings)
        try await presets.save([WidgetPreset(id: "layout", name: "Both", accountIDs: ["restored", "synced"])])

        let account = try await signIn(app)
        XCTAssertEqual(account.id, "synced")
        let left = await ids(app)
        XCTAssertEqual(left, ["synced"])
        let kept = await app.settings()
        XCTAssertEqual(kept.pinnedAccountKeys, [synced.pinKey])
        XCTAssertEqual(kept.notifications.mutedAccountIDs, ["synced"])
        XCTAssertEqual(kept.notifications.alertPolicy.accountOverrides, ["synced": false])
        let layouts = try await presets.load()
        XCTAssertEqual(layouts.map(\.accountIDs), [["synced"]])
    }

    func testTheOrganizationOfAnOlderDirectAccountIsAskedAtAnthropic() async throws {
        let app = app()
        try await addDirect(app)
        let other = ServerFile.one.with { ($0.id, $0.organization) = ("other.json", "org-two") }
        await world.set(files: [.one, other])
        _ = try await app.cliProxy.connect(address: Self.address, key: cliProxyTestKey)

        let accounts = await app.usage().map(\.account)
        XCTAssertEqual(accounts.first { !$0.isCliProxy }?.attributes, ["workspace": "org-one"])
        XCTAssertEqual(accounts.filter(\.isCliProxy).map { $0.attributes["workspace"] }, ["org-two"])
        let asked = await world.directRequests.filter { $0.url == ProviderEndpoints.Claude.profileURL }
        XCTAssertEqual(asked.map(\.authorization), ["Bearer direct-access"])
    }

    /// How often a direct account has asked Anthropic who it is.
    private func directProfileReads() async -> Int {
        await world.directRequests.filter { $0.url == ProviderEndpoints.Claude.profileURL }.count
    }

    /// Ask only for two organizations in `claudeRowsToRead`: the account signed in here takes the
    /// other organization, which never appears. Drop `organizations` in `reconcile`: the second pass asks
    /// again.
    func testAnOlderDirectAccountLeavesItsOtherOrganizationToTheServer() async throws {
        let cases: [(organization: String, status: Int, workspaces: [String?])] = [
            ("org-two", 200, ["org-one", "org-two"]), ("org-one", 200, ["org-one"]), ("org-two", 403, [nil]),
        ]
        for (organization, status, workspaces) in cases {
            let name = "\(organization), \(status)"
            let app = app()
            try await addDirect(app)
            await world.set(directProfileStatus: status)
            await world.set(files: [ServerFile.one.with { $0.organization = organization }])
            let before = await directProfileReads()
            let result = try await app.cliProxy.connect(address: Self.address, key: cliProxyTestKey)
            XCTAssertEqual(result, .answered(.complete), name)
            let asked = await directProfileReads()
            XCTAssertEqual(asked, before + 1, name)
            let accounts = await app.usage().map(\.account)
            let ordered = accounts.filter { !$0.isCliProxy } + accounts.filter(\.isCliProxy)
            XCTAssertEqual(ordered.map { $0.attributes["workspace"] }, workspaces, name)
            XCTAssertEqual(ordered.first?.id, "claude:uuid-one", name)
            if status == 200 {
                _ = try await app.refresh()
                let again = await directProfileReads()
                XCTAssertEqual(again, asked, name)
            }
            try await app.cliProxy.removeServer()
            try await app.remove(id: "claude:uuid-one")
        }
    }

    /// Store what was learned in `readMissingOrganizations` already: the direct account has changed
    /// although the pass reports that nothing could be stored.
    func testAnOrganizationIsStoredTogetherWithTheServersAccountsOrNotAtAll() async throws {
        // Known beforehand, so that the pass writes its state only with the accounts.
        let app = try await connected([ServerFile.one.with { $0.organization = "org-two" }])
        try await vault.save(OAuthCredentials(accessToken: "direct-access"), reference: "direct")
        try await app.repository.upsert(claude("direct", external: "uuid-one", reference: "direct"))
        let asked = await directProfileReads()

        let unblock = try block(app.cliProxySync.store.fileURL)
        let failed = try await app.refreshWithReport()
        XCTAssertTrue(failed.accountsNotStored)
        let read = await directProfileReads()
        XCTAssertEqual(read, asked + 1, "the organization was known")
        let kept = try await app.repository.allUsage().map(\.account).first { $0.id == "direct" }
        XCTAssertEqual(kept?.attributes, [:])

        try unblock()
        let next = try await app.refreshWithReport()
        XCTAssertFalse(next.accountsNotStored)
        let direct = next.usage.map(\.account).first { $0.id == "direct" }
        XCTAssertEqual(direct?.attributes, ["workspace": "org-one"])
        XCTAssertEqual(next.usage.map(\.account).filter(\.isCliProxy).map { $0.attributes["workspace"] }, ["org-two"])
    }

    /// Compare only ids in `isProfile`: the organization is dropped, and every pass asks again. Accept
    /// every profile there: another account's organization is stored.
    func testAProfileWithoutAnIDNamesTheOrganizationByItsAddress() async throws {
        let unnamed = ServerFile.one.with { $0.stableID = "" }
        let cases: [(profile: ServerFile, workspaces: [String?])] = [
            (unnamed.with { $0.email = " ADA@example.test " }, ["org-one", "org-two"]),
            (unnamed.with { $0.email = "bob@example.test" }, [nil]),
            (ServerFile.one.with { $0.stableID = "uuid-two" }, [nil]),
        ]
        for (profile, workspaces) in cases {
            let name = profile.stableID + profile.email
            let app = app()
            await world.set(direct: ServerFile.one.with { $0.organization = "" })
            let direct = try await signIn(app)
            await world.set(direct: profile)
            await world.set(files: [ServerFile.one.with { $0.organization = "org-two" }])
            let before = await directProfileReads()
            _ = try await app.cliProxy.connect(address: Self.address, key: cliProxyTestKey)
            let asked = await directProfileReads()
            XCTAssertEqual(asked, before + 1, name)
            let accounts = await app.usage().map(\.account)
            let ordered = accounts.filter { !$0.isCliProxy } + accounts.filter(\.isCliProxy)
            XCTAssertEqual(ordered.map { $0.attributes["workspace"] }, workspaces, name)
            XCTAssertEqual(ordered.first?.id, direct.id, name)
            _ = try await app.refresh()
            let again = await directProfileReads()
            XCTAssertEqual(again, workspaces.count == 2 ? asked : asked + 1, name)
            try await app.cliProxy.removeServer()
            try await app.remove(id: direct.id)
        }
    }

    func testASyncedAccountCannotSpendAResetCredit() async throws {
        let app = app()
        try await app.repository.upsert(ProviderAccount(
            id: "synced", provider: .codex, externalAccountID: "cliproxy:one", email: nil, displayName: nil,
            plan: nil, credentialReference: "cliproxy:none", createdAt: now, lastSuccessfulSync: nil,
            attributes: ["source": "cliproxy"]))
        try await app.repository.record(
            .success(accountID: "synced", result: UsageResult(resetCreditCount: 1, applicableResetCreditCount: 1)), at: now)
        do {
            _ = try await app.redeemResetCredit(accountID: "synced")
            XCTFail("the credit was spent")
        } catch {
            XCTAssertEqual(error as? UsageLimitsContainer.ResetCreditError, .notAvailable)
        }
        let loads = await vault.loads
        XCTAssertEqual(loads, [])
    }

    // MARK: What a request that failed may not decide

    /// Break `unresolved:` in `identify`: the account is hidden and an empty one is added.
    func testAChangedAddressWithoutAnIdentityChangesNothing() async throws {
        let app = try await connected()
        let before = try register()
        let known = await ids(app)
        let calls = await world.calls.count
        await world.set(files: [ServerFile.one.with { $0.email = "new@example.test" }])
        await world.fail(profiles: ["one.json"])
        _ = try await app.refresh()
        XCTAssertEqual(try register(), before)
        let after = await world.calls.count
        XCTAssertEqual(after, calls + 1, "only the identity request; no usage is read")
        let statuses = await app.cliProxy.state().accounts.map(\.status)
        XCTAssertEqual(statuses, [.synced])

        await world.fail(profiles: [])
        let usage = try await app.refresh()
        XCTAssertEqual(usage.map(\.account.id), known)
        XCTAssertEqual(usage.first?.account.email, "new@example.test")
    }

    /// Break `owners` in `reconcile`: the file counts as the account signed in here, and the synced
    /// one is hidden.
    func testAnUnidentifiedFileHidesNoAccountBesideADirectOneWithItsAddress() async throws {
        let app = app()
        let direct = try await signIn(app)
        let other = ServerFile.one.with { ($0.id, $0.stableID, $0.organization) = ("two.json", "uuid-two", "org-two") }
        await world.set(files: [other])
        _ = try await app.cliProxy.connect(address: Self.address, key: cliProxyTestKey)
        let known = await ids(app)
        XCTAssertEqual(known.count, 2)

        await world.set(files: [other.with { $0.id = "new.json" }])
        await world.fail(profiles: ["new.json"])
        let calls = await world.calls.count
        let waiting = try await app.refresh()
        XCTAssertEqual(Set(waiting.map(\.account.id)), Set(known))
        let asked = await world.calls.dropFirst(calls)
        XCTAssertEqual(Array(asked), ["new.json " + ProviderEndpoints.Claude.profileURL])

        await world.fail(profiles: [])
        let found = try await app.refresh()
        XCTAssertEqual(Set(found.map(\.account.id)), Set(known))
        XCTAssertEqual(found.filter { !$0.account.isCliProxy }.map(\.account.id), [direct.id])
    }

    /// Break the `openRows` relatives in `reconcile`: a nameless account is added and this one hidden.
    func testAReplacedFileWithoutAnAddressWaitsForItsAnswer() async throws {
        let app = try await connected([ServerFile.one.with { $0.listsEmail = false }])
        let known = await ids(app)
        let before = try register()
        await world.set(files: [ServerFile.one.with { ($0.id, $0.listsEmail) = ("new.json", false) }])
        await world.fail(profiles: ["new.json"])
        _ = try await app.refresh()
        XCTAssertEqual(try register(), before)

        await world.fail(profiles: [])
        _ = try await app.refresh()
        let stored = try await app.repository.allUsage().map(\.account)
        XCTAssertEqual(stored.map(\.id), known)
        XCTAssertEqual(stored.map(\.isCliProxyHidden), [false])
    }

    /// Break the `openUnsigned` relatives in `reconcile`: a second entry is added.
    func testARestoredAccountWithoutAnAddressWaitsForTheAnswer() async throws {
        let app = app()
        try await app.repository.upsert(claude("restored", external: "uuid-one", reference: "restore:one"))
        await world.set(files: [.one])
        await world.fail(profiles: ["one.json"])
        let result = try await app.cliProxy.connect(address: Self.address, key: cliProxyTestKey)
        XCTAssertEqual(result, .answered(.complete))
        let waiting = await app.usage().map(\.account)
        XCTAssertEqual(waiting.map(\.id), ["restored"])
        XCTAssertEqual(waiting.map(\.isCliProxy), [false])

        await world.fail(profiles: [])
        _ = try await app.refresh()
        let found = await app.usage().map(\.account)
        XCTAssertEqual(found.map(\.id), ["restored"])
        XCTAssertEqual(found.map(\.isCliProxy), [true])
    }

    /// Break the condition on address and id in `openSynced` in `reconcile`: the usage of whoever
    /// is behind the file is read into this account.
    func testAFileThatLostItsAddressGivesItsUsageToNobody() async throws {
        for isOther in [true, false] {
            let name = isOther ? "another account" : "the same account"
            let app = try await connected()
            let usage = await app.usage()
            let known = try XCTUnwrap(usage.first?.account)
            let before = try register()
            let calls = await world.calls.count
            await world.set(files: [(isOther ? ServerFile.two : .one).with { ($0.id, $0.listsEmail) = ("one.json", false) }])
            await world.fail(profiles: ["one.json"])
            _ = try await app.refresh()
            XCTAssertEqual(try register(), before, name)
            let asked = await world.calls.dropFirst(calls)
            XCTAssertEqual(Array(asked), ["one.json " + ProviderEndpoints.Claude.profileURL], name)

            await world.fail(profiles: [])
            _ = try await app.refresh()
            let shown = await ids(app)
            XCTAssertEqual(shown.count, 1, name)
            XCTAssertEqual(shown.contains(known.id), !isOther, name)
            let hidden = try await app.pinKeys().hidden
            XCTAssertEqual(hidden, isOther ? [known.pinKey] : [], name)
            try await app.cliProxy.removeServer()
        }
    }

    func testAnIncompleteListHidesNothingAndStillAdds() async throws {
        let app = try await connected()
        let known = await ids(app)
        await world.set(files: [.two])
        await world.set(hasMore: true)
        let usage = try await app.refresh()
        let state = await app.cliProxy.state()
        XCTAssertEqual(state.outcome, .incomplete)
        XCTAssertEqual(usage.count, 2)
        let kept = usage.first { $0.account.id == known.first }
        XCTAssertEqual(kept?.snapshot?.windows.count, 2)
        XCTAssertEqual(usage.first { $0.account.id != known.first }?.account.email, "bob@example.test")
    }

    /// The same file names on another server, about which nothing else is known.
    func testTheFileNamesOfAnotherServerTakeNothingOver() async throws {
        let app = try await connected([.one, .two])
        let accounts = await app.usage().map(\.account)
        let one = try XCTUnwrap(accounts.first { $0.email == "ada@example.test" })
        let two = try XCTUnwrap(accounts.first { $0.email == "bob@example.test" })
        try await app.remove(id: two.id)

        // Without an address, and never asked who they are.
        let unnamed: (inout ServerFile) -> Void = { ($0.email, $0.needsSignIn) = ("", true) }
        await world.set(files: [ServerFile.one.with(unnamed), ServerFile.two.with(unnamed)])
        let result = try await app.cliProxy.connect(address: "https://other.example.test", key: "another-key")
        XCTAssertEqual(result, .answered(.complete))

        let shown = await ids(app)
        XCTAssertEqual(shown.count, 2, "both files are new accounts")
        XCTAssertFalse(shown.contains(one.id))
        let old = try await app.repository.allUsage().map(\.account).first { $0.id == one.id }
        XCTAssertEqual(old?.isCliProxyHidden, true)
        XCTAssertNil(old?.attributes["cliproxyCredentials"])
        XCTAssertEqual(old?.attributes["stableId"], "uuid-one")
        let removed = try await app.cliProxySync.store.document()?.removed
        XCTAssertEqual(removed?.map(\.credentialIDs), [[]])
        XCTAssertEqual(removed?.map(\.identity.stableID), ["uuid-two"])
    }

    /// Break `mustReconcile: true` in `connect`: the account of the old server is still shown.
    func testACancelledConnectStillReplacesTheAccountsOfTheOldServer() async throws {
        let app = try await connected()
        let old = await ids(app)
        await world.set(files: [.two])
        let hold = Hold()
        await world.hold(profile: hold)
        try await SerialScheduling.run {
            let connect = Task {
                try await app.cliProxy.connect(address: "https://other.example.test", key: "another-key")
            }
            await SerialScheduling.settle()
            connect.cancel()
            let ended = await connect.result
            await hold.open()
            XCTAssertThrowsError(try ended.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        }
        let state = await app.cliProxy.state()
        XCTAssertEqual(state.address, "https://other.example.test")
        let shown = await app.usage()
        XCTAssertEqual(shown.map(\.account.email), ["bob@example.test"])
        XCTAssertFalse(old.contains(shown.first?.account.id ?? ""))
        XCTAssertNil(shown.first?.snapshot, "the usage read is cut short")
    }

    /// Break `isSameRevision` in `shouldAskIdentity`: the first pass reads the usage of the new
    /// account into the history of the old one. Break `if group.unconfirmed` in `reconcile`: it does
    /// so while the identity request fails.
    func testTheUsageOfAReplacedFileNeverReachesTheOldAccount() async throws {
        for change in [{ $0.organization = "org-two" }, { $0.stableID = "uuid-two" }] as [(inout ServerFile) -> Void] {
            let original = ServerFile.one.with { $0.revision = "2026-01-01T10:00:00Z" }
            let replaced = original.with {
                ($0.revision, $0.tier) = ("2026-01-02T10:00:00Z", "default_claude_max_20x")
            }.with(change)
            let name = replaced.organization + ", " + replaced.stableID
            let app = try await connected([original])
            let before = await app.usage()
            let old = try XCTUnwrap(before.first)
            let history = try await app.repository.history(accountID: old.account.id)
            XCTAssertFalse(history.isEmpty, name)

            clock.advance(minutes: 10)
            await world.set(files: [replaced])
            await world.fail(profiles: ["one.json"])
            let calls = await world.calls.count
            let waiting = try await app.refresh()
            let sent = await world.calls.dropFirst(calls)
            XCTAssertEqual(Array(sent), ["one.json " + ProviderEndpoints.Claude.profileURL], name)
            XCTAssertEqual(waiting.map(\.account), [old.account], "\(name): the plan stays too")
            XCTAssertEqual(waiting.first?.snapshot?.errorMessage, CliProxyMessage.relayFailed.text, name)
            XCTAssertEqual(waiting.first?.snapshot?.windows, old.snapshot?.windows, name)
            XCTAssertEqual(waiting.first?.snapshot?.connectionStatus, old.snapshot?.connectionStatus, name)

            await world.fail(profiles: [])
            let found = try await app.refresh()
            XCTAssertEqual(found.count, 1, name)
            XCTAssertNotEqual(found.first?.account.id, old.account.id, name)
            XCTAssertEqual(found.first?.snapshot?.windows.count, 2, name)
            let stored = try await app.repository.allUsage().first { $0.account.id == old.account.id }
            XCTAssertEqual(stored?.account.isCliProxyHidden, true, name)
            XCTAssertEqual(stored?.snapshot?.fetchedAt, old.snapshot?.fetchedAt, name)

            // Back on the server, the old account still has only its own history.
            await world.set(files: [original.with { $0.revision = "2026-01-03T10:00:00Z" }])
            await world.fail(usages: ["one.json"])
            _ = try await app.refresh()
            let kept = try await app.repository.history(accountID: old.account.id)
            XCTAssertEqual(kept, history, name)
            await world.fail(usages: [])
            try await app.cliProxy.removeServer()
        }
    }

    /// Break the organization in `CliProxyAccounts.remembering`: the answer counts as good, and the
    /// usage of the other organization is read into the history of the remembered one.
    func testAReplacedFileWithoutAnOrganizationIsNotReadUntilOneIsNamed() async throws {
        let original = ServerFile.one.with { ($0.revision, $0.tier) = ("2026-01-01T10:00:00Z", "default_claude_pro") }
        let replaced = original.with {
            ($0.revision, $0.organization, $0.tier) = ("2026-01-02T10:00:00Z", "", "default_claude_max_20x")
        }
        let app = try await connected([original])
        let before = await app.usage()
        let old = try XCTUnwrap(before.first)
        let history = try await app.repository.history(accountID: old.account.id)

        clock.advance(minutes: 10)
        await world.set(files: [replaced])
        for _ in 1...2 {
            let calls = await world.calls.count
            let waiting = try await app.refresh()
            let sent = await world.calls.dropFirst(calls)
            XCTAssertEqual(Array(sent), ["one.json " + ProviderEndpoints.Claude.profileURL])
            XCTAssertEqual(waiting.map(\.account), [old.account])
            XCTAssertEqual(waiting.first?.snapshot?.windows, old.snapshot?.windows)
            // A widget translates the sentence and shows its detail as it is stored.
            let widget = GlanceSnapshotCodec.read(fromDirectory: directory).accounts.first?.statusMessage
            XCTAssertEqual(widget.flatMap(StoredMessage.classify), .malformedResponse(detail: "Claude"))
        }
        let kept = try await app.repository.history(accountID: old.account.id)
        XCTAssertEqual(kept, history)

        await world.set(files: [replaced.with { $0.organization = "org-two" }])
        let found = try await app.refresh()
        XCTAssertEqual(found.map { $0.account.attributes["workspace"] }, ["org-two"])
        XCTAssertNotEqual(found.first?.account.id, old.account.id)
        XCTAssertNotNil(old.account.plan)
        XCTAssertNotEqual(found.first?.account.plan, old.account.plan)
        XCTAssertEqual(found.first?.snapshot?.status, .ok)
    }

    /// Ask the pause in `SyncEngine.run` for `.failed` too: the account does not show the failure.
    /// Record a throttled identity request as it is: the end of the pause moves.
    func testAKnownFailureIsStoredDuringARateLimitPauseAndLeavesItsEnd() async throws {
        let original = ServerFile.one.with { $0.revision = "2026-01-01T10:00:00Z" }
        let app = try await connected([original])
        await world.set(usageStatus: 429)
        let limited = try await app.refresh()
        let deadline = try XCTUnwrap(limited.first?.automaticSyncNotBefore)

        await world.set(files: [original.with { $0.revision = "2026-01-02T10:00:00Z" }])
        clock.advance(minutes: 1)
        await world.fail(profiles: ["one.json"])
        let failed = try await app.refresh(automatic: true)
        XCTAssertEqual(failed.first?.snapshot?.errorMessage, CliProxyMessage.relayFailed.text)
        XCTAssertEqual(failed.first?.snapshot?.lastAttemptAt, clock.now)
        XCTAssertEqual(failed.first?.automaticSyncNotBefore, deadline)

        clock.advance(minutes: 1)
        await world.fail(profiles: [])
        await world.set(profileStatus: 429)
        let throttled = try await app.refresh(automatic: true)
        XCTAssertEqual(throttled.first?.snapshot?.errorMessage, StoredMessage.rateLimitedPauseMessage)
        XCTAssertEqual(throttled.first?.snapshot?.lastAttemptAt, clock.now)
        XCTAssertEqual(throttled.first?.automaticSyncNotBefore, deadline)

        clock.advance(minutes: 20)
        let again = try await app.refresh(automatic: true)
        XCTAssertEqual(
            again.first?.automaticSyncNotBefore, RateLimitCooldown.deadline(from: clock.now, retryAfter: nil),
            "without a pause this begins one")
    }

    // MARK: Accounts the device cannot store

    /// Write the accounts before the state in `reconcile`: one is hidden and one is added. Drop the
    /// second `store.update` there: Settings shows a needed sign-in that no account has.
    func testAccountsAndStateAreStoredTogetherOrNotAtAll() async throws {
        let readable = ServerFile(id: "three.json", stableID: "uuid-three", email: "eve@example.test")
        let app = try await connected([.one, .two, readable])
        let needy = ServerFile(id: "four.json", stableID: "uuid-four", email: "dan@example.test", needsSignIn: true)
        // None of these files has to be asked for, so the state is written only with the accounts.
        await world.set(files: [ServerFile.one.with { $0.needsSignIn = true }, needy, readable])
        let accountsFile = directory.appendingPathComponent(AccountRepository.fileName)
        for file in [app.cliProxySync.store.fileURL, accountsFile] {
            let name = file.lastPathComponent
            let before = try await app.repository.allUsage()
            let entries = await app.cliProxy.state().accounts
            let calls = await world.calls.count
            let unblock = try block(file)
            let report = try await app.refreshWithReport()
            XCTAssertTrue(report.accountsNotStored, name)
            let after = try await app.repository.allUsage()
            XCTAssertEqual(after, before, name)
            let sent = await world.calls.count
            XCTAssertEqual(sent, calls, "\(name): no usage is read")
            let shown = await app.cliProxy.state().accounts
            XCTAssertEqual(shown, entries, name)
            try unblock()
        }
        let calls = await world.calls.count
        let next = try await app.refreshWithReport()
        XCTAssertFalse(next.accountsNotStored)
        let sent = await world.calls.dropFirst(calls)
        XCTAssertEqual(Array(sent), ["three.json " + ProviderEndpoints.Claude.usageURL])
        XCTAssertEqual(
            Set(next.usage.map(\.account.email)), ["ada@example.test", "dan@example.test", "eve@example.test"])
        let hidden = try await app.repository.allUsage().map(\.account).filter(\.isCliProxyHidden)
        XCTAssertEqual(hidden.map(\.email), ["bob@example.test"])
    }

    /// Makes every write of `file` fail until the returned closure is called.
    private func block(_ file: URL) throws -> () throws -> Void {
        let content = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        return {
            try FileManager.default.removeItem(at: file)
            try content.write(to: file)
        }
    }

    /// Break `return false` in `apply`: every one of them reports success.
    func testAccountsThatCannotBeStoredAreNoSuccess() async throws {
        let app = try await connected()
        let known = await app.usage()
        let accountsFile = directory.appendingPathComponent(AccountRepository.fileName)
        for file in [accountsFile, app.cliProxySync.store.fileURL] {
            let name = file.lastPathComponent
            await world.set(files: [.one, .two])
            let unblock = try block(file)
            func fails(_ action: () async throws -> Void) async -> Bool {
                do {
                    try await action()
                    return false
                } catch {
                    return error is CliProxyAccountsNotStored
                }
            }
            let manual = try await app.refreshWithReport()
            XCTAssertEqual(manual.serverFailure, CliProxyAccountsNotStored().errorDescription, name)
            XCTAssertTrue(manual.accountsNotStored, name)
            let automatic = try await app.refreshWithReport(for: .automatic)
            XCTAssertNil(automatic.serverFailure, name)
            XCTAssertTrue(automatic.accountsNotStored, name)
            let test = await fails { _ = try await app.cliProxy.test() }
            XCTAssertTrue(test, name)
            if file == accountsFile {
                let connect = await fails {
                    _ = try await app.cliProxy.connect(address: Self.address, key: "another-key")
                }
                XCTAssertTrue(connect, name)
                let key = try await vault.load(reference: "cliproxy-management-key")
                XCTAssertEqual(key?.accessToken, "another-key", "the server stays connected")
                let usage = await app.usage()
                XCTAssertEqual(usage.map(\.account), known.map(\.account), name)
            }
            let state = await app.cliProxy.state()
            XCTAssertEqual(state.address, Self.address, name)

            try unblock()
            let next = try await app.refreshWithReport()
            XCTAssertNil(next.serverFailure, name)
            XCTAssertFalse(next.accountsNotStored, name)
            XCTAssertEqual(next.usage.count, 2, name)
        }
    }

    /// Break the check in `restoreAccount`: it ends as if the account was back.
    func testARestoredAccountThatCannotBeStoredIsNoSuccess() async throws {
        let app = try await connected()
        let known = await ids(app)
        try await app.remove(id: try XCTUnwrap(known.first))
        let entries = await app.cliProxy.state().accounts
        let entry = try XCTUnwrap(entries.first)
        let unblock = try block(directory.appendingPathComponent(AccountRepository.fileName))
        do {
            try await app.cliProxy.restoreAccount(id: entry.id)
            XCTFail("the account was not stored")
        } catch {
            XCTAssertTrue(error is CliProxyAccountsNotStored, "\(error)")
        }
        try unblock()
        let usage = try await app.refresh()
        XCTAssertEqual(usage.count, 1)
    }

    // MARK: Keys and files that fail

    /// Break `current = state` in `CliProxyStateStore.record`: the second pass sends the key again.
    func testARejectionThatCannotBeStoredStillHolds() async throws {
        let app = try await connected()
        let file = app.cliProxySync.store.fileURL
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        await world.set(status: 401)
        let before = await world.lists
        _ = try await app.refresh()
        _ = try await app.refresh()
        let after = await world.lists
        XCTAssertEqual(after, before + 1)
        let state = await app.cliProxy.state()
        XCTAssertEqual(state.outcome, .keyRejected)
        XCTAssertTrue(state.held)
    }

    func testAKeyWithoutAServerIsDeletedOnce() async throws {
        let key = OAuthCredentials(accessToken: cliProxyTestKey, providerData: ["address": Self.address])
        try await vault.save(key, reference: "cliproxy-management-key")
        let folder = directory.appendingPathComponent("private")
        let file = folder.appendingPathComponent(CliProxyStateStore.fileName)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: file)
        _ = try await self.app().refresh()
        let unread = try await vault.allReferences()
        XCTAssertEqual(unread, ["cliproxy-management-key"], "an unreadable state says nothing about a server")

        try FileManager.default.removeItem(at: file)
        let app = self.app()
        _ = try await app.refresh()
        let left = try await vault.allReferences()
        XCTAssertEqual(left, [])

        try await vault.save(key, reference: "cliproxy-management-key")
        _ = try await app.refresh()
        let again = try await vault.allReferences()
        XCTAssertEqual(again, ["cliproxy-management-key"], "checked once per process")
    }

    func testALostKeyIsShownAndALockedOneIsNot() async throws {
        struct Locked: Error {}
        let app = try await connected()
        func isLost() async -> Bool { await app.cliProxy.state().keyUnavailable }
        var lost = await isLost()
        XCTAssertFalse(lost)
        await vault.fail(loads: Locked())
        lost = await isLost()
        XCTAssertFalse(lost, "a locked keychain can be read later")
        await vault.fail(loads: CredentialStoreError.decodingFailed)
        lost = await isLost()
        XCTAssertTrue(lost)
        await vault.fail(loads: nil)
        lost = await isLost()
        XCTAssertFalse(lost)

        try await vault.delete(reference: "cliproxy-management-key")
        let before = try register()
        _ = try await app.refresh()
        XCTAssertEqual(try register(), before, "nothing is stored on accounts")
        lost = await isLost()
        XCTAssertTrue(lost)
        _ = try await app.cliProxy.connect(address: Self.address, key: cliProxyTestKey)
        lost = await isLost()
        XCTAssertFalse(lost)
    }

    func testAKeyNoHeaderCanCarryIsNamedAndNotSent() async throws {
        for key in ["a\u{A0}b", "key\u{200B}", "schl\u{FC}ssel"] {
            let result = try await app().cliProxy.connect(address: Self.address, key: key)
            XCTAssertEqual(result, .keyInvalid, key)
        }
        let empty = try await app().cliProxy.connect(address: Self.address, key: " ")
        XCTAssertEqual(empty, .keyMissing)
        let lists = await world.lists
        XCTAssertEqual(lists, 0)
    }

    func testARemovalThatFailedCanBeFinished() async throws {
        let app = try await connected()
        let known = await app.usage()
        let account = try XCTUnwrap(known.first?.account)
        var settings = AppSettings(pinnedAccountKeys: [account.pinKey])
        settings.notifications.mutedAccountIDs = [account.id]
        try await app.save(settings: settings)

        let file = directory.appendingPathComponent("settings.json")
        let written = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        do {
            try await app.cliProxy.removeServer()
            XCTFail("the settings could not be written")
        } catch {}
        let left = await ids(app)
        XCTAssertEqual(left, [account.id], "the next attempt needs the id")

        try FileManager.default.removeItem(at: file)
        try written.write(to: file)
        try await app.cliProxy.removeServer()
        let none = await ids(app)
        XCTAssertEqual(none, [])
        let stored = await self.app().settings()
        XCTAssertEqual(stored.pinnedAccountKeys, [])
        XCTAssertEqual(stored.notifications.mutedAccountIDs, [])
    }

    // MARK: Removing, restoring and signing in

    /// A pass can hide the account between the tap and the removal.
    func testRemovingAHiddenAccountKeepsItAway() async throws {
        let app = try await connected()
        let known = await ids(app)
        let id = try XCTUnwrap(known.first)
        await world.set(files: [])
        _ = try await app.refresh()
        let stored = try await app.storedAccountIDs()
        XCTAssertEqual(stored, [id], "a hidden account is not gone")
        try await app.remove(id: id)
        let statuses = await app.cliProxy.state().accounts.map(\.status)
        XCTAssertEqual(statuses, [.removed])

        await world.set(files: [.one])
        let usage = try await app.refresh()
        XCTAssertEqual(usage, [])
    }

    func testARestoreThatHasToWaitIsNoticed() async throws {
        let app = try await connected()
        let known = await ids(app)
        try await app.remove(id: try XCTUnwrap(known.first))
        await world.set(status: 401)
        _ = try await app.refresh()
        let before = await app.cliProxy.state()
        let entry = try XCTUnwrap(before.accounts.first)
        XCTAssertFalse(before.awaitsReturn(of: entry, since: before), "not restored yet")

        try await app.cliProxy.restoreAccount(id: entry.id)
        let waiting = await app.cliProxy.state()
        XCTAssertEqual(waiting.accounts, [])
        XCTAssertTrue(waiting.awaitsReturn(of: entry, since: before))

        await world.set(status: 200)
        _ = try await app.cliProxy.test()
        let back = await app.cliProxy.state()
        XCTAssertEqual(back.accounts.map(\.status), [.synced])
        XCTAssertFalse(back.awaitsReturn(of: entry, since: before))
    }

    /// Compare the entries with their endings in `awaitsReturn`: the other account, which reads
    /// without one while it is alone, counts as the one that came back.
    func testTwoAccountsWithOneAddressAreToldApart() async throws {
        let app = try await connected([
            .one, ServerFile.one.with { ($0.id, $0.organization) = ("two.json", "org-4f2a") },
        ])
        let accounts = await app.usage().map(\.account)
        let second = try XCTUnwrap(accounts.first { $0.attributes["workspace"] == "org-4f2a" })
        try await app.remove(id: second.id)
        let before = await app.cliProxy.state()
        XCTAssertEqual(
            Set(before.accounts.map(\.name)), ["Claude · a***@example.test · …-one", "Claude · a***@example.test · …4f2a"])

        let entry = try XCTUnwrap(before.accounts.first { $0.status == .removed })
        await world.set(status: 500)
        try await app.cliProxy.restoreAccount(id: entry.id)
        let waiting = await app.cliProxy.state()
        XCTAssertEqual(waiting.accounts.map(\.name), ["Claude · a***@example.test"])
        XCTAssertTrue(waiting.awaitsReturn(of: entry, since: before))
    }

    func testASignInWithoutAnOrganizationTakesNoneFromASyncedAccount() async throws {
        let app = try await connected()
        await world.set(direct: ServerFile.one.with { $0.organization = "" })
        let account = try await signIn(app)
        XCTAssertFalse(account.isCliProxy)
        XCTAssertEqual(account.attributes, [:])
    }

    func testAPartialReadingLeavesTheConnectionAsItWas() async throws {
        let app = app()
        try await app.repository.upsert(claude(
            "synced", external: "cliproxy:one", reference: "cliproxy:none", attributes: ["source": "cliproxy"]))
        func connection(after outcome: SyncOutcome) async throws -> ConnectionStatus? {
            try await app.repository.record(outcome, at: now)
            return await app.usage().first?.snapshot?.connectionStatus
        }
        for message in [CliProxyMessage.providerRefused, .relayFailed, .credentialUnavailable, .invalidResponse] {
            try await app.repository.remove(id: "synced")
            try await app.repository.upsert(claude(
                "synced", external: "cliproxy:one", reference: "cliproxy:none", attributes: ["source": "cliproxy"]))
            let partial = SyncOutcome.success(
                accountID: "synced", result: UsageResult(status: .partial, errorMessage: message.text))
            let first = try await connection(after: partial)
            XCTAssertEqual(first, .unknown, message.rawValue)
            let refused = try await connection(
                after: .failure(accountID: "synced", message: CliProxyMessage.signInRequired.text))
            XCTAssertEqual(refused, .reconnectRequired, message.rawValue)
            let kept = try await connection(after: partial)
            XCTAssertEqual(kept, .reconnectRequired, message.rawValue)
            let good = try await connection(after: .success(accountID: "synced", result: UsageResult()))
            XCTAssertEqual(good, .connected, message.rawValue)
        }
    }

    // MARK: Files

    #if canImport(Darwin)
    /// Break `setResourceValues` in `CliProxyStateStore.write`: the folder is not marked.
    func testTheFolderOfTheServerStateIsLeftOutOfBackups() async throws {
        func isExcluded(_ folder: URL) throws -> Bool? {
            try URL(fileURLWithPath: folder.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        }
        let app = try await connected()
        try XCTSkipIf(isExcluded(directory) == true, "nothing here is backed up, so the mark shows nothing")
        XCTAssertEqual(try isExcluded(app.cliProxySync.store.fileURL.deletingLastPathComponent()), true)
    }
    #endif

    func testTheWidgetFileAndTheAccountFile() async throws {
        let app = try await connected([.one, .two])
        await world.set(files: [.one])
        _ = try await app.refresh()

        let widget = try String(
            contentsOf: directory.appendingPathComponent(GlanceSnapshotCodec.fileName), encoding: .utf8)
        XCTAssertEqual(GlanceSnapshotCodec.read(fromDirectory: directory).accounts.count, 1)
        XCTAssertFalse(widget.lowercased().contains("cliproxy"))
        XCTAssertEqual(GlanceSnapshotCodec.read(fromDirectory: directory).accounts.map(\.signInOnServer), [true])
        for value in ["org-one", "uuid-one", "uuid-two", "one.json", "bob@"] {
            XCTAssertFalse(widget.contains(value), value)
        }

        /// What a build without this feature reads of a row.
        struct Row: Decodable { let account: ProviderAccount }
        let rows = try SnapshotJSON.decoder().decode([Row].self, from: register())
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.filter { $0.account.attributes["cliproxyHidden"] == "true" }.count, 1)
    }

    func testABackupLeavesSyncedAccountsOut() async throws {
        let direct = claude("claude:uuid-one", external: "uuid-one", reference: "claude:uuid-one")
        let synced = claude("synced", external: "cliproxy:one", reference: "cliproxy:none", attributes: ["source": "cliproxy"])
        var settings = AppSettings(pinnedAccountKeys: [direct.pinKey])
        let layout = UUID().uuidString
        let plain = try BackupArchive(
            accounts: [direct], credits: [], settings: settings,
            layouts: [WidgetPreset(id: layout, name: "Mine", accountIDs: [direct.id])]).encoded()

        settings.pinnedAccountKeys.append(synced.pinKey)
        settings.notifications.mutedAccountIDs = [synced.id]
        settings.notifications.alertPolicy.accountOverrides = [synced.id: false]
        let withSynced = try BackupArchive(
            accounts: [synced, direct], credits: [], settings: settings,
            layouts: [WidgetPreset(id: layout, name: "Mine", accountIDs: [synced.id, direct.id])]).encoded()
        XCTAssertEqual(withSynced, plain)
    }

    /// Break the order in `restoreTargets`: the account without a digest takes the entry of the
    /// other organization, and the pin and the layout follow it.
    func testARestoreGivesASyncedEntryToTheAccountOfItsOrganization() async throws {
        let two = ServerFile.one.with { ($0.id, $0.organization) = ("two.json", "org-two") }
        let app = try await connected([two])
        let known = await app.usage()
        let synced = try XCTUnwrap(known.first?.account)

        var settings = AppSettings(pinnedAccountKeys: ["second"])
        settings.notifications.mutedAccountIDs = ["first"]
        let layout = UUID().uuidString
        let archive = try BackupArchive(
            accounts: [
                claude("first", external: "uuid-one", reference: "x"),
                claude("second", external: "uuid-one/" + CreditAccount.shortDigest("org-two"), reference: "y"),
            ],
            credits: [], settings: settings,
            layouts: [WidgetPreset(id: layout, name: "Mine", accountIDs: ["second", "first"])])
        try await app.restoreBackup(archive, presets: presets)

        let accounts = try await app.repository.allUsage().map(\.account)
        XCTAssertEqual(accounts.count, 2)
        let restored = try XCTUnwrap(accounts.first)
        XCTAssertEqual(restored.externalAccountID, "uuid-one")
        XCTAssertFalse(restored.isCliProxy)
        XCTAssertEqual(accounts.last, synced)
        let stored = await app.settings()
        XCTAssertEqual(stored.pinnedAccountKeys, [synced.pinKey])
        XCTAssertEqual(stored.notifications.mutedAccountIDs, [restored.id])
        let layouts = try await presets.load()
        XCTAssertEqual(layouts.map(\.accountIDs), [[synced.id, restored.id]])

        // The server's other organization is the restored account.
        await world.set(files: [.one, two])
        let usage = try await app.refresh()
        XCTAssertEqual(Set(usage.map(\.account.id)), [restored.id, synced.id])
        XCTAssertEqual(usage.map(\.account.isCliProxy), [true, true])
    }

    /// A member of the one Codex workspace.
    private func codex(_ id: String, external: String = "workspace-one", email: String) -> ProviderAccount {
        ProviderAccount(
            id: id, provider: .codex, externalAccountID: external, email: email, displayName: nil, plan: nil,
            credentialReference: id, createdAt: now, lastSuccessfulSync: nil,
            attributes: ["chatgpt_account_id": "workspace-one"])
    }

    /// Join `restoredDigest` and `restoredMask` to one tier: the member with the digest fits both
    /// entries, and the server's accounts are added beside them.
    func testTwoRestoredMembersWithOneMaskAreBothTakenOver() async throws {
        for (plain, named) in [
            ("ada@example.test", "amy@example.test"), ("e\u{301}va@example.test", "e\u{301}la@example.test"),
        ] {
            let files = [plain, named].map { email in
                ServerFile(id: email == plain ? "one.json" : "two.json", stableID: "", email: email)
                    .with { $0.codexWorkspace = "workspace-one" }
            }
            let external = "workspace-one/" + CreditAccount.shortDigest(named)
            for listed in [files, files.reversed()] {
                let app = app()
                let archive = try BackupArchive(
                    accounts: [codex("plain", email: plain), codex("named", external: external, email: named)],
                    credits: [], settings: AppSettings(), layouts: [])
                try await app.restoreBackup(archive, presets: presets)
                let restored = await app.usage().map(\.account)
                XCTAssertEqual(restored.map(\.externalAccountID), ["workspace-one", external], plain)

                await world.set(files: listed)
                _ = try await app.cliProxy.connect(address: Self.address, key: cliProxyTestKey)
                let accounts = try await app.repository.allUsage().map(\.account)
                XCTAssertEqual(accounts.count, 2, plain)
                XCTAssertEqual(accounts.map(\.isCliProxy), [true, true], plain)
                let emails = restored.map { row in accounts.first { $0.id == row.id }?.email }
                XCTAssertEqual(emails, [plain, named], plain)
                try await app.cliProxy.removeServer()
            }
        }
    }

    /// Drop the step for `renamed` in `relative`: every restore makes a second entry. Drop the branch for
    /// other providers in `BackupRestore` and `relative`: the one of Devin makes none any more.
    func testARestoreFindsAnAccountStoredUnderItsAddress() async throws {
        let address = "ada@example.test"
        let cases: [(
            provider: ProviderID, external: String, attributes: [String: String], backup: String, ids: [String]
        )] = [
            (.claude, address, ["stableId": "uuid-one"], "uuid-one", ["local"]),
            (.claude, "uuid-one", [:], address, ["local"]),
            // The digest is that of the address itself, so it names no other organization.
            (.claude, "uuid-one", ["workspace": "org-one"], address + "/" + CreditAccount.shortDigest(address), ["local"]),
            // No server syncs these, so only the whole external id counts, as in their sign-in.
            (.devin, "user-one", [:], address, ["devin:" + address, "local"]), (.devin, address, [:], address, ["local"]),
        ]
        for (provider, external, attributes, backup, expected) in cases {
            let name = "\(provider.rawValue), \(external), \(backup)"
            let app = app()
            try await vault.save(OAuthCredentials(accessToken: "direct-access"), reference: "local")
            func account(_ id: String, _ external: String, _ attributes: [String: String] = [:]) -> ProviderAccount {
                ProviderAccount(
                    id: id, provider: provider, externalAccountID: external, email: address, displayName: nil,
                    plan: nil, credentialReference: id, createdAt: now, lastSuccessfulSync: nil, attributes: attributes)
            }
            try await app.repository.upsert(account("local", external, attributes))
            var settings = AppSettings()
            settings.notifications.mutedAccountIDs = ["away"]
            let archive = try BackupArchive(
                accounts: [account("away", backup)], credits: [], settings: settings, layouts: [])
            let report = try await app.restoreBackup(archive, presets: presets)
            let left = await ids(app)
            XCTAssertEqual(left, expected, name)
            XCTAssertEqual(report.settings.notifications.mutedAccountIDs, [expected[0]], name)
            for id in left { try await app.remove(id: id) }
        }
    }

    /// Break the `continue` for a layout in `BackupRestore`: the local layout is replaced by an empty one.
    func testALayoutWhoseAccountsWereAllLeftOutReplacesNothing() async throws {
        let app = app()
        try await vault.save(OAuthCredentials(accessToken: "direct-access"), reference: "bob")
        try await app.add(codex("bob", email: "bob@example.test"))
        let local = WidgetPreset(id: UUID().uuidString, name: "Here", accountIDs: ["bob"])
        try await presets.save([local])

        let empty = WidgetPreset(id: UUID().uuidString, name: "Empty", accountIDs: [])
        let archive = try BackupArchive(
            accounts: [codex("ada", email: "ada@example.test")], credits: [], settings: AppSettings(),
            layouts: [
                WidgetPreset(id: local.id, name: "There", accountIDs: ["ada"]),
                WidgetPreset(id: UUID().uuidString, name: "Only there", accountIDs: ["ada"]), empty,
            ])
        let report = try await app.restoreBackup(archive, presets: presets)
        XCTAssertEqual(report.leftOutCount, 1)
        let layouts = try await presets.load()
        XCTAssertEqual(layouts, [empty, local])
    }

    /// Take one code point before the stars in `CliProxySubject.mask`: the label says nothing, and the
    /// mute goes to the other member.
    func testARestoreReadsTheMaskOfAFirstLetterWithACombiningMark() async throws {
        let eva = "e\u{301}va@example.test"
        let app = app()
        var settings = AppSettings()
        settings.notifications.mutedAccountIDs = ["eva"]
        let archive = try BackupArchive(
            accounts: [codex("eva", email: eva)], credits: [], settings: settings, layouts: [])
        for (email, leftOut) in [("bob@example.test", 1), (eva, 0)] {
            try await vault.save(OAuthCredentials(accessToken: "direct-access"), reference: "holder")
            try await app.add(codex("holder", email: email))
            let report = try await app.restoreBackup(archive, presets: presets)
            XCTAssertEqual(report.leftOutCount, leftOut, email)
            XCTAssertEqual(report.settings.notifications.mutedAccountIDs, leftOut == 1 ? [] : ["holder"], email)
            let left = await ids(app)
            XCTAssertEqual(left, ["holder"], email)
            try await app.remove(id: "holder")
        }
    }

    /// Break `isAnotherAddress` in `holder`: the pin, the mute and the layout go to the other member.
    /// Refer to `accounts` instead of `placedIDs` in `BackupRestore`: the layout names wrong ones.
    func testARestoreLeavesOutAnotherMemberOfAWorkspaceAndNobodyElse() async throws {
        let app = app()
        try await vault.save(OAuthCredentials(accessToken: "direct-access"), reference: "bob")
        try await app.add(codex("bob", email: "bob@example.test"))
        try await addDirect(app)
        let before = try await app.repository.allUsage().map(\.account)

        let first = claude("first", external: "uuid-two", reference: "x")
        let ada = codex("ada", email: "ada@example.test")
        let last = claude("last", external: "uuid-one", reference: "y")
        var settings = AppSettings(pinnedAccountKeys: [ada.pinKey, last.pinKey])
        settings.notifications.mutedAccountIDs = [ada.id]
        settings.notifications.alertPolicy.accountOverrides = [ada.id: false, last.id: false]
        let archive = try BackupArchive(
            accounts: [first, ada, last], credits: [], settings: settings,
            layouts: [WidgetPreset(id: UUID().uuidString, name: "Mine", accountIDs: [last.id, ada.id, first.id])])
        let report = try await app.restoreBackup(archive, presets: presets)

        XCTAssertEqual(report.leftOutCount, 1)
        let after = try await app.repository.allUsage().map(\.account)
        XCTAssertEqual(after.count, 3)
        for account in before { XCTAssertTrue(after.contains(account), account.id) }
        let added = try XCTUnwrap(after.first { $0.externalAccountID == "uuid-two" })
        let kept = try XCTUnwrap(before.first { $0.externalAccountID == "uuid-one" })
        let stored = await app.settings()
        XCTAssertEqual(stored.pinnedAccountKeys, [kept.pinKey])
        XCTAssertEqual(stored.notifications.mutedAccountIDs, [])
        XCTAssertEqual(stored.notifications.alertPolicy.accountOverrides, [kept.id: false])
        let layouts = try await presets.load()
        XCTAssertEqual(layouts.map(\.accountIDs), [[kept.id, added.id]])
    }

    func testARestoreKeepsSyncedAndHiddenAccounts() async throws {
        let app = try await connected([.one, .two])
        await world.set(files: [.one])
        _ = try await app.refresh()
        let before = try await app.repository.allUsage()
        XCTAssertEqual(before.map(\.account.isCliProxyHidden).filter { $0 }.count, 1)
        let hidden = try XCTUnwrap(before.first(where: \.account.isCliProxyHidden)?.account)

        // One is the hidden account, one is new here.
        let archive = try BackupArchive(
            accounts: [claude("x", external: "uuid-two", reference: "x"), claude("y", external: "uuid-three", reference: "y")],
            credits: [], settings: AppSettings(pinnedAccountKeys: ["x"]), layouts: [])

        // The layouts cannot be written, so the journal takes everything back.
        let unwritable = WidgetPresetStore(fileURL: directory.appendingPathComponent("missing/layouts.json"))
        let failing = try BackupArchive(
            accounts: [claude("x", external: "uuid-two", reference: "x"), claude("y", external: "uuid-three", reference: "y")],
            credits: [], settings: AppSettings(),
            layouts: [WidgetPreset(id: UUID().uuidString, name: "Mine", accountIDs: ["x"])])
        do {
            try await app.restoreBackup(failing, presets: unwritable)
            XCTFail("The folder is missing")
        } catch { XCTAssertTrue(error is CocoaError, "\(error)") }
        let rolledBack = try await app.repository.allUsage()
        XCTAssertEqual(rolledBack, before)

        try await app.restoreBackup(archive, presets: presets)
        let after = try await app.repository.allUsage()
        XCTAssertEqual(after.count, 3)
        for row in before { XCTAssertTrue(after.contains(row), row.account.id) }
        let settings = await app.settings()
        XCTAssertEqual(settings.pinnedAccountKeys, [hidden.pinKey])

        // The restored one has no sign-in, so the server's account takes it over.
        let restored = try XCTUnwrap(after.first { !$0.account.isCliProxy }?.account)
        await world.set(files: [.one, ServerFile(id: "three.json", stableID: "uuid-three", email: "eve@example.test")])
        let usage = try await app.refresh()
        XCTAssertEqual(usage.first { $0.account.id == restored.id }?.account.isCliProxy, true)
        XCTAssertEqual(usage.count, 2)
    }
}
