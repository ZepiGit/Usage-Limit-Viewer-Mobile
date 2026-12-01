import XCTest
@testable import UsageLimitsKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A 403 on a usage read refuses a sign-in that still works: Kimi answers `403 access_terminated`
/// until it admits the app, and renewing the token cannot change that. Reading it as an expired
/// sign-in spent a token rotation on every sync and told the user to reconnect a healthy account.
final class ForbiddenUsageReadTests: XCTestCase {

    /// Answers the usage endpoint with one status and the token endpoint with a fresh pair,
    /// counting the renewals that reach it.
    private actor Transport: HTTPTransport {
        let usageStatus: Int
        private(set) var renewals = 0

        init(usageStatus: Int) { self.usageStatus = usageStatus }

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let url = request.url ?? URL(string: "https://example.invalid")!
            if url.path.hasSuffix("/oauth/token") {
                renewals += 1
                let body = #"{"access_token":"access-2","refresh_token":"refresh-2","expires_in":3600}"#
                return (Data(body.utf8), HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!)
            }
            return (Data("{}".utf8), HTTPURLResponse(
                url: url, statusCode: usageStatus, httpVersion: "HTTP/1.1", headerFields: [:])!)
        }
    }

    private let now = Date(timeIntervalSince1970: 1_757_000_000)
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("forbidden-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Syncs a Kimi OAuth account that already holds a reading while the usage endpoint answers
    /// `usageStatus`, and returns what was stored and how many renewals were sent.
    /// `earlierFailure` is a failure recorded on top of that reading before the sync.
    private func sync(
        usageStatus: Int, earlierFailure: String? = nil
    ) async throws -> (snapshot: UsageSnapshot?, renewals: Int) {
        let repository = AccountRepository(directory: directory, fileName: "accounts-\(usageStatus).json")
        try await repository.upsert(ProviderAccount(
            id: "kimi", provider: .kimi, externalAccountID: "ext-kimi", email: nil, displayName: nil,
            plan: nil, credentialReference: "ref-kimi", createdAt: now, lastSuccessfulSync: nil))
        let accounts = await repository.accounts()
        let account = try XCTUnwrap(accounts.first)
        let earlier = UsageWindow(
            id: "kimi-weekly", label: "Weekly", category: .weekly, usedPercent: 40,
            periodSeconds: 604_800, resetAt: now.addingTimeInterval(86_400), exhausted: false)
        try await repository.record(
            .success(accountID: account.id, result: UsageResult(windows: [earlier])),
            at: now.addingTimeInterval(-3_600))
        if let earlierFailure {
            try await repository.record(
                .failure(accountID: account.id, message: earlierFailure), at: now.addingTimeInterval(-1_800))
        }

        let transport = Transport(usageStatus: usageStatus)
        let http = UsageHTTPClient(transport: transport, maxRetries: 0, now: { [now] in now })
        // No expiry, so only the provider's answer can start a renewal.
        let credentials = OAuthCredentials(
            accessToken: "access-1", refreshToken: "refresh-1", providerData: ["region": "intl"])
        _ = try await SyncEngine(
            providers: ["kimi": KimiClient(httpClient: http)],
            credentials: InMemoryCredentialStore(credentials: ["ref-kimi": credentials]),
            sink: RepositorySink(repository: repository),
            now: { [now] in now }
        ).sync(accounts: [account])

        let snapshot = await repository.usage().first?.snapshot
        let renewals = await transport.renewals
        return (snapshot, renewals)
    }

    func testARefusedReadStoresAccessDeniedKeepsTheReadingAndRenewsNothing() async throws {
        let (snapshot, renewals) = try await sync(usageStatus: 403)

        XCTAssertEqual(renewals, 0, "a refused read must not spend a token rotation")
        XCTAssertEqual(snapshot?.errorMessage, "Access denied for this account")
        XCTAssertEqual(snapshot?.status, .failed)
        XCTAssertEqual(snapshot?.windows.map(\.usedPercent), [40], "the last reading stays on the card")
        XCTAssertNotEqual(snapshot?.connectionStatus, .reconnectRequired)
    }

    func testARefusedReadClearsTheReconnectAnEarlierBuildStoredForTheSameRefusal() async throws {
        // An earlier build read every 403 as an expired sign-in and cached the reconnect state.
        // The same refusal now must not leave "Reconnect" offered for an account it cannot fix.
        let (snapshot, _) = try await sync(
            usageStatus: 403, earlierFailure: NotificationEvaluator.signInExpiredMessage)

        XCTAssertEqual(snapshot?.errorMessage, "Access denied for this account")
        XCTAssertNotEqual(snapshot?.connectionStatus, .reconnectRequired)
        XCTAssertEqual(snapshot?.windows.map(\.usedPercent), [40])
    }

    /// Meta's quota read and its key mint, the renewal, post to one URL; the body tells them apart.
    private struct MetaTransport: HTTPTransport {
        let quotaStatus: Int
        let mintStatus: Int

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let url = request.url ?? URL(string: "https://example.invalid")!
            let minting = request.httpBody.map { String(decoding: $0, as: UTF8.self).contains("dca_token") } ?? false
            return (Data("{}".utf8), HTTPURLResponse(
                url: url, statusCode: minting ? mintStatus : quotaStatus, httpVersion: "HTTP/1.1", headerFields: [:])!)
        }
    }

    func testARenewalRefusedWithForbiddenKeepsTheReconnectALostSignInAskedFor() async throws {
        // Meta's key mint answers 403 as a refused request, not as a refused credential. A
        // refused renewal says the grant is dead, so it must not read as access denied, which
        // clears the reconnect an earlier failure asked for.
        let repository = AccountRepository(directory: directory, fileName: "accounts-meta.json")
        try await repository.upsert(ProviderAccount(
            id: "meta", provider: .meta, externalAccountID: "ext-meta", email: nil, displayName: nil,
            plan: nil, credentialReference: "ref-meta", createdAt: now, lastSuccessfulSync: nil))
        let accounts = await repository.accounts()
        let account = try XCTUnwrap(accounts.first)
        try await repository.record(
            .failure(accountID: account.id, message: NotificationEvaluator.signInExpiredMessage),
            at: now.addingTimeInterval(-1_800))

        let http = UsageHTTPClient(
            transport: MetaTransport(quotaStatus: 401, mintStatus: 403), maxRetries: 0, now: { [now] in now })
        let credentials = OAuthCredentials(accessToken: "key-1", providerData: ["dca_token": "dca-1", "api_key": "key-1"])
        _ = try await SyncEngine(
            providers: [ProviderID.meta.rawValue: MetaClient(httpClient: http, now: { [now] in now })],
            credentials: InMemoryCredentialStore(credentials: ["ref-meta": credentials]),
            sink: RepositorySink(repository: repository),
            now: { [now] in now }
        ).sync(accounts: [account])

        let snapshot = await repository.usage().first?.snapshot
        XCTAssertEqual(snapshot?.connectionStatus, .reconnectRequired)
        XCTAssertEqual(snapshot?.errorMessage, NotificationEvaluator.signInExpiredMessage)
    }

    func testARejectedSignInStillRenewsOnce() async throws {
        let (snapshot, renewals) = try await sync(usageStatus: 401)

        XCTAssertEqual(renewals, 1)
        XCTAssertEqual(snapshot?.errorMessage, NotificationEvaluator.signInExpiredMessage)
        XCTAssertEqual(snapshot?.connectionStatus, .reconnectRequired)
    }
}
