import XCTest
@testable import UsageLimitsKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Which account a pasted credit key is filed under: the ids shared with Android, and the add
/// path keeping one account per team without losing accounts filed before teams counted.
final class CreditAccountIdentityTests: XCTestCase {
    private struct VectorFile: Decodable {
        let cases: [Vector]

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["description", "schema", "cases"])
            let values = try decoder.container(keyedBy: Keys.self)
            _ = try values.decode(String.self, forKey: Keys("description"))
            _ = try values.decode(String.self, forKey: Keys("schema"))
            cases = try values.decode([Vector].self, forKey: Keys("cases"))
            guard !cases.isEmpty else { throw VectorFileError(description: "credit identity cases must be nonempty") }
        }
    }

    private struct Vector: Decodable {
        let name: String
        let provider: String
        let key: String
        let region: String?
        let teamID: String?
        let expected: String

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "provider", "key", "region", "teamId", "expected"])
            let values = try decoder.container(keyedBy: Keys.self)
            name = try values.decode(String.self, forKey: Keys("name"))
            provider = try values.decode(String.self, forKey: Keys("provider"))
            key = try values.decode(String.self, forKey: Keys("key"))
            region = try values.decodeIfPresent(String.self, forKey: Keys("region"))
            teamID = try values.decodeIfPresent(String.self, forKey: Keys("teamId"))
            expected = try values.decode(String.self, forKey: Keys("expected"))
        }
    }

    func testCreditAccountIDsMatchTheIDsSharedWithAndroid() throws {
        let data = try Data(contentsOf: SharedVectors.file("credit-account-identity.json"))
        for vector in try SharedVectors.parse(VectorFile.self, from: data).cases {
            let provider = try XCTUnwrap(CreditProviderID(rawValue: vector.provider), vector.name)
            let region = try vector.region.map { try XCTUnwrap(ProviderRegion(rawValue: $0), vector.name) } ?? .intl
            XCTAssertEqual(
                CreditAccount.accountID(provider: provider, key: vector.key, region: region, teamID: vector.teamID),
                vector.expected, vector.name)
        }
    }

    func testAnUnknownKeyAnEmptyFileAndAnEmptyCaseListFail() {
        let unknown = #"{"description":"","schema":"","cases":[{"name":"n","provider":"xai","key":"k","region":null,"teamId":null,"expected":"e","team":"t"}]}"#
        XCTAssertThrowsError(try SharedVectors.parse(VectorFile.self, from: Data(unknown.utf8)))
        XCTAssertThrowsError(try SharedVectors.parse(VectorFile.self, from: Data()))
        XCTAssertThrowsError(try SharedVectors.parse(
            VectorFile.self, from: Data(#"{"description":"","schema":"","cases":[]}"#.utf8)))
    }

    // MARK: - The add path

    private let now = Date(timeIntervalSince1970: 1_757_000_000)
    private let balance = #"{"total":{"val":"-1000"}}"#
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("credit-identity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Answers every request with one body: a typed xAI team id goes straight to the ledger.
    private struct Transport: HTTPTransport {
        let body: String

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://example.invalid")!,
                statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
            return (Data(body.utf8), response)
        }
    }

    private func container(_ store: InMemoryCredentialStore) -> UsageLimitsContainer {
        UsageLimitsContainer(
            directory: directory, credentials: store, transport: Transport(body: balance), now: { [now] in now })
    }

    func testOneOrganisationKeyAddedForTwoTeamsIsTwoAccountsAndBothSurvive() async throws {
        let store = InMemoryCredentialStore()
        let subject = container(store)
        let a = try await subject.addCreditAccount(provider: .xai, key: "mk-org", label: "Team A", teamID: "team-a")
        let b = try await subject.addCreditAccount(provider: .xai, key: "mk-org", label: "Team B", teamID: "team-b")

        XCTAssertNotEqual(a.id, b.id)
        let entries = await subject.credits()
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: entries.map { ($0.account.teamID ?? "", $0.account.label) }),
            ["team-a": "Team A", "team-b": "Team B"])
        XCTAssertTrue(entries.allSatisfy { $0.snapshot != nil })
        let keyA = try await store.load(reference: a.credentialReference)
        let keyB = try await store.load(reference: b.credentialReference)
        XCTAssertEqual(keyA?.accessToken, "mk-org")
        XCTAssertEqual(keyB?.accessToken, "mk-org")
    }

    func testTheSameKeyAndTeamPastedAgainUpdatesTheOneAccount() async throws {
        let subject = container(InMemoryCredentialStore())
        let first = try await subject.addCreditAccount(provider: .xai, key: "mk-org", teamID: "team-a")
        let second = try await subject.addCreditAccount(provider: .xai, key: "mk-org", label: "Renamed", teamID: " team-a ")

        XCTAssertEqual(first.id, second.id)
        let entries = await subject.credits()
        XCTAssertEqual(entries.map(\.account.label), ["Renamed"])
    }

    func testAnAccountFiledUnderTheKeyDigestFromBeforeTeamsCountedIsStillFound() async throws {
        // The id every iOS credit account had before: credit-<provider>-key-<FNV-1a 64 of
        // "mk-org" in unpadded hex>, worked out with a separate script.
        let legacy = "credit-xai-key-a7589b975507c3a2"
        let store = InMemoryCredentialStore()
        try await CreditRepository(directory: directory).upsert(CreditAccount(
            id: legacy, provider: .xai, label: "Team A", credentialReference: "credit:\(legacy)",
            attributes: [CreditAccount.teamIDKey: "team-a"], createdAt: Date(timeIntervalSince1970: 1)))
        try await store.save(
            OAuthCredentials(accessToken: "mk-org", refreshToken: nil, idToken: nil, expiresAt: nil, providerData: [:]),
            reference: "credit:\(legacy)")
        let subject = container(store)

        let again = try await subject.addCreditAccount(provider: .xai, key: "mk-org", label: "Renamed", teamID: "team-a")
        XCTAssertEqual(again.id, legacy)
        XCTAssertEqual(again.credentialReference, "credit:\(legacy)")
        XCTAssertEqual(again.createdAt, Date(timeIntervalSince1970: 1))

        let other = try await subject.addCreditAccount(provider: .xai, key: "mk-org", teamID: "team-b")
        XCTAssertNotEqual(other.id, legacy)
        let entries = await subject.credits()
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.account.teamID ?? "") }),
            [legacy: "team-a", other.id: "team-b"])
        XCTAssertEqual(entries.first { $0.id == legacy }?.account.label, "Renamed")
        let references = try await store.allReferences()
        XCTAssertEqual(Set(references), ["credit:\(legacy)", other.credentialReference])
    }
}
