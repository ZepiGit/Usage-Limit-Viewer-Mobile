import XCTest
@testable import UsageLimitsKit

/// The server address, proven against the vector file the Android suite reads too.
final class CliProxyAddressVectorsTests: XCTestCase {

    private struct VectorFile: Decodable {
        let cases: [Vector]

        init(from decoder: Decoder) throws {
            let texts = ["description", "trimRule", "cutRule", "characterRule", "schemeRule", "authorityRule",
                         "hostRule", "portRule", "pathRule", "baseRule", "schema"]
            try requireExactKeys(decoder, Set(texts + ["cases"]))
            let c = try decoder.container(keyedBy: Keys.self)
            for text in texts { _ = try c.decode(String.self, forKey: Keys(text)) }
            cases = try c.decode([Vector].self, forKey: Keys("cases"))
        }
    }

    private struct Vector: Decodable {
        let name: String
        let input: String
        let base: String?
        let error: String?

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "input", "base", "error"])
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: Keys("name"))
            input = try c.decode(String.self, forKey: Keys("input"))
            base = try c.decodeIfPresent(String.self, forKey: Keys("base"))
            error = try c.decodeIfPresent(String.self, forKey: Keys("error"))
        }
    }

    func testEverySharedVectorGivesTheExpectedBaseOrError() throws {
        let data = try Data(contentsOf: SharedVectors.file("cliproxy-address.json"))
        let vectors = try SharedVectors.parse(VectorFile.self, from: data).cases
        XCTAssertFalse(vectors.isEmpty)

        for vector in vectors {
            XCTAssertNotEqual(vector.base == nil, vector.error == nil, vector.name)
            switch CliProxyAddress.parse(vector.input) {
            case .success(let address):
                XCTAssertEqual(address.base, vector.base, vector.name)
                XCTAssertNil(vector.error, vector.name)
                // The stored base is parsed again on the next launch.
                XCTAssertEqual(try? CliProxyAddress.parse(address.base).get(), address, vector.name)
            case .failure(let error):
                XCTAssertEqual(error.rawValue, vector.error, vector.name)
                XCTAssertNil(vector.base, vector.name)
            }
        }
    }
}
