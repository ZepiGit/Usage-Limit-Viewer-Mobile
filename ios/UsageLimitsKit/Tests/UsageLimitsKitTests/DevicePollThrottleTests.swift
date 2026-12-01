import XCTest
@testable import UsageLimitsKit

/// The wait after a device token endpoint answers 429: the hand-computed waits shared with Android.
final class DevicePollThrottleTests: XCTestCase {
    private struct VectorFile: Decodable {
        let cases: [Vector]

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["description", "schema", "cases"])
            let values = try decoder.container(keyedBy: Keys.self)
            _ = try values.decode(String.self, forKey: Keys("description"))
            _ = try values.decode(String.self, forKey: Keys("schema"))
            cases = try values.decode([Vector].self, forKey: Keys("cases"))
            guard !cases.isEmpty else { throw VectorFileError(description: "device poll throttle cases must be nonempty") }
        }
    }

    private struct Vector: Decodable {
        let name: String
        let interval: Int64
        let throttles: [Throttle]

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "interval", "throttles"])
            let values = try decoder.container(keyedBy: Keys.self)
            name = try values.decode(String.self, forKey: Keys("name"))
            interval = try values.decode(Int64.self, forKey: Keys("interval"))
            throttles = try values.decode([Throttle].self, forKey: Keys("throttles"))
            guard !throttles.isEmpty else { throw VectorFileError(description: "\(name): throttles must be nonempty") }
        }
    }

    private struct Throttle: Decodable {
        let retryAfter: Int64?
        let remaining: Int64
        let wait: Int64
        let nextInterval: Int64

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["retryAfter", "remaining", "wait", "nextInterval"])
            let values = try decoder.container(keyedBy: Keys.self)
            retryAfter = try values.decodeIfPresent(Int64.self, forKey: Keys("retryAfter"))
            remaining = try values.decode(Int64.self, forKey: Keys("remaining"))
            wait = try values.decode(Int64.self, forKey: Keys("wait"))
            nextInterval = try values.decode(Int64.self, forKey: Keys("nextInterval"))
        }
    }

    func testWaitsAfterHTTP429MatchTheWaitsSharedWithAndroid() throws {
        let data = try Data(contentsOf: SharedVectors.file("device-poll-throttle.json"))
        for vector in try SharedVectors.parse(VectorFile.self, from: data).cases {
            var interval = TimeInterval(vector.interval)
            for (index, throttle) in vector.throttles.enumerated() {
                let wait = DeviceTokenPoll.throttledWait(
                    retryAfter: throttle.retryAfter.map(TimeInterval.init),
                    interval: &interval,
                    remaining: TimeInterval(throttle.remaining))
                XCTAssertEqual(wait, TimeInterval(throttle.wait), "\(vector.name) #\(index) wait")
                XCTAssertEqual(interval, TimeInterval(throttle.nextInterval), "\(vector.name) #\(index) interval")
            }
        }
    }

    func testAnUnknownKeyAnEmptyFileAndAnEmptyCaseListFail() {
        let unknown = #"{"description":"","schema":"","cases":[{"name":"n","interval":5,"throttles":[{"retryAfter":null,"remaining":60,"wait":10,"nextInterval":10,"cap":1}]}]}"#
        XCTAssertThrowsError(try SharedVectors.parse(VectorFile.self, from: Data(unknown.utf8)))
        XCTAssertThrowsError(try SharedVectors.parse(VectorFile.self, from: Data()))
        XCTAssertThrowsError(try SharedVectors.parse(
            VectorFile.self, from: Data(#"{"description":"","schema":"","cases":[]}"#.utf8)))
    }
}
