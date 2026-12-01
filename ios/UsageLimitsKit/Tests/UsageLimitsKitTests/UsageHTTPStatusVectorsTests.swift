import XCTest
@testable import UsageLimitsKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What a usage read does with 401, 403, 429 and 5xx, proven against the vector file
/// `UsageHttpStatusVectorsTest.kt` reads too: the failure the client raises, how many renewals
/// the engine spends on it, and what the failed reading stores. It also pins which failure an
/// xAI read reports when both of its billing routes fail.
final class UsageHTTPStatusVectorsTests: XCTestCase {

    private struct VectorFile: Decodable {
        let description: String
        let cases: [Vector]
        let xaiRoutes: [XaiRoute]
        let sequences: [StatusSequence]

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["description", "cases", "xaiRoutes", "sequences"])
            let c = try decoder.container(keyedBy: Keys.self)
            description = try c.decode(String.self, forKey: Keys("description"))
            cases = try c.decode([Vector].self, forKey: Keys("cases"))
            xaiRoutes = try c.decode([XaiRoute].self, forKey: Keys("xaiRoutes"))
            sequences = try c.decode([StatusSequence].self, forKey: Keys("sequences"))
        }
    }

    private struct StatusSequence: Decodable {
        let name: String
        let statuses: [Int]
        let reconnect: Bool
        let message: Messages

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "statuses", "reconnect", "message"])
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: Keys("name"))
            statuses = try c.decode([Int].self, forKey: Keys("statuses"))
            reconnect = try c.decode(Bool.self, forKey: Keys("reconnect"))
            message = try c.decode(Messages.self, forKey: Keys("message"))
        }
    }

    private struct Vector: Decodable {
        let name: String
        let status: Int
        let kind: String
        let renewals: Int
        let reconnect: Bool
        let pauseSeconds: TimeInterval?
        let message: Messages

        init(from decoder: Decoder) throws {
            try requireExactKeys(
                decoder, ["name", "status", "kind", "renewals", "reconnect", "pauseSeconds", "message"])
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: Keys("name"))
            status = try c.decode(Int.self, forKey: Keys("status"))
            kind = try c.decode(String.self, forKey: Keys("kind"))
            renewals = try c.decode(Int.self, forKey: Keys("renewals"))
            reconnect = try c.decode(Bool.self, forKey: Keys("reconnect"))
            pauseSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: Keys("pauseSeconds"))
            message = try c.decode(Messages.self, forKey: Keys("message"))
        }
    }

    private struct XaiRoute: Decodable {
        let name: String
        let credits: Int
        let billing: Int
        let kind: String

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "credits", "billing", "kind"])
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: Keys("name"))
            credits = try c.decode(Int.self, forKey: Keys("credits"))
            billing = try c.decode(Int.self, forKey: Keys("billing"))
            kind = try c.decode(String.self, forKey: Keys("kind"))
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

    /// Answers each request with the status `status` gives for its URL.
    private struct Transport: HTTPTransport {
        let status: @Sendable (String) -> Int

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let url = request.url ?? URL(string: "https://example.invalid")!
            let response = HTTPURLResponse(
                url: url, statusCode: status(url.absoluteString), httpVersion: "HTTP/1.1", headerFields: [:])!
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

    private static func parse(_ data: Data) throws -> VectorFile {
        let vectors = try SharedVectors.parse(VectorFile.self, from: data)
        guard !vectors.cases.isEmpty else { throw VectorFileError(description: "the usage status vector file holds no cases") }
        guard !vectors.xaiRoutes.isEmpty else {
            throw VectorFileError(description: "the usage status vector file holds no xAI route cases")
        }
        guard !vectors.sequences.isEmpty else {
            throw VectorFileError(description: "the usage status vector file holds no sequences")
        }
        return vectors
    }

    private static let file = SharedVectors.file("usage-http-status.json")

    func testEveryStatusIsClassifiedRenewedAndStoredAsBothPlatformsAgree() async throws {
        let credentials = OAuthCredentials(accessToken: "synthetic-ollama-key")
        for vector in try Self.parse(Data(contentsOf: Self.file)).cases {
            // No retries, so a 429 or a 5xx answers at once instead of after a real backoff.
            let status = vector.status
            let http = UsageHTTPClient(transport: Transport { _ in status }, maxRetries: 0, now: { [now] in now })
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
            let pausedUntil = await repository.automaticSyncNotBefore(accountID: saved.id)
            XCTAssertEqual(renewals, vector.renewals, "\(vector.name): renewals")
            XCTAssertEqual(
                pausedUntil, vector.pauseSeconds.map { now.timeIntervalSince1970 + $0 }, "\(vector.name): pause")
            XCTAssertEqual(stored?.errorMessage, vector.message.ios, "\(vector.name): message")
            XCTAssertEqual(stored?.connectionStatus == .reconnectRequired, vector.reconnect, "\(vector.name): reconnect")
        }
    }

    func testWhenBothXaiBillingRoutesFailTheReadReportsTheFailureBothPlatformsAgreeOn() async throws {
        for route in try Self.parse(Data(contentsOf: Self.file)).xaiRoutes {
            let credits = route.credits
            let billing = route.billing
            // The credits route is the billing URL with a `format=credits` query.
            let transport = Transport { url in url.contains("format=credits") ? credits : billing }
            let http = UsageHTTPClient(transport: transport, maxRetries: 0, now: { [now] in now })
            var raised: String?
            do {
                _ = try await XaiClient(httpClient: http, now: { [now] in now })
                    .fetchUsage(credentials: OAuthCredentials(accessToken: "synthetic-xai-token"), attributes: [:])
            } catch {
                raised = Self.kind(error)
            }
            XCTAssertEqual(raised, route.kind, route.name)
        }
    }

    func testSuccessiveFailuresLeaveTheConnectionStateBothPlatformsAgreeOn() async throws {
        for (index, sequence) in try Self.parse(Data(contentsOf: Self.file)).sequences.enumerated() {
            // One register and one credential across the syncs, as on a device.
            let account = ProviderAccount(
                id: "ollama-sequence", provider: .ollama, externalAccountID: "ext-ollama",
                email: nil, displayName: nil, plan: nil, credentialReference: "ref-ollama-sequence",
                createdAt: now, lastSuccessfulSync: nil)
            let repository = AccountRepository(directory: directory, fileName: "sequence-\(index).json")
            try await repository.upsert(account)
            let accounts = await repository.accounts()
            let saved = try XCTUnwrap(accounts.first)
            let credentials = InMemoryCredentialStore(
                credentials: [account.credentialReference: OAuthCredentials(accessToken: "synthetic-ollama-key")])
            for status in sequence.statuses {
                let http = UsageHTTPClient(transport: Transport { _ in status }, maxRetries: 0, now: { [now] in now })
                _ = try await SyncEngine(
                    providers: ["ollama": OllamaClient(httpClient: http)],
                    credentials: credentials,
                    sink: RepositorySink(repository: repository),
                    now: { [now] in now }
                ).sync(accounts: [saved])
            }

            let stored = await repository.usage().first?.snapshot
            XCTAssertEqual(stored?.errorMessage, sequence.message.ios, "\(sequence.name): message")
            XCTAssertEqual(
                stored?.connectionStatus == .reconnectRequired, sequence.reconnect, "\(sequence.name): reconnect")
        }
    }

    func testAnUnknownKeyFailsTheSuiteInsteadOfSkippingTheCase() {
        let renamed = """
            {"description": "", "cases": [{"name": "x", "status": 403, "kind": "forbidden", "renewals": 0,
              "reconnect": false, "pauseSeconds": null, "message": {"android": "a", "ios": "a"}, "retries": 0}],
             "xaiRoutes": [{"name": "x", "credits": 503, "billing": 403, "kind": "forbidden"}],
             "sequences": [{"name": "x", "statuses": [401, 403], "reconnect": false, "message": {"android": "a", "ios": "a"}}]}
            """
        XCTAssertThrowsError(try Self.parse(Data(renamed.utf8)))
    }

    func testAnEmptyFileOrAnEmptyCaseListFailsTheSuite() {
        XCTAssertThrowsError(try Self.parse(Data()))
        XCTAssertThrowsError(try Self.parse(
            Data(#"{"description": "", "cases": [], "xaiRoutes": [], "sequences": []}"#.utf8)))
    }
}
