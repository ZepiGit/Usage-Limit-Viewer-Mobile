import XCTest

final class WhatsNewUITests: XCTestCase {
    private let highlights = [
        "CLIProxyAPI sync: connect your server once and all enabled, supported accounts appear automatically.",
        "On Overview, tap Sync CLIProxyAPI below Add account.",
        "To put your accounts in your own order, tap Reorder on Overview.",
        "Overview scrolls more smoothly.",
    ]

    private func launch(_ flags: [String] = [], german: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-ui-testing", "-fixture-whats-new", "-AppleLanguages", german ? "(de)" : "(en)",
            "-AppleLocale", german ? "de_DE" : "en_US",
            "-UIPreferredContentSizeCategoryName", german ? "UICTContentSizeCategoryAccessibilityXXXL" : "UICTContentSizeCategoryL"
        ] + flags
        app.launch()
        return app
    }


    func testFreshInstallNeverShowsReleaseNotes() {
        let app = launch(["-fresh-install"])
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["No accounts yet"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["whats-new-close"].exists)
        XCTAssertTrue(app.buttons["overview-add-account"].isEnabled)
    }

    func testUpdateAppearsOnceAndDefersIncomingDetailUntilDismissal() throws {
        guard #available(iOS 16.4, *) else { throw XCTSkip("XCUIDevice.system.open requires iOS 16.4") }
        let app = launch(["-legacy-install"])
        defer { app.terminate() }
        let title = app.staticTexts["whats-new-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertEqual(title.label, "What’s new in 0.7.0")
        XCTAssertEqual(app.buttons["whats-new-close"].label, "Got it")
        for highlight in highlights { XCTAssertTrue(app.staticTexts[highlight].exists, highlight) }
        XCUIDevice.shared.system.open(try XCTUnwrap(URL(string: "usagelimits://account/removed")))
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if confirm.waitForExistence(timeout: 3) { confirm.tap() }
        let close = app.buttons["whats-new-close"]
        XCTAssertTrue(close.isHittable)
        XCTAssertFalse(app.buttons["overview-close-detail"].exists)
        close.tap()
        XCTAssertTrue(app.buttons["overview-close-detail"].waitForExistence(timeout: 10))
        app.buttons["overview-close-detail"].tap()
        XCTAssertTrue(app.staticTexts["No accounts yet"].waitForExistence(timeout: 10))
        app.terminate()
        app.launchArguments.removeAll { $0 == "-legacy-install" }
        app.launch()
        XCTAssertTrue(app.staticTexts["No accounts yet"].waitForExistence(timeout: 10))
        XCTAssertFalse(title.exists)
        XCTAssertTrue(app.buttons["overview-add-account"].isEnabled)
    }

    func testGermanUpdateSupportsLargestTextAndRecordsPresentationBeforeDismissal() {
        let app = launch(["-legacy-install"], german: true)
        defer { app.terminate() }
        let title = app.staticTexts["whats-new-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertEqual(title.label, "What’s new in 0.7.0")
        let close = app.buttons["whats-new-close"]
        XCTAssertEqual(close.label, "Got it")
        XCTAssertTrue(close.isHittable)
        for highlight in highlights {
            let bullet = app.staticTexts[highlight]
            for _ in 0..<8 {
                if bullet.exists && bullet.isHittable { break }
                app.scrollViews["whats-new-scroll"].swipeUp()
            }
            XCTAssertTrue(bullet.isHittable, highlight)
        }
        XCTAssertTrue(close.isHittable)
        app.terminate()
        app.launchArguments.removeAll { $0 == "-legacy-install" }
        app.launch()
        XCTAssertTrue(app.buttons["overview-add-account"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Noch keine Konten"].exists)
        XCTAssertTrue(app.buttons["overview-add-account"].isEnabled)
        XCTAssertFalse(title.exists)
    }
}
