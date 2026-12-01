import XCTest
@testable import UsageLimitsKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Closing the add-credit sheet cancels its add. A cancel that arrives after the provider has
/// accepted the key, but before anything is written, must leave no balance and no key.
final class CreditAddCancellationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_757_000_000)
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("credit-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Accepts the key, and cancels the add that asked at the moment it answers: the user closes
    /// the sheet just as the check succeeds. The HTTP client does not look at cancellation after
    /// a delivered answer, so the add continues past validation with the cancel pending.
    private actor Transport: HTTPTransport {
        private(set) var answered = 0

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            answered += 1
            withUnsafeCurrentTask { $0?.cancel() }
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://example.invalid")!,
                statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
            let body = #"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"8.00"}]}"#
            return (Data(body.utf8), response)
        }
    }

    func testAnAddCancelledAfterTheKeyWasAcceptedStoresNoBalanceAndNoKey() async throws {
        let store = InMemoryCredentialStore()
        let transport = Transport()
        let subject = UsageLimitsContainer(
            directory: directory, credentials: store, transport: transport, now: { [now] in now })

        // Its own task, so the cancel reaches the add and not the test.
        let adding = Task { try await subject.addCreditAccount(provider: .deepseek, key: "ds-secret", label: "Work") }
        let outcome = await adding.result

        let answered = await transport.answered
        XCTAssertEqual(answered, 1, "the key was checked and accepted before the cancel took effect")
        switch outcome {
        case .success(let account): XCTFail("a cancelled add stored \(account.id)")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "\(error)")
        }
        let entries = await subject.credits()
        XCTAssertEqual(entries.map(\.account.label), [], "the Credits list shows no balance")
        let references = try await store.allReferences()
        XCTAssertTrue(references.isEmpty, "the keychain holds no key")
    }
}
