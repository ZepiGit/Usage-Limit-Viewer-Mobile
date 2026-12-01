import XCTest
@testable import UsageLimitsKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A Devin status that parses but states no quota window.
///
/// Recorded as a success, such a read replaced the account's last windows with none, so the card
/// lost its figures under an OK status. It is a failed read, and a failed read keeps the previous
/// readings and their original age, as on Android.
final class DevinReadWithoutWindowsTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_757_000_000)
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("devin-without-windows-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Answers every request with the same status body.
    private actor Transport: HTTPTransport {
        let body: String

        init(body: String) { self.body = body }

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://example.invalid")!,
                statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
            return (Data(body.utf8), response)
        }
    }

    func testAStatusWithoutQuotaWindowsKeepsTheAccountsPreviousWindows() async throws {
        let repository = AccountRepository(directory: directory)
        try await repository.upsert(ProviderAccount(
            id: "devin-a",
            provider: .devin,
            externalAccountID: "user-123",
            email: "devin@example.test",
            displayName: nil,
            plan: "Pro",
            credentialReference: "ref-devin-a",
            createdAt: Date(timeIntervalSince1970: 0),
            lastSuccessfulSync: nil))
        let previous = UsageWindow(
            id: "devin-daily", label: "Daily", category: .other,
            usedPercent: 46, periodSeconds: 86_400,
            resetAt: now.addingTimeInterval(3_600), exhausted: false)
        try await repository.record(
            .success(accountID: "devin-a", result: UsageResult(windows: [previous])), at: now)

        // The seat answers with a plan but neither percentage nor reset stamp.
        let body = #"{"userStatus":{"email":"devin@example.test","planStatus":{"planInfo":{"planName":"Pro"}}}}"#
        let client = DevinClient(httpClient: UsageHTTPClient(
            transport: Transport(body: body), maxRetries: 0, now: { [now] in now }))
        let engine = SyncEngine(
            providers: [ProviderID.devin.rawValue: client],
            credentials: InMemoryCredentialStore(
                credentials: ["ref-devin-a": OAuthCredentials(accessToken: "devin-test")]),
            sink: RepositorySink(repository: repository),
            now: { [now] in now.addingTimeInterval(3_600) })
        let accounts = await repository.accounts()
        _ = try await engine.sync(accounts: accounts)

        let snapshot = await repository.usage().first?.snapshot
        XCTAssertEqual(snapshot?.status, .failed)
        XCTAssertEqual(snapshot?.windows.map(\.id), ["devin-daily"])
        XCTAssertEqual(snapshot?.windows.first?.usedPercent, 46)
        XCTAssertEqual(snapshot?.fetchedAt, now, "the kept reading keeps its original age")
    }
}
