import XCTest
@testable import UsageLimitsKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What a usage read does with 401, 403, 429 and 5xx, proven against the vector file
/// `UsageHttpStatusVectorsTest.kt` reads too: the failure the client raises, whether the engine
/// spends a renewal on it, and what the failed reading stores.
final class UsageHTTPStatusVectorsTests: XCTestCase {

    private struct VectorFile: Decodable {
        let description: String
        let cases: [Vector]

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["description", "cases"])
            let c = try decoder.container(keyedBy: Keys.self)
            description = try c.decode(String.self, forKey: Keys("description"))
            cases = try c.decode([Vector].self, forKey: Keys("cases"))
        }
    }

    private struct Vector: Decodable {
        let name: String
        let status: Int
        let kind: String
        let renews: Bool
        let reconnect: Bool
        let message: Messages

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "status", "kind", "renews", "reconnect", "message"])
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: Keys("name"))
            status = try c.decode(Int.self, forKey: Keys("status"))
            kind = try c.decode(String.self, forKey: Keys("kind"))
            renews = try c.decode(Bool.self, forKey: Keys("renews"))
            reconnect = try c.decode(Bool.self, forKey: Keys("reconnect"))
            message = try c.decode(Messages.self, forKey: Keys("message"))
        }
    }

    private struct Messages: Decodable {
        let android: String
        let ios: String

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["android", "ios"])
            let c = try decoder.container(keyedBy: Keys.self)
            android = try c.decode(String.self, forKey: Keys("android"))
            ios = try c.decode(String.self, forKey: Keys("ios"))
        }
    }

    /// Answers every request with one status.
    private struct Transport: HTTPTransport {
        let status: Int

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://example.invalid")!,
                statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!
            return (Data("{}".utf8), response)
        }
    }

    /// The real Ollama client, counting the renewals the engine asks of it.
    private struct CountingRenewals: SyncProvider {
        actor Counter {
            private(set) var renewals = 0
            func count() { renewals += 1 }
        }

        let inner: OllamaClient
        let counter = Counter()
        var providerID: String { inner.providerID }

        func fetchUsage(credentials: OAuthCredentials, attributes: [String: String]) async throws -> UsageResult {
            try await inner.fetchUsage(credentials: credentials, attributes: attributes)
        }

        func refresh(credentials: OAuthCredentials) async throws -> OAuthCredentials {
            await counter.count()
            return try await inner.refresh(credentials: credentials)
        }
    }

    private let now = Date(timeIntervalSince1970: 1_757_000_000)
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("usage-status-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func kind(_ error: Error) -> String {
        guard let providerError = error as? ProviderError else { return String(describing: error) }
        switch providerError {
        case .unauthorised: return "unauthorized"
        case .forbidden: return "forbidden"
        case .rateLimited: return "rateLimited"
        case .noData: return "unavailable"
        case .malformedPayload: return "malformedPayload"
        }
    }

    private static func parse(_ data: Data) throws -> [Vector] {
        let vectors = try SharedVectors.parse(VectorFile.self, from: data).cases
        guard !vectors.isEmpty else { throw VectorFileError(description: "the usage status vector file holds no cases") }
        return vectors
    }

    private static let file = SharedVectors.file("usage-http-status.json")

    func testEveryStatusIsClassifiedRenewedAndStoredAsBothPlatformsAgree() async throws {
        let credentials = OAuthCredentials(accessToken: "synthetic-ollama-key")
        for vector in try Self.parse(Data(contentsOf: Self.file)) {
            // No retries, so a 429 or a 5xx answers at once instead of after a real backoff.
            let http = UsageHTTPClient(transport: Transport(status: vector.status), maxRetries: 0, now: { [now] in now })
            let client = OllamaClient(httpClient: http)
            var raised: String?
            do {
                _ = try await client.fetchUsage(credentials: credentials, attributes: [:])
            } catch {
                raised = Self.kind(error)
            }
            XCTAssertEqual(raised, vector.kind, "\(vector.name): kind")

            let account = ProviderAccount(
                id: "ollama-\(vector.status)", provider: .ollama, externalAccountID: "ext-ollama",
                email: nil, displayName: nil, plan: nil, credentialReference: "ref-ollama-\(vector.status)",
                createdAt: now, lastSuccessfulSync: nil)
            let repository = AccountRepository(directory: directory, fileName: "accounts-\(vector.status).json")
            try await repository.upsert(account)
            // The stored instance, which the sink checks before it records an outcome.
            let accounts = await repository.accounts()
            let saved = try XCTUnwrap(accounts.first)
            let counting = CountingRenewals(inner: client)
            _ = try await SyncEngine(
                providers: ["ollama": counting],
                credentials: InMemoryCredentialStore(credentials: [account.credentialReference: credentials]),
                sink: RepositorySink(repository: repository),
                now: { [now] in now }
            ).sync(accounts: [saved])

            let stored = await repository.usage().first?.snapshot
            let renewals = await counting.counter.renewals
            XCTAssertEqual(renewals > 0, vector.renews, "\(vector.name): renews")
            XCTAssertEqual(stored?.errorMessage, vector.message.ios, "\(vector.name): message")
            XCTAssertEqual(stored?.connectionStatus == .reconnectRequired, vector.reconnect, "\(vector.name): reconnect")
        }
    }

    func testAnUnknownKeyFailsTheSuiteInsteadOfSkippingTheCase() {
        let renamed = """
            {"description": "", "cases": [{"name": "x", "status": 403, "kind": "forbidden", "renews": false,
              "reconnect": false, "message": {"android": "a", "ios": "a"}, "retries": 0}]}
            """
        XCTAssertThrowsError(try Self.parse(Data(renamed.utf8)))
    }

    func testAnEmptyFileOrAnEmptyCaseListFailsTheSuite() {
        XCTAssertThrowsError(try Self.parse(Data()))
        XCTAssertThrowsError(try Self.parse(Data(#"{"description": "", "cases": []}"#.utf8)))
    }
}
