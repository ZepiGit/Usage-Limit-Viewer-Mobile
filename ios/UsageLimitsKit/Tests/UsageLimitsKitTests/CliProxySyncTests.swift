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

/// One Claude file on the server.
private struct ServerFile: Sendable {
    var id: String
    var stableID: String
    var organization = "org-one"
    var email = "ada@example.test"
    var disabled = false
    var needsSignIn = false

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
    var listHold: Hold?
    var usageHold: Hold?
    private(set) var lists = 0
    private(set) var calls: [String] = []
    private(set) var directRequests: [(url: String, authorization: String?)] = []

    func set(files: [ServerFile]) { self.files = files }
    func set(status: Int?, body: String = "") { (self.status, errorBody) = (status, body) }
    func set(direct: ServerFile) { self.direct = direct }
    func hold(list: Hold? = nil, usage: Hold? = nil) { (listHold, usageHold) = (list, usage) }

    private static func json(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    private static func profile(_ file: ServerFile) throws -> String {
        try json(["account": ["uuid": file.stableID, "email": file.email], "organization": ["uuid": file.organization]])
    }

    private static let usage = #"{"five_hour":{"utilization":21.0},"seven_day":{"utilization":63.0}}"#

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let reply: (status: Int?, body: String)
        if url.host != "proxy.example.test" {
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
            if !isProfile { try await usageHold?.connection() }
            let body = try isProfile ? Self.profile(file) : Self.usage
            reply = (200, try Self.json(["status_code": 200, "body": body]))
        }
        guard let status = reply.status, let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])
        else { throw URLError(.cannotConnectToHost) }
        return (Data(reply.body.utf8), response)
    }

    private func list() throws -> String {
        var entries: [[String: Any]] = files.map { file in
            ["id": file.id, "type": "claude", "auth_index": file.id, "email": file.email,
             "disabled": file.disabled, "requires_sign_in": file.needsSignIn]
        }
        entries.append(["id": "key.json", "type": "gemini", "disabled": false])
        return try Self.json(["files": entries])
    }

    private func answerDirectly(_ request: URLRequest, url: String) throws -> (status: Int?, body: String) {
        directRequests.append((url, request.value(forHTTPHeaderField: "Authorization")))
        switch url {
        case ProviderEndpoints.Claude.tokenURL: return (200, #"{"access_token":"direct-access","expires_in":3600}"#)
        case ProviderEndpoints.Claude.profileURL: return (200, try Self.profile(direct))
        default: return (200, Self.usage)
        }
    }
}

/// Records what is read and can refuse to save a sign-in.
private actor Vault: CredentialStore {
    struct Refused: Error {}
    private var stored: [String: OAuthCredentials] = [:]
    private(set) var loads: [String] = []
    private var refusesSaves = false

    func refuseSaves() { refusesSaves = true }
    func forgetLoads() { loads = [] }

    func load(reference: String) async throws -> OAuthCredentials? {
        loads.append(reference)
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
    func delete(reference: String) async throws { stored[reference] = nil }
    func removeAll() async throws { stored = [:] }
    func allReferences() async throws -> [String] { stored.keys.sorted() }
}

final class CliProxySyncTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_757_000_000)
    private var directory: URL!
    private var world: World!
    private var vault: Vault!
    private static let address = "https://proxy.example.test"

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("cliproxy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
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
            directory: directory, credentials: vault, transport: world, presets: presets, now: { [now] in now })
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
            let hidden = await app.hiddenPinKeys()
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

    // MARK: The key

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
    /// Break the generation comparison in `CliProxyStateStore.record`: the outcome is stored. Break
    /// both in `identify` and `reconcile`: the account is hidden.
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

    /// Break the generation comparison in `CliProxySink.record`: the reading is stored.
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

    /// Break `async let` in `refresh` by awaiting the server first: there is no reading yet.
    func testADirectAccountIsReadWhileTheServerHangs() async throws {
        let app = try await connected([.two])
        try await addDirect(app, attributes: ["workspace": "org-one"])
        let hold = Hold()
        await world.hold(list: hold)
        try await SerialScheduling.run {
            let pass = Task { _ = try await app.refresh() }
            await SerialScheduling.settle()
            let usage = await app.usage().first { $0.account.id == "claude:uuid-one" }
            XCTAssertEqual(usage?.snapshot?.windows.count, 2)
            await hold.open()
            try await pass.value
        }
    }

    @MainActor private final class Flag { var isSet = false }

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
        let hidden = await app.hiddenPinKeys()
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

    // MARK: Files

    func testTheWidgetFileAndTheAccountFile() async throws {
        let app = try await connected([.one, .two])
        await world.set(files: [.one])
        _ = try await app.refresh()

        let widget = try String(
            contentsOf: directory.appendingPathComponent(GlanceSnapshotCodec.fileName), encoding: .utf8)
        XCTAssertEqual(GlanceSnapshotCodec.read(fromDirectory: directory).accounts.count, 1)
        XCTAssertFalse(widget.lowercased().contains("cliproxy"))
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

    func testAReorderKeepsThePlaceOfAHiddenAccount() async throws {
        let app = app()
        // Equally old, so they start in the order of their ids.
        try await app.repository.upsert(claude("a", external: "a", reference: "a"))
        try await app.repository.upsert(claude(
            "m", external: "cliproxy:m", reference: "cliproxy:none",
            attributes: ["source": "cliproxy", "cliproxyHidden": "true"]))
        try await app.repository.upsert(claude("z", external: "z", reference: "z"))
        try await app.repository.reorder(ids: ["z", "a"])
        let all = try await app.repository.allUsage().map(\.account.id)
        XCTAssertEqual(all, ["z", "m", "a"])
        let shown = await ids(app)
        XCTAssertEqual(shown, ["z", "a"])
    }
}
