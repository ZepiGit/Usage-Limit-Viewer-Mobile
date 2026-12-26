import XCTest
@testable import UsageLimitsKit

/// The sentences of `shared/test-vectors/cliproxy-responses.json`, recognised where stored text is
/// shown.
final class CliProxyStoredMessageTests: XCTestCase {

    private struct File: Decodable { let messages: [String: String] }

    private func sentences() throws -> [String: String] {
        try SharedVectors.parse(
            File.self, from: Data(contentsOf: SharedVectors.file("cliproxy-responses.json"))).messages
    }

    func testEverySentenceOfTheVectorFileIsRecognisedAsItsOwnMessage() throws {
        let sentences = try sentences()
        XCTAssertFalse(sentences.isEmpty)
        for (name, sentence) in sentences {
            let expected = try XCTUnwrap(CliProxyMessage(rawValue: name), name)
            XCTAssertEqual(StoredMessage.classify(sentence), .cliProxy(expected), name)
        }
    }

    func testTextThatOnlyResemblesASentenceIsPassedThroughUntouched() throws {
        for (name, sentence) in try sentences() {
            for other in [String(sentence.dropLast()), sentence + " ", sentence.lowercased(), "x" + sentence] {
                XCTAssertNil(StoredMessage.classify(other), "\(name): \"\(other)\"")
                XCTAssertFalse(StoredMessage.comesFromCliProxy(other), "\(name): \"\(other)\"")
            }
        }
    }

    func testASentenceJoinedToARestrictionIsTranslatedOnItsOwn() throws {
        let refused = try XCTUnwrap(try sentences()["providerRefused"])
        let line = refused + " · Restricted: Code review · Limit reached"
        XCTAssertEqual(
            StoredMessage.display(line) { known in
                switch known {
                case .cliProxy(.providerRefused): return "Abgelehnt"
                case .restricted(let labels): return "Eingeschränkt: \(labels)"
                default: return "<\(known)>"
                }
            },
            "Abgelehnt · Eingeschränkt: Code review · Limit reached")
        XCTAssertTrue(StoredMessage.comesFromCliProxy(line))
    }

    func testTheSentenceOfALostKeyIsRecognised() {
        XCTAssertEqual(
            StoredMessage.classify("The stored key could not be read. Enter it again."), .cliProxyKeyUnreadable)
    }

    func testTheSentenceOfAccountsThatWereNotStoredIsRecognised() {
        XCTAssertEqual(
            StoredMessage.classify(CliProxyAccountsNotStored().localizedDescription), .cliProxyAccountsNotStored)
    }

    func testAnAccountWithItsOwnSignInIsNotTakenForASyncedOne() {
        XCTAssertFalse(StoredMessage.comesFromCliProxy(nil))
        XCTAssertFalse(StoredMessage.comesFromCliProxy(NotificationEvaluator.signInExpiredMessage))
        XCTAssertFalse(StoredMessage.comesFromCliProxy("Restricted: Weekly (Fable)"))
    }
}
