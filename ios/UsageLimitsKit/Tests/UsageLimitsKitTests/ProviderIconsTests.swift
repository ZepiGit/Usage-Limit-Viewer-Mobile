import XCTest
@testable import UsageLimitsKit

final class ProviderIconsTests: XCTestCase {
    func testDefaultsAndFamilies() {
        XCTAssertEqual(ProviderID.allCases.count, 12)
        XCTAssertEqual(ProviderIconCatalog.selected(for: .claude, id: nil).id, "claudecode-color")
        XCTAssertEqual(ProviderIconCatalog.selected(for: .antigravity, id: nil).id, "gemini-color")
        XCTAssertEqual(ProviderIconCatalog.choices(for: .claude).count, 6)
        XCTAssertEqual(ProviderIconCatalog.choices(for: .antigravity).count, 6)
        XCTAssertEqual(ProviderID.allCases.reduce(0) { $0 + ProviderIconCatalog.choices(for: $1).count }, 33)
        XCTAssertEqual(ProviderIconCatalog.choices(for: .devin).map(\.id), ["devin-color", "devin"])
        XCTAssertEqual(ProviderIconCatalog.choices(for: .meta).map(\.id), ["meta-color", "meta"])
        XCTAssertEqual(ProviderIconCatalog.choices(for: .zai).map(\.id), ["zai", "zai-text", "chatglm-color"])
        XCTAssertEqual(ProviderIconCatalog.choices(for: .opencode).map(\.id), ["opencode", "opencode-text"])
        XCTAssertEqual(ProviderIconCatalog.choices(for: .ollama).map(\.id), ["ollama"])
        XCTAssertEqual(ProviderIconCatalog.choices(for: .minimax).map(\.id), ["minimax-color", "minimax"])
        XCTAssertEqual(ProviderIconCatalog.selected(for: .minimax, id: nil).id, "minimax-color")
        XCTAssertEqual(ProviderIconCatalog.choices(for: .ccode).map(\.id), ["ccode-color", "ccode"])
        XCTAssertEqual(ProviderIconCatalog.selected(for: .ccode, id: nil).id, "ccode-color")
        XCTAssertEqual(ProviderIconCatalog.selected(for: .ollama, id: "removed").id, "ollama")
        XCTAssertEqual(ProviderIconCatalog.selected(for: .devin, id: nil).id, "devin-color")
        XCTAssertEqual(ProviderIconCatalog.selected(for: .meta, id: nil).id, "meta-color")
    }

    func testChoicesSurviveSettingsEncodingAndLegacyFiles() throws {
        var settings = AppSettings()
        settings.providerIcons = ["claude": "claude-color", "antigravity": "antigravity-color"]
        let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(restored.providerIcons, settings.providerIcons)
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).providerIcons, [:])
        XCTAssertEqual(ProviderIconCatalog.selected(for: .claude, id: "removed").id, "claudecode-color")
    }
}
