import XCTest
@testable import UsageLimitsKit

final class UpcomingResetsTests: XCTestCase {
    func testListedResetsMatchSharedVectors() throws {
        let vectors = try parse(Data(contentsOf: SharedVectors.file("upcoming-resets.json")))
        for vector in vectors {
            let windows = vector.windows.map { window in
                UsageWindow(id: window.id, label: "5-hour", category: .fiveHour, usedPercent: 40,
                    periodSeconds: 18_000, resetAt: window.resetAt, exhausted: false)
            }
            XCTAssertEqual(UpcomingResets.windows(windows, at: vector.now).map(\.id), vector.listed, vector.name)
        }
    }

    func testStrictReaderRejectsUnknownKeysAndEmptyVectors() {
        let renamed = #"{"description":"","vectors":[{"name":"x","now":0,"windows":[{"id":"a","reset":1}],"listed":["a"]}]}"#
        for invalid in [#"{"description":"","vectors":[]}"#, renamed] {
            XCTAssertThrowsError(try parse(Data(invalid.utf8)))
        }
    }

    private func parse(_ data: Data) throws -> [Vector] {
        let vectors = try SharedVectors.parse(VectorFile.self, from: data).vectors
        guard !vectors.isEmpty else { throw VectorFileError(description: "no upcoming reset vectors") }
        return vectors
    }

    private struct VectorFile: Decodable {
        let vectors: [Vector]

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["description", "vectors"])
            let c = try decoder.container(keyedBy: Keys.self)
            _ = try c.decode(String.self, forKey: Keys("description"))
            vectors = try c.decode([Vector].self, forKey: Keys("vectors"))
        }
    }

    private struct Vector: Decodable {
        let name: String
        let now: Date
        let windows: [Window]
        let listed: [String]

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "now", "windows", "listed"])
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: Keys("name"))
            now = date(ms: try c.decode(Int64.self, forKey: Keys("now")))
            windows = try c.decode([Window].self, forKey: Keys("windows"))
            listed = try c.decode([String].self, forKey: Keys("listed"))
        }
    }

    private struct Window: Decodable {
        let id: String
        let resetAt: Date?

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["id", "resetAt"])
            let c = try decoder.container(keyedBy: Keys.self)
            id = try c.decode(String.self, forKey: Keys("id"))
            resetAt = try c.decodeIfPresent(Int64.self, forKey: Keys("resetAt")).map { date(ms: $0) }
        }
    }
}

private func date(ms: Int64) -> Date {
    Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
}
