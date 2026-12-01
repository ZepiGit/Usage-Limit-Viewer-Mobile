import XCTest
@testable import UsageLimitsKit

/// Which loopback callback answers a pending browser sign-in, read from the table Android's
/// `CallbackStateVectorsTest` reads too. The listener's own decision is checked: a callback
/// that is not an answer is ignored and the sign-in keeps waiting.
final class CallbackStateVectorsTests: XCTestCase {

    private struct VectorFile: Decodable {
        let cases: [Vector]

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["description", "cases"])
            let values = try decoder.container(keyedBy: Keys.self)
            _ = try values.decode(String.self, forKey: Keys("description"))
            cases = try values.decode([Vector].self, forKey: Keys("cases"))
        }
    }

    private struct Vector: Decodable {
        let name: String
        let provider: String
        let query: String
        let code: String?

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "provider", "query", "code"])
            let values = try decoder.container(keyedBy: Keys.self)
            name = try values.decode(String.self, forKey: Keys("name"))
            provider = try values.decode(String.self, forKey: Keys("provider"))
            query = try values.decode(String.self, forKey: Keys("query"))
            code = try values.decodeIfPresent(String.self, forKey: Keys("code"))
        }
    }

    /// Stands in for the state an attempt issues; base64url like the real one.
    private let state = "c2lnbi1pbi00Mg"

    func testTheListenerAnswersTheSharedCallbackTable() throws {
        let data = try Data(contentsOf: SharedVectors.file("callback-state.json"))
        let vectors = try SharedVectors.parse(VectorFile.self, from: data).cases
        XCTAssertFalse(vectors.isEmpty)
        for vector in vectors {
            let provider = try XCTUnwrap(ProviderID(rawValue: vector.provider), vector.name)
            let query = vector.query.replacingOccurrences(of: "{state}", with: state)
            let outcome = LoopbackRedirect.interpret(
                request: "GET /callback?\(query) HTTP/1.1\r\nHost: 127.0.0.1:54545\r\n\r\n",
                expectedPath: "/callback", expectedState: state, provider: provider)

            let expected = vector.code.map { LoopbackRedirect.Outcome.code($0) } ?? .ignored
            XCTAssertEqual(outcome, expected, vector.name)
        }
    }
}
