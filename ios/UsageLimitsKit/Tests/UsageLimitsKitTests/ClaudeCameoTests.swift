import XCTest
@testable import UsageLimitsKit

final class ClaudeCameoTests: XCTestCase {
    func testSharedForegroundDecisions() throws {
        let data = try Data(contentsOf: SharedVectors.file("claude-cameo.json"))
        let rows = try SharedVectors.parse(Vectors.self, from: data).cases
        XCTAssertFalse(rows.isEmpty)
        for row in rows {
            let variant = ClaudeCameoVariant.decide(roll: row.roll, coldStart: row.coldStart,
                motionAllowed: row.motionAllowed, animateFigure: row.animateFigure,
                minutesSinceLast: row.minutesSinceLast)
            XCTAssertEqual(variant?.rawValue ?? "none", row.cameo, row.name)
        }
    }

    private struct Vectors: Decodable {
        let cases: [Row]

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["description", "cases"])
            let c = try decoder.container(keyedBy: Keys.self)
            _ = try c.decode(String.self, forKey: Keys("description"))
            cases = try c.decode([Row].self, forKey: Keys("cases"))
        }
    }

    private struct Row: Decodable {
        let name: String
        let roll: Int
        let coldStart: Bool
        let motionAllowed: Bool
        let animateFigure: Bool
        let minutesSinceLast: Int?
        let cameo: String

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "roll", "coldStart", "motionAllowed", "animateFigure",
                                           "minutesSinceLast", "cameo"])
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: Keys("name"))
            roll = try c.decode(Int.self, forKey: Keys("roll"))
            coldStart = try c.decode(Bool.self, forKey: Keys("coldStart"))
            motionAllowed = try c.decode(Bool.self, forKey: Keys("motionAllowed"))
            animateFigure = try c.decode(Bool.self, forKey: Keys("animateFigure"))
            minutesSinceLast = try c.decode(Int?.self, forKey: Keys("minutesSinceLast"))
            cameo = try c.decode(String.self, forKey: Keys("cameo"))
        }
    }
}
