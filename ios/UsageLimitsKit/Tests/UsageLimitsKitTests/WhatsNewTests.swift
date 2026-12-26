import XCTest
@testable import UsageLimitsKit

final class WhatsNewTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func container(_ folder: URL? = nil) -> UsageLimitsContainer {
        UsageLimitsContainer(directory: folder ?? directory, credentials: InMemoryCredentialStore())
    }

    private struct Vectors: Decodable {
        struct Row: Decodable {
            let name: String
            let previous: Int?
            let current: Int
            let legacyUpgrade: Bool
            let show: Bool
            let stored: Int

            init(from decoder: Decoder) throws {
                try requireExactKeys(decoder, ["name", "previous", "current", "legacyUpgrade", "show", "stored"])
                let c = try decoder.container(keyedBy: Keys.self)
                name = try c.decode(String.self, forKey: Keys("name"))
                previous = try c.decode(Int?.self, forKey: Keys("previous"))
                current = try c.decode(Int.self, forKey: Keys("current"))
                legacyUpgrade = try c.decode(Bool.self, forKey: Keys("legacyUpgrade"))
                show = try c.decode(Bool.self, forKey: Keys("show"))
                stored = try c.decode(Int.self, forKey: Keys("stored"))
            }
        }
        let cases: [Row]
    }

    func testSharedUpdateDecisionsAndStoredHighWaterMark() throws {
        let data = try Data(contentsOf: SharedVectors.file("whats-new.json"))
        let rows = try SharedVectors.parse(Vectors.self, from: data).cases
        XCTAssertFalse(rows.isEmpty)
        for row in rows {
            let folder = directory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let world = container(folder)
            if let previous = row.previous {
                try JSONEncoder().encode(previous).write(to: folder.appendingPathComponent("whats-new-build.json"))
            } else if row.legacyUpgrade {
                try Data().write(to: folder.appendingPathComponent("install-marker"))
            }
            let notice = try WhatsNew(container: world, version: "0.6.0", build: row.current)
            XCTAssertEqual(notice != nil, row.show, row.name)
            if let notice { try notice.recordBuild() }
            let storedData = try Data(contentsOf: folder.appendingPathComponent("whats-new-build.json"))
            XCTAssertEqual(try JSONDecoder().decode(Int.self, from: storedData), row.stored, row.name)
        }
    }

    func testFreshInstallBaselineDoesNotShowAndNextBuildDoes() throws {
        let fresh = container()
        XCTAssertNil(try WhatsNew(container: fresh, version: "0.6.1", build: 890))
        XCTAssertNil(try WhatsNew(container: fresh, version: "0.6.1", build: 890))
        let notice = try XCTUnwrap(try WhatsNew(container: fresh, version: "0.7.0", build: 891))
        try notice.recordBuild()
        XCTAssertNil(try WhatsNew(container: fresh, version: "0.7.0", build: 891))
    }

    func testLegacyUpgradeRemainsPendingAcrossBackgroundPreparation() async throws {
        let legacyDirectory = directory.appendingPathComponent("legacy")
        try FileManager.default.createDirectory(at: legacyDirectory, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: legacyDirectory.appendingPathComponent("accounts.json"))
        let world = container(legacyDirectory)
        XCTAssertNotNil(try WhatsNew(container: world, version: "0.6.0", build: 889))
        try await world.prepareForUse()
        let foreground = try XCTUnwrap(try WhatsNew(container: container(legacyDirectory), version: "0.6.0", build: 889))
        try foreground.recordBuild()
        XCTAssertNil(try WhatsNew(container: container(legacyDirectory), version: "0.6.0", build: 889))
    }
}
