import XCTest

/// Does the app open?
///
/// Everything else in this repository is verified without ever starting the app: the kit's tests
/// run on Linux, and the macOS job compiled the SwiftUI and WidgetKit code without executing a
/// line of it. Compiling proves the types line up. It does not prove the app launches, that the
/// tab bar appears, or that the first screen renders rather than trapping on the first optional —
/// and those are the failures a user meets before any of the others.
///
/// This is the only test in the project that runs the real binary, on a real simulator, through
/// the real launch path.
final class AppLaunchUITests: XCTestCase {

    private let diagnosticLaunchArguments = ["-ui-testing", "-settings-trace", "-settings-touch-trace"]

    override func setUp() {
        super.setUp()
        // A failing assertion should stop the test at the point of failure rather than carrying
        // on and reporting a cascade of consequences.
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
        super.tearDown()
    }

    /// Search both ways: a lazy Form may not expose an offscreen target's frame at all.
    private func scrollTo(
        _ element: XCUIElement, in app: XCUIApplication, towardStart: Bool? = nil,
        requireFullyVisible: Bool = false, requireHittable: Bool = true,
        deadline: TimeInterval? = nil
    ) -> Bool {
        if !requireFullyVisible && element.exists && (!requireHittable || element.isHittable) { return true }
        if let deadline, ProcessInfo.processInfo.systemUptime >= deadline { return false }
        let identifiers = ["provider-icons-list", "provider-picker-scroll", "settings-detail-form", "settings-form", "overview-scroll"]
        let container = identifiers.lazy.map { app.descendants(matching: .any)[$0].firstMatch }
            .first { $0.exists && $0.isHittable } ?? app
        func visibleFrame() -> CGRect {
            var frame = container.frame.intersection(app.frame)
            for bar in app.navigationBars.allElementsBoundByIndex + app.tabBars.allElementsBoundByIndex {
                guard bar.exists, bar.frame.intersects(frame) else { continue }
                if bar.frame.midY < app.frame.midY {
                    let bottom = frame.maxY
                    frame.origin.y = max(frame.minY, bar.frame.maxY)
                    frame.size.height = max(0, bottom - frame.minY)
                } else {
                    frame.size.height = max(0, min(frame.maxY, bar.frame.minY) - frame.minY)
                }
            }
            return frame
        }
        func found() -> Bool {
            guard element.exists, !requireHittable || element.isHittable else { return false }
            guard requireFullyVisible else { return true }
            let target = element.frame
            let viewport = visibleFrame()
            return !target.isEmpty && !viewport.isEmpty && viewport.contains(target)
        }
        if found() { return true }
        let exists = element.exists
        let bounds = container.frame
        let frame = requireFullyVisible ? visibleFrame() : bounds.intersection(app.frame)
        guard !frame.isEmpty else { return false }
        let firstUp: Bool
        if exists && requireFullyVisible && element.frame.maxY > frame.maxY {
            firstUp = false
        } else if exists && requireFullyVisible && element.frame.minY < frame.minY {
            firstUp = true
        } else if let towardStart {
            firstUp = towardStart
        } else if exists, !element.frame.isEmpty {
            firstUp = element.frame.midY < frame.midY
        } else {
            // An absent target in a lazy Form has no frame. Near the top, keep looking down.
            firstUp = container.identifier == "settings-form"
                && !container.buttons["settings-theme-pureBlack"].exists
        }
        // Stay in the visible gutter so a slow drag doesn't activate a card.
        let firstButton = container.buttons.firstMatch
        let gutterX = firstButton.exists ? max(frame.minX + 4, firstButton.frame.minX - 8) : frame.minX + 16
        let x = (gutterX - bounds.minX) / bounds.width
        let high = (frame.minY + 0.30 * frame.height - bounds.minY) / bounds.height
        let low = (frame.minY + 0.75 * frame.height - bounds.minY) / bounds.height
        let top = container.coordinate(withNormalizedOffset: CGVector(dx: x, dy: high))
        let bottom = container.coordinate(withNormalizedOffset: CGVector(dx: x, dy: low))
        let now = ProcessInfo.processInfo.systemUptime
        let turnAround = deadline.map { now + ($0 - now) / 2 }
        for towardStart in [firstUp, !firstUp] {
            let (start, end) = towardStart ? (top, bottom) : (bottom, top)
            let stop = towardStart == firstUp ? turnAround : deadline
            for _ in 0..<12 {
                if let stop, ProcessInfo.processInfo.systemUptime >= stop { break }
                start.press(forDuration: 0.05, thenDragTo: end)
                if found() { return true }
            }
        }
        let remaining = deadline.map { $0 - ProcessInfo.processInfo.systemUptime } ?? 2
        return remaining > 0 && element.waitForExistence(timeout: min(2, remaining)) && found()
    }

    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        // Read by the app to skip the notification-permission prompt, which is a system alert
        // that would otherwise sit over the UI and fail every query behind it.
        app.launchArguments += diagnosticLaunchArguments + [
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"
        ] + arguments
        app.launch()
        waitForOrientation(app, landscape: false)
        return app
    }

    private func waitForOrientation(_ app: XCUIApplication, landscape: Bool) {
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let frame = app.frame
            return landscape ? frame.width > frame.height : frame.height > frame.width
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 10), .completed)
    }

    private func tabButton(_ label: String, in app: XCUIApplication) -> XCUIElement {
        // iPadOS exposes the floating tab cell and its child with the same label.
        // Select the hittable match, then assert the destination after tapping it.
        let matches = app.buttons.matching(identifier: label)
        return matches.allElementsBoundByIndex.first { $0.isHittable } ?? matches.firstMatch
    }

    // iOS can report a Form control under the floating tab bar as hittable.
    private func bottomTabBarFrame(in app: XCUIApplication) -> CGRect {
        let tabBar = app.tabBars.firstMatch
        guard tabBar.exists else { return .null }
        let frame = tabBar.frame
        return frame.midY > app.frame.midY ? frame : .null
    }

    // A 120 ms press survived the confirmed 60–90 ms stalls, unlike XCUI's 67 ms tap; not a retry.
    private func pressUptime(_ press: (TimeInterval) -> Void) -> String {
        let started = ProcessInfo.processInfo.systemUptime
        press(0.12)
        return "\(started)–\(ProcessInfo.processInfo.systemUptime)"
    }

    private func reportControlFailure(_ message: String, control: XCUIElement, in app: XCUIApplication,
                                      tapFrame: CGRect, bottomTabs: CGRect, tapPoint: CGPoint? = nil,
                                      tapUptime: String? = nil) {
        attachSettingsTrace(in: app)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = message
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let point = tapPoint.map { ", tap point: \($0)" } ?? ""
        let uptime = tapUptime.map { "; tap uptime: \($0)" } ?? ""
        let description = control.exists ? control.debugDescription : "not exposed in accessibility"
        XCTFail("\(message)\(uptime); tap frame: \(tapFrame)\(point), bottom tabs: \(bottomTabs), app state: \(app.state), "
            + "Settings visible: \(app.navigationBars["Settings"].exists), control: \(description)")
    }

    private func settingsTrace(in app: XCUIApplication) -> String {
        let probe = app.descendants(matching: .any)["settings-trace"].firstMatch
        return probe.exists ? (probe.value as? String ?? "Settings trace has no accessibility value")
                            : "Settings trace probe not found"
    }

    private func attachSettingsTrace(in app: XCUIApplication) {
        let trace = XCTAttachment(string: settingsTrace(in: app))
        trace.name = "Settings trace"
        trace.lifetime = .keepAlways
        add(trace)
    }

    private func waitForSetting(_ control: XCUIElement, in app: XCUIApplication, towardStart: Bool? = nil,
                                matches: @escaping () -> Bool) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while true {
            if !control.exists {
                guard scrollTo(control, in: app, towardStart: towardStart,
                               requireHittable: false, deadline: deadline) else { return false }
                if control.exists {
                    print("[settings-press] found after scrolling control=\(control.identifier) frame=\(control.frame)")
                }
            }
            if control.exists && matches() { return true }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return false }
            // Wake the waiter when the Form drops the row; an absent row has no value to check.
            let changedOrMoved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                !control.exists || matches()
            }, object: nil)
            guard XCTWaiter.wait(for: [changedOrMoved], timeout: remaining) == .completed else {
                return control.exists && matches()
            }
        }
    }

    private func selectSegment(_ option: String, in identifier: String, app: XCUIApplication,
                               towardStart: Bool? = nil, quickTap: Bool = false) {
        defer {
            if app.launchArguments.contains("-settings-native-control-trace") { attachSettingsTrace(in: app) }
        }
        let bottomTabs = bottomTabBarFrame(in: app)
        let control = app.segmentedControls[identifier]
        guard scrollTo(control, in: app, towardStart: towardStart, requireFullyVisible: true) else {
            reportControlFailure("Could not reach \(identifier) clear of the tab bar",
                                 control: control, in: app, tapFrame: .null, bottomTabs: bottomTabs)
            return
        }
        let segment = control.buttons[option]
        guard scrollTo(segment, in: app, towardStart: towardStart, requireFullyVisible: true) else {
            reportControlFailure("Could not reach \(option) in \(identifier) clear of the tab bar",
                                 control: control, in: app, tapFrame: .null, bottomTabs: bottomTabs)
            return
        }
        let tapFrame = segment.frame
        let uptime: String
        if quickTap {
            let began = ProcessInfo.processInfo.systemUptime
            segment.tap()
            uptime = "\(began)–\(ProcessInfo.processInfo.systemUptime)"
        } else {
            uptime = pressUptime { segment.press(forDuration: $0) }
        }
        guard app.navigationBars["Settings"].exists else {
            reportControlFailure("Selecting \(option) in \(identifier) left Settings",
                                 control: control, in: app, tapFrame: tapFrame, bottomTabs: bottomTabs,
                                 tapUptime: uptime)
            return
        }
        guard scrollTo(segment, in: app, requireHittable: false) else {
            reportControlFailure("Could not find \(option) in \(identifier) after scrolling Settings",
                                 control: control, in: app, tapFrame: tapFrame, bottomTabs: bottomTabs,
                                 tapUptime: uptime)
            return
        }
        if !segment.isSelected {
            reportControlFailure("Found \(identifier), but \(option) is not selected",
                                 control: control, in: app, tapFrame: tapFrame, bottomTabs: bottomTabs,
                                 tapUptime: uptime)
        } else {
            print("[settings-press] acknowledged uptime=\(uptime) control=\(identifier) selected=\(option)")
        }
    }

    private func setSwitch(_ identifier: String, to enabled: Bool, in app: XCUIApplication,
                           initially: Bool? = nil) {
        let toggle = app.switches[identifier]
        let bottomTabs = bottomTabBarFrame(in: app)
        guard scrollTo(toggle, in: app, towardStart: false, requireFullyVisible: true) else {
            reportControlFailure("Could not reach switch \(identifier) clear of the tab bar",
                                 control: toggle, in: app, tapFrame: .null, bottomTabs: bottomTabs)
            return
        }
        let before = toggle.value as? String
        let tapFrame = toggle.frame
        if let initially, before != (initially ? "1" : "0") {
            reportControlFailure("\(identifier) must start \(initially ? "on" : "off")",
                                 control: toggle, in: app, tapFrame: tapFrame, bottomTabs: bottomTabs)
            return
        }
        let expected = enabled ? "1" : "0"
        guard before != expected else { return }
        // XCUI exposes the whole Form row. Tap inside the trailing switch, not at the row edge.
        let offset = CGVector(dx: 0.9, dy: 0.5)
        let point = CGPoint(x: tapFrame.minX + tapFrame.width * offset.dx,
                            y: tapFrame.minY + tapFrame.height * offset.dy)
        let coordinate = toggle.coordinate(withNormalizedOffset: offset)
        let uptime = pressUptime { coordinate.press(forDuration: $0) }
        // Dependent controls and the preview are below Show credits, so it stays at its tap site.
        guard waitForSetting(toggle, in: app, matches: {
            (toggle.value as? String) == expected
        }) else {
            let actual = toggle.exists ? (toggle.value as? String ?? "unreadable") : nil
            let message = actual.map { "Found switch \(identifier), but its value is \($0) (expected \(expected))" }
                ?? "Could not find switch \(identifier) after scrolling Settings"
            reportControlFailure(message, control: toggle, in: app, tapFrame: tapFrame, bottomTabs: bottomTabs,
                                 tapPoint: point, tapUptime: uptime)
            return
        }
        print("[settings-press] acknowledged uptime=\(uptime) control=\(identifier) value=\(expected)")
    }

    func testShowCreditsKeepsTapBoundsWhileDependentControlsAndPreviewChange() {
        let app = launch(["-marketing-demo", "-overview-credits-demo", "-reduce-motion",
                          "-settings-native-control-trace"])
        defer { app.terminate() }
        tabButton("Settings", in: app).tap()
        setSwitch("settings-overview-show-credits", to: false, in: app, initially: true)
        let toggle = app.switches["settings-overview-show-credits"]
        XCTAssertTrue(scrollTo(toggle, in: app, towardStart: true,
            requireFullyVisible: true))
        let offset = CGVector(dx: 0.9, dy: 0.5)
        for enabled in [true, false] {
            let before = toggle.frame
            let began = ProcessInfo.processInfo.systemUptime
            toggle.coordinate(withNormalizedOffset: offset).tap()
            let ended = ProcessInfo.processInfo.systemUptime
            let expected = enabled ? "1" : "0"
            let changed = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", expected), object: toggle)
            let result = XCTWaiter.wait(for: [changed], timeout: 10)
            if result != .completed {
                attachSettingsTrace(in: app)
                let point = CGPoint(x: before.minX + before.width * offset.dx,
                                    y: before.minY + before.height * offset.dy)
                let hierarchy = XCTAttachment(string:
                    "Expected Show credits value \(expected); tap uptime: \(began)–\(ended); "
                    + "AX frame before tap: \(before), requested tap point: \(point); "
                    + "app frame at failure: \(app.frame), bottom tabs: \(bottomTabBarFrame(in: app))\n"
                    + app.debugDescription)
                hierarchy.name = "Show credits tap and accessibility hierarchy"
                hierarchy.lifetime = .keepAlways
                add(hierarchy)
            }
            XCTAssertEqual(result, .completed)
            // No scrolling or second tap may rescue a switch that moved away from the finger.
            XCTAssertTrue(toggle.isHittable)
            XCTAssertEqual(toggle.frame.minY, before.minY, accuracy: 2)
            XCTAssertEqual(toggle.frame.height, before.height, accuracy: 2)
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = "Show credits \(enabled ? "on" : "off") at stable tap bounds"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testFailedRetainedScopedWindowShowsLimitedMark() {
        let app = launch(["-fixture-retained-scoped"])
        defer { app.terminate() }
        let release = app.buttons["settings-load-release-cached-usage"]
        XCTAssertTrue(release.waitForExistence(timeout: 10))
        let mark = app.descendants(matching: .any)["overview-mark-codex:fixture"].firstMatch
        XCTAssertTrue(mark.waitForExistence(timeout: 10))
        XCTAssertEqual(mark.label, "Limited")
        XCTAssertNotEqual(mark.label, "Exhausted")
        release.tap()
    }

    func testFailedRetainedHealthyGlobalAllowanceHidesLowAndMediumModelMarks() {
        for quotaCase in ["low-model", "medium-model"] {
            let app = launch(["-fixture-retained-scoped", "-fixture-retained-quota-case", quotaCase])
            defer { app.terminate() }
            let release = app.buttons["settings-load-release-cached-usage"]
            XCTAssertTrue(release.waitForExistence(timeout: 10), quotaCase)
            let row = app.buttons["overview-account-codex:fixture"]
            XCTAssertTrue(row.waitForExistence(timeout: 10), quotaCase)
            let mark = app.descendants(matching: .any)["overview-mark-codex:fixture"].firstMatch
            XCTAssertFalse(mark.exists, "\(quotaCase): healthy global allowance must not show a scoped warning")
            XCTAssertTrue(row.label.contains("63%") || row.descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS %@", "63%")).firstMatch.exists, quotaCase)
            XCTAssertTrue(row.label.contains("Error") || app.staticTexts["Error"].firstMatch.exists,
                "\(quotaCase): failed validity stays visible")
            release.tap()
        }
    }

    func testFailedRetainedGlobalScopeVerdictDeterminesVisibleMark() {
        for (quotaCase, expected) in [("medium-global", "Moderate"), ("low-global", "Low"),
                                       ("exhausted-global", "Exhausted"), ("unknown-global", "Unknown")] {
            let app = launch(["-fixture-retained-scoped", "-fixture-retained-quota-case", quotaCase])
            defer { app.terminate() }
            let release = app.buttons["settings-load-release-cached-usage"]
            XCTAssertTrue(release.waitForExistence(timeout: 10), quotaCase)
            let mark = app.descendants(matching: .any)["overview-mark-codex:fixture"].firstMatch
            XCTAssertTrue(mark.waitForExistence(timeout: 10), quotaCase)
            XCTAssertEqual(mark.label, expected, quotaCase)
            let row = app.buttons["overview-account-codex:fixture"]
            XCTAssertTrue(row.label.contains("Error") || app.staticTexts["Error"].firstMatch.exists,
                "\(quotaCase): failed validity stays visible")
            release.tap()
        }
    }

    private func openSettingsPage(_ identifier: String, title: String, in app: XCUIApplication) {
        let link = app.buttons[identifier]
        XCTAssertTrue(scrollTo(link, in: app, towardStart: false, requireFullyVisible: true))
        link.tap()
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
    }

    func testColdSettingsLoadRejectsEditsBeforeReadAndApplyAndPreservesPreferences() {
        var app = launch(["-fixture-settings", "-fixture-settings-reset", "-fixture-settings-gates",
                          "-settings-native-control-trace"])
        defer { app.terminate() }
        tabButton("Settings", in: app).tap()
        let form = app.descendants(matching: .any)["settings-form"].firstMatch
        let choice = app.buttons["settings-theme-warmDark"]
        let originalTheme = app.buttons["settings-theme-pureBlack"]
        for stage in ["before-read", "before-apply"] {
            let release = app.buttons["settings-load-release-\(stage)"]
            XCTAssertTrue(release.waitForExistence(timeout: 10))
            // The disabled Form cannot scroll; exercise a real choice already on its first page.
            XCTAssertTrue(choice.exists)
            let frame = choice.frame
            XCTAssertFalse(frame.isEmpty)
            XCTAssertTrue(form.frame.intersection(app.frame).contains(frame))
            XCTAssertFalse(frame.intersects(app.navigationBars["Settings"].frame))
            XCTAssertFalse(frame.intersects(bottomTabBarFrame(in: app)))
            XCTAssertFalse(form.isEnabled, "Settings must be inert at \(stage)")
            XCTAssertFalse(choice.isEnabled, "Appearance must be inert at \(stage)")
            XCTAssertEqual(choice.value as? String, "Not selected")
            XCTAssertEqual(originalTheme.value as? String, "Selected")
            choice.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertEqual(choice.value as? String, "Not selected")
            XCTAssertEqual(originalTheme.value as? String, "Selected")
            let trace = settingsTrace(in: app)
            XCTAssertTrue(trace.contains("load gate held stage=\(stage)"), trace)
            XCTAssertFalse(trace.contains("settings save queued"), trace)
            XCTAssertFalse(trace.contains("load prepare begin"), trace)
            if stage == "before-read" {
                XCTAssertFalse(trace.contains("load settings read begin"), trace)
            }
            attachSettingsTrace(in: app)
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = "Disabled appearance choice at \(stage)"
            screenshot.lifetime = .keepAlways
            add(screenshot)
            release.tap()
        }
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: choice)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 10), .completed)
        XCTAssertEqual(choice.value as? String, "Not selected")
        XCTAssertEqual(originalTheme.value as? String, "Selected")
        let trace = settingsTrace(in: app)
        let events = ["load gate held stage=before-read", "load settings read begin",
                      "load settings read returned", "load gate held stage=before-apply",
                      "load settings installed", "load prepare begin"]
        for (earlier, later) in zip(events, events.dropFirst()) {
            let first = trace.range(of: earlier)
            let second = trace.range(of: later)
            XCTAssertNotNil(first, trace)
            XCTAssertNotNil(second, trace)
            if let first, let second { XCTAssertLessThan(first.lowerBound, second.lowerBound, trace) }
        }
        openSettingsPage("settings-notifications", title: "Notifications", in: app)
        setSwitch("Limit exhausted", to: false, in: app, initially: true)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.settingsTrace(in: app).contains("settings save persisted")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
        app.terminate()

        app = launch(["-fixture-settings"])
        tabButton("Settings", in: app).tap()
        XCTAssertTrue(scrollTo(app.buttons["settings-theme-pureBlack"], in: app, towardStart: true))
        XCTAssertEqual(app.buttons["settings-theme-pureBlack"].value as? String, "Selected")
        XCTAssertEqual(app.buttons["settings-theme-warmDark"].value as? String, "Not selected")
        openSettingsPage("settings-notifications", title: "Notifications", in: app)
        let restored = app.switches["Limit exhausted"]
        XCTAssertTrue(scrollTo(restored, in: app, towardStart: false))
        XCTAssertEqual(restored.value as? String, "0")
        app.navigationBars["Notifications"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        let layout = app.segmentedControls["settings-overview-layout"]
        XCTAssertTrue(scrollTo(layout, in: app, towardStart: false))
        XCTAssertTrue(layout.buttons["Dials"].isSelected)
        let tier = app.switches["Show subscription tier"]
        XCTAssertTrue(scrollTo(tier, in: app, towardStart: false))
        XCTAssertEqual(tier.value as? String, "0")
        let restoredTrace = settingsTrace(in: app)
        for preference in ["syncIntervalMinutes=180", "overviewCreditLayout=compact",
                           "overviewShowFirst=creditAccounts", "percentDisplay=used",
                           "statusIconsEnabled=true", "pinnedAccountKeys.count=1",
                           "providerIcons.count=1", "notifications.mutedAccountIDs.count=1",
                           "notifications.notifyBelow20Percent=false"] {
            XCTAssertTrue(restoredTrace.contains(preference), "\(preference); \(restoredTrace)")
        }
    }

    func testTheAppLaunches() {
        let app = launch()

        XCTAssertEqual(app.state, .runningForeground, "the app should still be running")
    }

    func testProviderIconSelectionPersists() {
        var app = launch()
        defer { app.terminate() }
        tabButton("Settings", in: app).tap()
        let providerIcons = app.buttons["settings-provider-icons"]
        XCTAssertTrue(scrollTo(providerIcons, in: app, towardStart: false))
        providerIcons.tap()
        let alternative = app.buttons["Claude · Color"]
        XCTAssertTrue(scrollTo(alternative, in: app, towardStart: false))
        alternative.tap()
        XCTAssertEqual(alternative.value as? String, "Selected")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Provider icon choice"
        attachment.lifetime = .keepAlways
        add(attachment)
        app.terminate()
        app = launch()
        tabButton("Settings", in: app).tap()
        let restoredProviderIcons = app.buttons["settings-provider-icons"]
        XCTAssertTrue(scrollTo(restoredProviderIcons, in: app, towardStart: false))
        restoredProviderIcons.tap()
        let restored = app.buttons["Claude · Color"]
        XCTAssertTrue(scrollTo(restored, in: app, towardStart: false))
        XCTAssertEqual(restored.value as? String, "Selected")
        let picker = app.navigationBars["Provider icons"]
        picker.buttons.firstMatch.tap()
        XCTAssertTrue(scrollTo(restoredProviderIcons, in: app, towardStart: false))
        let animation = app.switches["settings-animate-claude-code-icon"]
        XCTAssertFalse(animation.exists)
        restoredProviderIcons.tap()
        let defaultIcon = app.buttons["Claude Code · Color"]
        XCTAssertTrue(scrollTo(defaultIcon, in: app, towardStart: true))
        defaultIcon.tap()
        XCTAssertEqual(defaultIcon.value as? String, "Selected")
        picker.buttons.firstMatch.tap()
        XCTAssertTrue(scrollTo(animation, in: app, towardStart: false))
    }

    func testClaudeAnimationSwitchAndSettingsSamples() {
        let app = launch(["-marketing-demo", "-claude-mood-demo", "-motion-log"])
        defer { app.terminate() }
        tabButton("Settings", in: app).tap()
        let toggle = app.switches["settings-animate-claude-code-icon"]
        XCTAssertTrue(scrollTo(toggle, in: app, towardStart: false))
        XCTAssertEqual(toggle.value as? String, "1")
        let log = app.staticTexts["motion-log"]
        func expectDecision(_ decision: String) {
            let observed = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label CONTAINS %@", decision), object: log)
            XCTAssertEqual(XCTWaiter.wait(for: [observed], timeout: 10), .completed, "\(decision); \(log.label)")
        }
        expectDecision("claude:provider:provider:asleep animated")

        setSwitch("settings-animate-claude-code-icon", to: false, in: app, initially: true)
        expectDecision("claude:provider:provider:asleep still")
        let list = app.descendants(matching: .any)["settings-preview-list"].firstMatch
        XCTAssertTrue(scrollTo(list, in: app, towardStart: false))
        expectDecision("claude:preview-list:preview-claude:tired still")
        selectSegment("Dials", in: "settings-overview-layout", app: app, towardStart: true)
        let dial = app.descendants(matching: .any)["settings-preview-dial-preview-claude"].firstMatch
        XCTAssertTrue(scrollTo(dial, in: app, towardStart: false))
        expectDecision("claude:preview-dial:preview-claude:tired still")
        tabButton("Overview", in: app).tap()
        XCTAssertTrue(app.buttons["overview-dial-demo-claude-exhausted"].waitForExistence(timeout: 10))
        expectDecision("claude:dial:demo-claude-exhausted:asleep still")
    }

    func testQuickNativeClaudeSwitchTapEmitsOneChange() {
        let app = launch([
            "-marketing-demo", "-claude-mood-demo", "-motion-log", "-settings-native-control-trace"
        ])
        defer { app.terminate() }
        tabButton("Settings", in: app).tap()
        let toggle = app.switches["settings-animate-claude-code-icon"]
        let bottomTabs = bottomTabBarFrame(in: app)
        XCTAssertTrue(scrollTo(toggle, in: app, towardStart: false, requireFullyVisible: true))
        XCTAssertEqual(toggle.value as? String, "1")
        let log = app.staticTexts["motion-log"]
        let animated = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "claude:provider:provider:asleep animated"),
            object: log)
        XCTAssertEqual(XCTWaiter.wait(for: [animated], timeout: 10), .completed, log.label)

        let tapFrame = toggle.frame
        let offset = CGVector(dx: 0.9, dy: 0.5)
        let point = CGPoint(x: tapFrame.minX + tapFrame.width * offset.dx,
                            y: tapFrame.minY + tapFrame.height * offset.dy)
        let began = ProcessInfo.processInfo.systemUptime
        // Keep the quick XCUI tap contract: no longer press and no second attempt.
        toggle.coordinate(withNormalizedOffset: offset).tap()
        let uptime = "\(began)–\(ProcessInfo.processInfo.systemUptime)"
        guard waitForSetting(toggle, in: app, matches: { (toggle.value as? String) == "0" }) else {
            reportControlFailure("One quick native Claude switch tap must turn it off",
                                 control: toggle, in: app, tapFrame: tapFrame, bottomTabs: bottomTabs,
                                 tapPoint: point, tapUptime: uptime)
            return
        }

        let trace = settingsTrace(in: app)
        let attachment = XCTAttachment(string: trace)
        attachment.name = "Quick native Claude switch tap \(uptime)"
        attachment.lifetime = .keepAlways
        add(attachment)
        let lines = trace.components(separatedBy: "\n")
        let observed = lines.filter { $0.contains("native switch observed ") }
        let valueChanges = lines.filter { $0.contains("native switch valueChanged ") }
        let effectiveChanges = lines.filter {
            $0.contains("settings didSet source=control edit ") && $0.contains("animateClaudeCodeIcon=")
        }
        let postDispatch = lines.filter { $0.contains("native switch post-dispatch ") }
        XCTAssertEqual(observed.count, 1, "The probe must observe the one native switch touch")
        XCTAssertEqual(valueChanges.count, 1, "One quick tap must emit exactly one native valueChanged")
        XCTAssertTrue(valueChanges.first?.contains("switchOn=false") == true)
        XCTAssertEqual(effectiveChanges.count, 1, "One quick tap must change the bound field exactly once")
        XCTAssertTrue(effectiveChanges.first?.contains("animateClaudeCodeIcon=false") == true)
        XCTAssertEqual(postDispatch.count, 1, "Capture the first main-loop turn after native ended dispatch")
        XCTAssertTrue(postDispatch.first?.contains("phase=ended") == true)
        XCTAssertTrue(app.navigationBars["Settings"].exists)
    }

    func testQuickNativeCreditsSegmentAndMenuSelectionsTraceBindingEdits() {
        let app = launch([
            "-marketing-demo", "-overview-credits-demo", "-reduce-motion", "-settings-native-control-trace"
        ])
        defer { app.terminate() }
        tabButton("Settings", in: app).tap()
        let layout = app.segmentedControls["settings-overview-credit-layout"]
        XCTAssertTrue(scrollTo(layout, in: app, towardStart: false,
                               requireFullyVisible: true))
        XCTAssertTrue(layout.buttons["Normal"].isSelected)
        selectSegment("Compact", in: "settings-overview-credit-layout", app: app,
                      towardStart: false, quickTap: true)
        selectMenuOption("Credit accounts", in: "settings-overview-show-first", app: app, quickTap: true)

        let trace = settingsTrace(in: app)
        let lines = trace.components(separatedBy: "\n")
        let segments = lines.filter {
            $0.contains("native segment observed ") && $0.contains("axID=settings-overview-credit-layout ")
        }
        XCTAssertEqual(segments.count, 1, trace)
        let segmentChanges = lines.filter {
            $0.contains("native segment valueChanged ") && $0.contains("axID=settings-overview-credit-layout ")
        }
        XCTAssertEqual(segmentChanges.count, 1, trace)
        XCTAssertTrue(segmentChanges.first?.contains("selectedSegmentIndex=1") == true, trace)
        if let observed = segments.first {
            for key in ["touchID=", "control="] {
                let identity = observed.components(separatedBy: " ").first { $0.hasPrefix(key) }
                XCTAssertNotNil(identity, trace)
                if let identity { XCTAssertTrue(segmentChanges.first?.contains(identity) == true, trace) }
            }
        }
        let menu = lines.first {
            ($0.contains("native menu observed ") || $0.contains("native unavailable observed "))
                && $0.contains("axID=settings-overview-show-first ")
        }
        XCTAssertNotNil(menu, "The menu must identify its actual native view, including an unavailable UIControl: \(trace)")
        for (field, value) in [("overviewCreditLayout", "compact"), ("overviewShowFirst", "creditAccounts")] {
            let edits = lines.filter {
                $0.contains("settings didSet source=control edit ") && $0.contains("\(field)=")
            }
            XCTAssertEqual(edits.count, 1, trace)
            XCTAssertTrue(edits.first?.contains("\(field)=\(value)") == true, trace)
            XCTAssertEqual(lines.filter {
                $0.contains("native first-binding ") && $0.contains("field=\(field) ")
            }.count, 1, trace)
        }
        XCTAssertTrue(lines.contains {
            $0.contains("native segment post-dispatch ") && $0.contains("phase=ended ")
                && $0.contains("axID=settings-overview-credit-layout ")
        }, trace)
        // A UIButton primary action opens a menu; it is not proof of a selected private menu item.
        XCTAssertTrue(app.navigationBars["Settings"].exists)
    }

    func testMissingNativeMenuChoiceAttachesFailureTrace() {
        let app = launch([
            "-marketing-demo", "-overview-credits-demo", "-reduce-motion", "-settings-native-control-trace"
        ])
        defer { app.terminate() }
        tabButton("Settings", in: app).tap()
        let options = XCTExpectedFailure.Options()
        options.issueMatcher = { issue in
            issue.compactDescription.contains("Missing menu option Unavailable diagnostic choice in settings-overview-show-first")
        }
        XCTExpectFailure("Exercise the real missing-choice screenshot and trace attachment path", options: options) {
            self.selectMenuOption("Unavailable diagnostic choice", in: "settings-overview-show-first",
                                  app: app, quickTap: true)
        }
        let trace = settingsTrace(in: app)
        XCTAssertTrue(trace.components(separatedBy: "\n").contains {
            ($0.contains("native menu observed ") || $0.contains("native unavailable observed "))
                && $0.contains("axID=settings-overview-show-first ")
        }, trace)
        XCTAssertFalse(trace.contains("settings didSet source=control edit "), trace)
    }

    func testMeasureSettingsPreviewMainThreadGaps() {
        executionTimeAllowance = 280
        for variant in ["animated", "still", "no-figure"] {
            let app = launch([
                "-marketing-demo", "-claude-mood-demo", "-motion-log", "-settings-gap-mode", variant
            ])
            defer { app.terminate() }
            tabButton("Settings", in: app).tap()
            XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
            let list = app.descendants(matching: .any)["settings-preview-list"].firstMatch
            XCTAssertTrue(scrollTo(list, in: app, towardStart: false))
            // Anchor the Claude heading, not the potentially taller-than-screen preview panel.
            let claude = list.staticTexts.matching(
                NSPredicate(format: "label == %@ OR label == %@", "Claude", "Claude Pro")).firstMatch
            XCTAssertTrue(scrollTo(claude, in: app, towardStart: true,
                                   requireFullyVisible: true))
            if variant != "no-figure" {
                let decision = "claude:preview-list:preview-claude:tired \(variant == "animated" ? "animated" : "still")"
                let log = app.staticTexts["motion-log"]
                let observed = XCTNSPredicateExpectation(
                    predicate: NSPredicate(format: "label CONTAINS %@", decision), object: log)
                XCTAssertEqual(XCTWaiter.wait(for: [observed], timeout: 10), .completed,
                               "\(variant) setup must expose the Claude list preview; \(log.label)")
            }

            // Let setup settle, then sleep only in the runner: AX queries would disturb the app.
            Thread.sleep(forTimeInterval: 2)
            let begin = ProcessInfo.processInfo.systemUptime
            print("[settings-gap-window] variant=\(variant) begin=\(begin)")
            Thread.sleep(forTimeInterval: 32)
            let end = ProcessInfo.processInfo.systemUptime
            print("[settings-gap-window] variant=\(variant) begin=\(begin) end=\(end)")

            let trace = settingsTrace(in: app)
            let attachment = XCTAttachment(string: trace)
            attachment.name = "Settings gaps \(variant)"
            attachment.lifetime = .keepAlways
            add(attachment)
            // A bucket covers [second, second + 1); exclude both boundary-straddling bins.
            let samples = trace.components(separatedBy: "\n").filter { line in
                guard line.contains("gap bucket variant=\(variant) "),
                      let field = line.split(separator: " ").first(where: { $0.hasPrefix("second=") }),
                      let second = Double(field.dropFirst("second=".count)) else { return false }
                return second >= begin && second + 1 <= end
            }
            XCTAssertFalse(samples.isEmpty, "\(variant) must record complete steady-state gap buckets")
            for sample in samples {
                print("[settings-gap-sample] \(sample)")
            }
        }
    }

    func testAllThreeDestinationsExist() {
        // The shell from the reference design. If navigation failed to build, the tab bar is the
        // first thing missing, and every other query would fail for a reason that reads as
        // unrelated.
        let app = launch()

        for tab in ["Overview", "Resets", "Settings"] {
            XCTAssertTrue(
                tabButton(tab, in: app).waitForExistence(timeout: 10),
                "the \(tab) tab should be reachable")
        }
        XCTAssertFalse(app.tabBars.buttons["Accounts"].exists)
    }

    func testEachScreenOpensWithNoAccountsConnected() {
        // The state every user sees first, on a fresh install with nothing signed in — and the
        // one most likely to divide by a count of zero or unwrap an empty list.
        let app = launch()
        XCTAssertTrue(app.staticTexts["No accounts yet"].waitForExistence(timeout: 10))
        XCTAssertTrue(scrollTo(app.buttons["overview-add-account"], in: app))

        for tab in ["Resets", "Settings", "Overview"] {
            let button = tabButton(tab, in: app)
            XCTAssertTrue(button.waitForExistence(timeout: 10), "\(tab) should exist")
            button.tap()
            XCTAssertTrue(app.navigationBars[tab].waitForExistence(timeout: 10))
            XCTAssertEqual(
                app.state, .runningForeground, "the app should survive opening \(tab)")
        }
    }

    func testReorderStartsUnfilteredAndKeepsTheDropUntilAutomaticOrderIsChosen() {
        let app = launch(["-marketing-demo", "-overview-expired-demo", "-reduce-motion"])
        defer { app.terminate() }
        let reorder = app.buttons["overview-reorder"]
        let done = app.buttons["overview-reorder-done"]
        let automatic = app.buttons["overview-automatic-order"]
        let attention = app.buttons["overview-filter-needsAttention"]
        XCTAssertTrue(attention.waitForExistence(timeout: 10))
        attention.tap()
        reorder.tap()
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        XCTAssertFalse(attention.exists)
        XCTAssertFalse(automatic.exists)
        let codex = app.buttons["Reorder OpenAI Codex Plus"]
        let claude = app.buttons["Reorder Claude Pro"]
        XCTAssertTrue(codex.waitForExistence(timeout: 10))
        XCTAssertTrue(claude.waitForExistence(timeout: 10))
        XCTAssertLessThan(codex.frame.minY, claude.frame.minY)
        app.descendants(matching: .any)["overview-account-demo-claude"].firstMatch.tap()
        XCTAssertTrue(done.exists)
        XCTAssertFalse(app.navigationBars["Account details"].exists)
        let start = claude.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = codex.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1))
        start.press(forDuration: 0.3, thenDragTo: end)
        XCTAssertTrue(automatic.waitForExistence(timeout: 10))
        done.tap()
        let first = app.buttons["overview-account-demo-claude"]
        let second = app.buttons["overview-account-demo-codex"]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertLessThan(first.frame.minY, second.frame.minY)
        XCTAssertEqual(app.buttons["overview-filter-all"].value as? String, "Selected")
        reorder.tap()
        XCTAssertTrue(automatic.waitForExistence(timeout: 10))
        automatic.tap()
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        XCTAssertLessThan(second.frame.minY, first.frame.minY)
    }

    func testDialsUseTheSameEditorAndLeavingOverviewEndsIt() {
        let app = launch(["-marketing-demo", "-overview-expired-demo", "-reduce-motion"])
        defer { app.terminate() }
        tabButton("Settings", in: app).tap()
        selectSegment("Dials", in: "settings-overview-layout", app: app, towardStart: false)
        tabButton("Overview", in: app).tap()
        let dial = app.buttons["overview-dial-demo-codex"]
        XCTAssertTrue(dial.waitForExistence(timeout: 10))
        XCTAssertTrue(scrollTo(app.buttons["overview-sync-cliproxy"], in: app, towardStart: false))
        app.buttons["overview-reorder"].tap()
        XCTAssertTrue(app.buttons["Reorder OpenAI Codex Plus"].waitForExistence(timeout: 10))
        XCTAssertFalse(dial.exists)
        tabButton("Settings", in: app).tap()
        tabButton("Overview", in: app).tap()
        XCTAssertTrue(dial.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["overview-reorder-done"].exists)
    }

    func testOverviewSyncOpensCliProxyAndBackReturnsToOverview() {
        for arguments in [["-fixture-cliproxy"], ["-marketing-demo", "-overview-empty-demo", "-fixture-cliproxy"]] {
            let app = launch(arguments)
            defer { app.terminate() }
            let add = app.buttons["overview-add-account"]
            let sync = app.buttons["overview-sync-cliproxy"]
            XCTAssertTrue(add.waitForExistence(timeout: 10))
            XCTAssertFalse(app.buttons["overview-reorder"].exists)
            XCTAssertTrue(scrollTo(sync, in: app, towardStart: false, requireFullyVisible: true))
            XCTAssertEqual(sync.label, "Sync CLIProxyAPI")
            XCTAssertGreaterThanOrEqual(sync.frame.minY, add.frame.maxY)
            sync.tap()
            let page = app.navigationBars["CLIProxyAPI"]
            XCTAssertTrue(page.waitForExistence(timeout: 10))
            XCTAssertTrue(scrollTo(app.textFields["cliproxy-address"], in: app))
            page.buttons.firstMatch.tap()
            XCTAssertTrue(app.navigationBars["Overview"].waitForExistence(timeout: 10))
            XCTAssertTrue(sync.waitForExistence(timeout: 10))
        }
    }

    func testOverviewFiltersShowMatchingAccounts() {
        let app = launch(["-marketing-demo", "-overview-expired-demo"])
        let codex = app.buttons["overview-account-demo-codex"]
        let claude = app.buttons["overview-account-demo-claude"]
        XCTAssertTrue(codex.waitForExistence(timeout: 10))
        XCTAssertTrue(claude.waitForExistence(timeout: 10))
        let attention = app.buttons["overview-filter-needsAttention"]
        attention.tap()
        XCTAssertEqual(attention.value as? String, "Selected")
        XCTAssertTrue(codex.waitForExistence(timeout: 10))
        let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: claude)
        XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: 10), .completed)
        let resets = app.buttons["overview-filter-resetsToday"]
        resets.tap()
        XCTAssertEqual(resets.value as? String, "Selected")
        XCTAssertTrue(claude.waitForExistence(timeout: 10))
        let all = app.buttons["overview-filter-all"]
        all.tap()
        XCTAssertEqual(all.value as? String, "Selected")
        XCTAssertTrue(codex.waitForExistence(timeout: 10))
        XCTAssertTrue(claude.waitForExistence(timeout: 10))
    }

    func testDisplayAndOverviewPreviewsFollowNativeSettings() {
        let app = launch(["-marketing-demo", "-overview-expired-demo"])
        defer { app.terminate() }
        tabButton("Settings", in: app).tap()
        selectSegment("Used", in: "settings-percent-display", app: app, towardStart: false)
        let displayPreview = app.descendants(matching: .any)["settings-display-preview"].firstMatch
        XCTAssertTrue(scrollTo(displayPreview, in: app, towardStart: false))
        XCTAssertTrue(displayPreview.staticTexts["82%"].waitForExistence(timeout: 10))
        XCTAssertTrue(displayPreview.staticTexts["used"].exists)
        XCTAssertFalse(displayPreview.staticTexts["18%"].exists)
        selectSegment("Left", in: "settings-percent-display", app: app, towardStart: true)
        XCTAssertTrue(scrollTo(displayPreview, in: app, towardStart: false))
        XCTAssertTrue(displayPreview.staticTexts["18%"].waitForExistence(timeout: 10))
        XCTAssertTrue(displayPreview.staticTexts["left"].exists)
        XCTAssertFalse(displayPreview.staticTexts["82%"].exists)
        selectSegment("Used", in: "settings-percent-display", app: app, towardStart: true)
        selectSegment("List", in: "settings-overview-layout", app: app, towardStart: false)
        let listPreview = app.descendants(matching: .any)["settings-preview-list"].firstMatch
        setSwitch("Show subscription tier", to: true, in: app)
        XCTAssertTrue(scrollTo(listPreview, in: app, towardStart: false))
        let tieredTitle = listPreview.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "Claude Pro")).firstMatch
        XCTAssertTrue(tieredTitle.waitForExistence(timeout: 10))
        setSwitch("Show subscription tier", to: false, in: app)
        XCTAssertTrue(scrollTo(listPreview, in: app, towardStart: false))
        XCTAssertTrue(listPreview.staticTexts["Claude"].exists)
        XCTAssertFalse(tieredTitle.exists)
        setSwitch("Show subscription tier", to: true, in: app)
        selectSegment("Dials", in: "settings-overview-layout", app: app, towardStart: true)
        let dialsPreview = app.descendants(matching: .any)["settings-preview-dials"].firstMatch
        XCTAssertTrue(scrollTo(dialsPreview, in: app, towardStart: false))
        let previewClaude = app.descendants(matching: .any)["settings-preview-dial-preview-claude"].firstMatch
        XCTAssertTrue(scrollTo(previewClaude, in: app))
        XCTAssertEqual(previewClaude.label, "Claude")
        XCTAssertTrue((previewClaude.value as? String)?.contains("82% used") == true)
        let previewCodex = app.descendants(matching: .any)["settings-preview-dial-preview-codex"].firstMatch
        XCTAssertTrue(scrollTo(previewCodex, in: app))
        XCTAssertEqual(previewCodex.label, "OpenAI Codex")
        XCTAssertTrue((previewCodex.value as? String)?.contains("56% used") == true)
        XCTAssertFalse(dialsPreview.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "Claude Pro")).firstMatch.exists)
        setSwitch("Show subscription tier", to: false, in: app)
        XCTAssertTrue(scrollTo(previewClaude, in: app, towardStart: false))
        XCTAssertEqual(previewClaude.label, "Claude")
        setSwitch("Show subscription tier", to: true, in: app)
    }

    func testDialsKeepAccountActionsAndReturnToUnfilteredList() {
        let app = launch(["-marketing-demo", "-overview-expired-demo", "-reduce-motion"])
        defer { app.terminate() }
        let codexRow = app.buttons["overview-account-demo-codex"]
        let claudeRow = app.buttons["overview-account-demo-claude"]
        XCTAssertTrue(codexRow.waitForExistence(timeout: 10))
        XCTAssertTrue(claudeRow.waitForExistence(timeout: 10))
        codexRow.tap()
        XCTAssertTrue(app.navigationBars["Account details"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["account-title-demo-codex"].waitForExistence(timeout: 10))
        app.buttons["overview-close-detail"].tap()
        XCTAssertTrue(app.navigationBars["Overview"].waitForExistence(timeout: 10))
        let attention = app.buttons["overview-filter-needsAttention"]
        attention.tap()
        XCTAssertEqual(attention.value as? String, "Selected")
        let filtered = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: claudeRow)
        XCTAssertEqual(XCTWaiter.wait(for: [filtered], timeout: 10), .completed)

        tabButton("Settings", in: app).tap()
        selectSegment("Used", in: "settings-percent-display", app: app, towardStart: false)
        selectSegment("Dials", in: "settings-overview-layout", app: app, towardStart: false)
        tabButton("Overview", in: app).tap()
        XCTAssertFalse(app.buttons["overview-filter-all"].exists)
        XCTAssertFalse(app.buttons["overview-filter-needsAttention"].exists)
        XCTAssertFalse(app.buttons["overview-filter-resetsToday"].exists)
        let codex = app.buttons["overview-dial-demo-codex"]
        let claude = app.buttons["overview-dial-demo-claude"]
        XCTAssertTrue(scrollTo(codex, in: app))
        XCTAssertEqual(codex.label, "OpenAI Codex")
        XCTAssertTrue((codex.value as? String)?.contains("used") == true)
        XCTAssertTrue((codex.value as? String)?.contains("Reconnect") == true)
        XCTAssertTrue(scrollTo(claude, in: app))
        XCTAssertEqual(claude.label, "Claude")
        XCTAssertTrue((claude.value as? String)?.contains("82% used") == true)
        XCTAssertTrue(scrollTo(codex, in: app))
        codex.tap()
        XCTAssertTrue(app.navigationBars["Account details"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["account-title-demo-codex"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Account actions"].exists)
        app.buttons["overview-close-detail"].tap()
        XCTAssertTrue(app.navigationBars["Overview"].waitForExistence(timeout: 10))
        let add = app.buttons["overview-add-account"]
        XCTAssertTrue(scrollTo(add, in: app, towardStart: false))
        add.tap()
        XCTAssertTrue(app.navigationBars["Add account"].waitForExistence(timeout: 10))
        let picker = app.scrollViews["provider-picker-scroll"]
        XCTAssertTrue(scrollTo(picker.staticTexts["OpenAI Codex"], in: app))
        app.buttons["Cancel"].tap()
        let caption = app.staticTexts["Each dial shows the account’s headline. Tap one for every window and its resets."]
        XCTAssertTrue(scrollTo(caption, in: app, towardStart: false))

        tabButton("Settings", in: app).tap()
        // Display is above the Layout picker reached before switching tabs.
        selectSegment("Left", in: "settings-percent-display", app: app, towardStart: true)
        tabButton("Overview", in: app).tap()
        XCTAssertTrue(scrollTo(claude, in: app))
        XCTAssertEqual(claude.label, "Claude")
        XCTAssertTrue((claude.value as? String)?.contains("18% remaining") == true)
        tabButton("Settings", in: app).tap()
        selectSegment("List", in: "settings-overview-layout", app: app, towardStart: false)
        tabButton("Overview", in: app).tap()
        let all = app.buttons["overview-filter-all"]
        XCTAssertTrue(scrollTo(all, in: app, towardStart: true), "List must expose its All filter after returning from Dials")
        XCTAssertEqual(all.value as? String, "Selected")
        XCTAssertTrue(scrollTo(codexRow, in: app))
        XCTAssertTrue(scrollTo(claudeRow, in: app))
    }

    func testOverviewLayoutPersistsWithoutDemoAccounts() {
        var app = launch()
        XCTAssertTrue(app.staticTexts["No accounts yet"].waitForExistence(timeout: 10))
        tabButton("Settings", in: app).tap()
        let layout = app.segmentedControls["settings-overview-layout"]
        XCTAssertTrue(scrollTo(layout, in: app, towardStart: false))
        XCTAssertTrue(layout.buttons["List"].isSelected)
        defer {
            selectSegment("List", in: "settings-overview-layout", app: app, towardStart: false)
            XCTAssertTrue(app.descendants(matching: .any)["settings-overview-layout-saved"].firstMatch.waitForExistence(timeout: 10))
            XCTAssertTrue(scrollTo(app.descendants(matching: .any)["settings-preview-list"].firstMatch, in: app, towardStart: false))
        }
        selectSegment("Dials", in: "settings-overview-layout", app: app)
        XCTAssertTrue(app.descendants(matching: .any)["settings-overview-layout-saved"].firstMatch.waitForExistence(timeout: 10))
        let preview = app.descendants(matching: .any)["settings-preview-dials"].firstMatch
        XCTAssertTrue(scrollTo(preview, in: app, towardStart: false))
        XCTAssertFalse(app.descendants(matching: .any)["settings-preview-list"].firstMatch.exists)
        app.terminate()

        app = launch()
        XCTAssertTrue(app.staticTexts["No accounts yet"].waitForExistence(timeout: 10))
        tabButton("Settings", in: app).tap()
        let restored = app.segmentedControls["settings-overview-layout"]
        XCTAssertTrue(scrollTo(restored, in: app, towardStart: false))
        XCTAssertTrue(restored.buttons["Dials"].isSelected)
        let restoredPreview = app.descendants(matching: .any)["settings-preview-dials"].firstMatch
        XCTAssertTrue(scrollTo(restoredPreview, in: app, towardStart: false))
        let claude = app.descendants(matching: .any)["settings-preview-dial-preview-claude"].firstMatch
        let codex = app.descendants(matching: .any)["settings-preview-dial-preview-codex"].firstMatch
        XCTAssertTrue(claude.waitForExistence(timeout: 10))
        XCTAssertTrue(codex.waitForExistence(timeout: 10))
        XCTAssertEqual(claude.label, "Claude")
        XCTAssertEqual(codex.label, "OpenAI Codex")
        XCTAssertFalse(app.buttons["overview-dial-demo-claude"].exists)
        XCTAssertFalse(app.buttons["overview-dial-demo-codex"].exists)
    }

    func testAccessibilityTextReflowsDialsIntoOneColumn() {
        let app = XCUIApplication()
        app.launchArguments += diagnosticLaunchArguments + [
            "-marketing-demo", "-overview-expired-demo", "-settings-native-control-trace",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"
        ]
        app.launch()
        waitForOrientation(app, landscape: false)
        tabButton("Settings", in: app).tap()
        selectSegment("Dials", in: "settings-overview-layout", app: app, towardStart: false)
        tabButton("Overview", in: app).tap()
        defer {
            tabButton("Settings", in: app).tap()
            selectSegment("List", in: "settings-overview-layout", app: app)
        }

        let codex = app.buttons["overview-dial-demo-codex"]
        let claude = app.buttons["overview-dial-demo-claude"]
        XCTAssertTrue(scrollTo(codex, in: app))
        XCTAssertTrue(scrollTo(claude, in: app))
        let first = codex.frame
        let second = claude.frame
        XCTAssertGreaterThan(first.width, 0)
        XCTAssertGreaterThan(first.height, 0)
        XCTAssertGreaterThan(second.height, 0)
        XCTAssertEqual(first.minX, second.minX, accuracy: 1)
        XCTAssertEqual(first.width, second.width, accuracy: 1)
        XCTAssertGreaterThan(first.width, app.frame.width / 2)
        XCTAssertGreaterThanOrEqual(max(first.minY, second.minY), min(first.maxY, second.maxY),
                                   "large accessibility text should stack the real dial tiles, not place them side by side")
        XCTAssertTrue(scrollTo(app.buttons["overview-add-account"], in: app))
    }

    func testCreditsUsesBothLayoutsAndCollapsesOnReturn() {
        let app = launch(["-marketing-demo", "-overview-credits-demo", "-reduce-motion"])
        defer { app.terminate() }
        let row = app.buttons["overview-account-demo-claude"]
        let compact = app.buttons["overview-credits-compact"]
        let collapse = app.buttons["overview-credits-collapse"]
        let heading = app.staticTexts["overview-credits-heading"]
        let manage = app.buttons["overview-manage-credit-accounts"]
        XCTAssertTrue(scrollTo(row, in: app, towardStart: false))
        XCTAssertLessThan(row.frame.minY, heading.frame.minY)
        XCTAssertTrue(scrollTo(heading, in: app, towardStart: false), "Normal must offer the full Credits block")
        XCTAssertTrue(scrollTo(manage, in: app, towardStart: false), "Normal must link to credit management")

        tabButton("Settings", in: app).tap()
        selectSegment("Compact", in: "settings-overview-credit-layout", app: app, towardStart: false)
        let preview = app.descendants(matching: .any)["settings-credits-compact"].firstMatch
        XCTAssertTrue(scrollTo(preview, in: app, towardStart: false), "the live preview must switch to Compact")
        let claude = app.staticTexts["Claude Pro"].firstMatch
        XCTAssertLessThan(claude.frame.minY, preview.frame.minY)
        selectMenuOption("Credit accounts", in: "settings-overview-show-first", app: app)
        XCTAssertTrue(scrollTo(preview, in: app, towardStart: false))
        XCTAssertLessThan(preview.frame.minY, claude.frame.minY)

        tabButton("Overview", in: app).tap()
        XCTAssertTrue(scrollTo(row, in: app, towardStart: true))
        XCTAssertLessThan(compact.frame.minY, row.frame.minY)
        XCTAssertTrue(scrollTo(compact, in: app, towardStart: true))
        XCTAssertEqual(compact.label, "Credits · 3 balances")
        XCTAssertTrue((compact.value as? String)?.contains("DeepSeek $3.18") == true)
        XCTAssertFalse(heading.exists)
        compact.tap()
        XCTAssertTrue(scrollTo(collapse, in: app))
        XCTAssertTrue(heading.exists)
        XCTAssertTrue(app.staticTexts["$3.18"].exists)
        XCTAssertTrue(scrollTo(manage, in: app, towardStart: false), "Expanded Credits must link to credit management")
        manage.tap()
        let management = app.navigationBars["Credits"]
        XCTAssertTrue(management.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["More"].firstMatch.isHittable, "Overview must open the editable credit cards")
        // The destination has no toolbar actions; the system owns the back button's label.
        management.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Overview"].waitForExistence(timeout: 10))
        XCTAssertTrue(scrollTo(compact, in: app, towardStart: true), "Leaving to manage credits must reset expansion")
        compact.tap()
        XCTAssertTrue(scrollTo(collapse, in: app, towardStart: true))
        collapse.tap()
        XCTAssertTrue(scrollTo(compact, in: app, towardStart: true))
        compact.tap()
        XCTAssertTrue(scrollTo(collapse, in: app))
        tabButton("Resets", in: app).tap()
        tabButton("Overview", in: app).tap()
        XCTAssertTrue(scrollTo(compact, in: app))
        XCTAssertFalse(collapse.exists)

        tabButton("Settings", in: app).tap()
        selectSegment("Dials", in: "settings-overview-layout", app: app)
        tabButton("Overview", in: app).tap()
        XCTAssertTrue(scrollTo(compact, in: app))
        let dial = app.buttons["overview-dial-demo-claude"]
        XCTAssertTrue(dial.exists)
        XCTAssertLessThan(compact.frame.minY, dial.frame.minY)
    }

    func testHiddenCreditsStayManageableAndChoicesSurviveRelaunch() {
        let fixture = "-fixture-credits"
        var app = launch([fixture, "-fixture-credits-reset"])
        defer { app.terminate() }
        tabButton("Settings", in: app).tap()
        selectSegment("Compact", in: "settings-overview-credit-layout", app: app, towardStart: false)
        selectMenuOption("Credit accounts", in: "settings-overview-show-first", app: app)
        setSwitch("settings-overview-show-credits", to: false, in: app, initially: true)
        XCTAssertFalse(app.segmentedControls["settings-overview-credit-layout"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["settings-overview-show-first"].firstMatch.exists)
        XCTAssertFalse(app.descendants(matching: .any)["settings-credits-compact"].firstMatch.exists)
        XCTAssertTrue(scrollTo(app.descendants(matching: .any)["settings-overview-credits-saved"].firstMatch,
                               in: app, towardStart: false))

        let manage = app.buttons["settings-manage-credit-accounts"]
        XCTAssertTrue(scrollTo(manage, in: app, towardStart: false))
        manage.tap()
        XCTAssertTrue(app.navigationBars["Credits"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["DeepSeek"].exists)
        app.buttons["More"].tap()
        app.buttons["Edit"].tap()
        let name = app.textFields["Name"]
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        name.tap()
        name.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "DeepSeek".count) + "Tracked credits")
        app.buttons["Save"].tap()
        XCTAssertTrue(app.staticTexts["Tracked credits"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["$3.18"].exists)
        app.terminate()

        app = launch([fixture])
        XCTAssertTrue(app.staticTexts["No usage accounts yet"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["overview-credits-heading"].exists)
        XCTAssertFalse(app.buttons["overview-credits-compact"].exists)
        tabButton("Settings", in: app).tap()
        setSwitch("settings-overview-show-credits", to: true, in: app, initially: false)
        let layout = app.segmentedControls["settings-overview-credit-layout"]
        XCTAssertTrue(scrollTo(layout, in: app, towardStart: false))
        XCTAssertTrue(layout.buttons["Compact"].isSelected)
        tabButton("Overview", in: app).tap()
        let compact = app.buttons["overview-credits-compact"]
        XCTAssertTrue(scrollTo(compact, in: app))
        let usageEmpty = app.staticTexts["overview-usage-empty-title"]
        XCTAssertTrue(usageEmpty.exists)
        XCTAssertEqual(usageEmpty.label, "No usage accounts yet")
        XCTAssertLessThan(compact.frame.minY, usageEmpty.frame.minY,
                          "Credit accounts must still be first after relaunch")
        XCTAssertFalse(app.staticTexts["No prepaid balances tracked."].exists)
    }

    func testCompactCreditsWithoutBalancesUsesTheNormalEmptyState() {
        let app = launch(["-marketing-demo", "-overview-empty-demo", "-reduce-motion"])
        defer { app.terminate() }
        tabButton("Settings", in: app).tap()
        selectSegment("Compact", in: "settings-overview-credit-layout", app: app, towardStart: false)
        tabButton("Overview", in: app).tap()
        XCTAssertTrue(scrollTo(app.staticTexts["No prepaid balances tracked."], in: app))
        XCTAssertTrue(app.staticTexts["overview-credits-heading"].exists)
        XCTAssertTrue(app.buttons["overview-credits-add"].exists)
        XCTAssertFalse(app.buttons["overview-credits-compact"].exists)
    }

    func testGermanCompactCreditsReflowsAtLargestTextSize() {
        let app = XCUIApplication()
        app.launchArguments += diagnosticLaunchArguments + [
            "-marketing-demo", "-overview-credits-demo", "-overview-compact-credits-demo", "-reduce-motion",
            "-AppleLanguages", "(de)", "-AppleLocale", "de_DE",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"
        ]
        app.launch()
        defer { app.terminate() }
        let compact = app.buttons["overview-credits-compact"]
        XCTAssertTrue(scrollTo(compact, in: app))
        XCTAssertEqual(compact.label, "Guthaben · 3 Konten")
        XCTAssertTrue((compact.value as? String)?.contains("3,18") == true)
        XCTAssertGreaterThan(compact.frame.height, 88, "the German count and balance need separate lines")
        compact.tap()
        let collapse = app.buttons["overview-credits-collapse"]
        XCTAssertTrue(scrollTo(collapse, in: app))
        XCTAssertEqual(collapse.label, "Einklappen")
        collapse.tap()
        XCTAssertTrue(scrollTo(compact, in: app))
    }

    private func selectMenuOption(_ option: String, in identifier: String, app: XCUIApplication,
                                  quickTap: Bool = false) {
        defer {
            if app.launchArguments.contains("-settings-native-control-trace") { attachSettingsTrace(in: app) }
        }
        let control = app.descendants(matching: .any)[identifier].firstMatch
        let bottomTabs = bottomTabBarFrame(in: app)
        guard scrollTo(control, in: app, towardStart: false, requireFullyVisible: true) else {
            reportControlFailure("Could not reach menu \(identifier)",
                                 control: control, in: app, tapFrame: .null, bottomTabs: bottomTabs)
            return
        }
        let menuFrame = control.frame
        let openedAt: String
        if quickTap {
            let began = ProcessInfo.processInfo.systemUptime
            control.tap()
            openedAt = "\(began)–\(ProcessInfo.processInfo.systemUptime)"
        } else {
            openedAt = pressUptime { control.press(forDuration: $0) }
        }
        let choice = app.buttons.matching(identifier: option).firstMatch
        guard choice.waitForExistence(timeout: 10) else {
            reportControlFailure("Missing menu option \(option) in \(identifier)",
                                 control: control, in: app, tapFrame: menuFrame, bottomTabs: bottomTabs,
                                 tapUptime: openedAt)
            return
        }
        print("[settings-press] acknowledged uptime=\(openedAt) control=\(identifier) opened=true")
        let tapFrame = choice.frame
        let selectedAt: String
        if quickTap {
            let began = ProcessInfo.processInfo.systemUptime
            choice.tap()
            selectedAt = "\(began)–\(ProcessInfo.processInfo.systemUptime)"
        } else {
            selectedAt = pressUptime { choice.press(forDuration: $0) }
        }
        guard waitForSetting(control, in: app, matches: { control.label.contains(option) }) else {
            let message = control.exists ? "Found menu \(identifier), but it did not select \(option)"
                : "Could not find menu \(identifier) after scrolling Settings"
            reportControlFailure(message, control: control, in: app, tapFrame: tapFrame, bottomTabs: bottomTabs,
                                 tapUptime: selectedAt)
            return
        }
        print("[settings-press] acknowledged uptime=\(selectedAt) control=\(identifier) selected=\(option)")
    }

    func testDisconnectClosesDetailAfterRemovingRealStoredAccount() {
        let app = launch(["-fixture-register"])
        let row = app.buttons["overview-account-codex:fixture"]
        XCTAssertTrue(scrollTo(row, in: app))
        row.tap()
        XCTAssertTrue(app.navigationBars["Account details"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["account-title-codex:fixture"].waitForExistence(timeout: 10))
        app.buttons["Account actions"].tap()
        let remove = app.buttons["Disconnect account"]
        XCTAssertTrue(remove.waitForExistence(timeout: 10))
        remove.tap()
        let disconnect = app.buttons["Disconnect"]
        XCTAssertTrue(disconnect.waitForExistence(timeout: 10))
        disconnect.tap()
        XCTAssertTrue(app.navigationBars["Overview"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["No accounts yet"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["overview-close-detail"].exists)
        XCTAssertFalse(row.exists)
    }

    func testCliProxyPageConnectsRestoresAndRemovesAServer() {
        let app = launch(["-fixture-cliproxy"])
        defer { app.terminate() }
        tabButton("Settings", in: app).tap()
        openSettingsPage("settings-cliproxy", title: "CLIProxyAPI", in: app)
        let address = app.textFields["cliproxy-address"]
        let key = app.secureTextFields["cliproxy-key"]
        let connect = app.buttons["cliproxy-connect"]
        XCTAssertTrue(address.waitForExistence(timeout: 10))

        let emptyKey = key.value as? String
        XCTAssertTrue(scrollTo(key, in: app))
        key.tap()
        key.typeText("wrong")
        XCTAssertTrue(scrollTo(connect, in: app))
        connect.tap()
        XCTAssertTrue(app.staticTexts["Enter the address of the server."].waitForExistence(timeout: 10))
        XCTAssertNotEqual(key.value as? String, emptyKey, "nothing was sent, so the key stays")

        XCTAssertTrue(scrollTo(address, in: app))
        address.tap()
        address.typeText("https://proxy.example.test/management.html")
        XCTAssertTrue(scrollTo(connect, in: app))
        connect.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "30 minutes"))
            .firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(key.value as? String, emptyKey, "the key must not stay in the field")

        connectCliProxy(in: app)

        let restore = app.buttons["cliproxy-restore-two"]
        XCTAssertTrue(scrollTo(restore, in: app, towardStart: false))
        restore.tap()
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: restore)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 10), .completed)

        removeCliProxy(in: app)
    }

    private func connectCliProxy(in app: XCUIApplication) {
        let key = app.secureTextFields["cliproxy-key"]
        let connect = app.buttons["cliproxy-connect"]
        XCTAssertTrue(scrollTo(key, in: app))
        key.tap()
        key.typeText("fixture-key")
        XCTAssertTrue(scrollTo(connect, in: app))
        connect.tap()
        let server = app.staticTexts["cliproxy-server"]
        XCTAssertTrue(server.waitForExistence(timeout: 10))
        XCTAssertEqual(server.label, "https://proxy.example.test")
        XCTAssertFalse(key.exists)
    }

    private func removeCliProxy(in app: XCUIApplication) {
        let remove = app.buttons["cliproxy-remove"]
        XCTAssertTrue(scrollTo(remove, in: app, towardStart: false))
        remove.tap()
        let confirm = app.buttons.matching(NSPredicate(
            format: "label == %@ AND identifier != %@", "Remove server", "cliproxy-remove")).firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 10))
        confirm.tap()
        XCTAssertTrue(app.textFields["cliproxy-address"].waitForExistence(timeout: 10))
        // The form returns before removal finishes. Connect is enabled only after the store settles.
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["cliproxy-connect"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        XCTAssertFalse(app.staticTexts["cliproxy-server"].exists)
    }

    func testOverviewKeepsCliProxyOpenWhenAccountsArriveAndLeave() {
        let app = launch(["-fixture-cliproxy", "-cliproxy-start-empty"])
        defer { app.terminate() }
        let empty = app.staticTexts["No accounts yet"]
        let sync = app.buttons["overview-sync-cliproxy"]
        let page = app.navigationBars["CLIProxyAPI"]
        let overview = app.navigationBars["Overview"]
        XCTAssertTrue(empty.waitForExistence(timeout: 10))
        XCTAssertTrue(scrollTo(sync, in: app, towardStart: false, requireFullyVisible: true))
        sync.tap()
        XCTAssertTrue(page.waitForExistence(timeout: 10))
        let address = app.textFields["cliproxy-address"]
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        XCTAssertTrue(scrollTo(address, in: app))
        address.tap()
        address.typeText("https://proxy.example.test")
        connectCliProxy(in: app)

        for email in ["a***@example.test", "b***@example.test"] {
            let account = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", email)).firstMatch
            XCTAssertTrue(scrollTo(account, in: app, towardStart: false), email)
        }
        XCTAssertTrue(page.exists)
        let outcome = app.staticTexts["cliproxy-outcome"]
        XCTAssertTrue(scrollTo(outcome, in: app, towardStart: true))
        XCTAssertEqual(outcome.label, "Connected")
        page.buttons.firstMatch.tap()
        XCTAssertTrue(overview.waitForExistence(timeout: 10))
        for provider in ["codex", "claude"] {
            let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "overview-account-\(provider):")).firstMatch
            XCTAssertTrue(scrollTo(row, in: app), provider)
        }

        XCTAssertTrue(scrollTo(sync, in: app, towardStart: false, requireFullyVisible: true))
        sync.tap()
        XCTAssertTrue(page.waitForExistence(timeout: 10))
        removeCliProxy(in: app)
        XCTAssertFalse(overview.exists)
        XCTAssertTrue(page.exists)
        page.buttons.firstMatch.tap()
        XCTAssertTrue(overview.waitForExistence(timeout: 10))
        XCTAssertTrue(empty.waitForExistence(timeout: 10))
    }

    func testSyncedAccountDetailPointsToCliProxyInsteadOfReconnecting() {
        let app = launch(["-fixture-cliproxy", "-cliproxy-connected"])
        defer { app.terminate() }
        let row = app.buttons["overview-account-codex:fixture"]
        XCTAssertTrue(scrollTo(row, in: app))
        row.tap()
        XCTAssertTrue(app.staticTexts["account-via-cliproxy"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Sign in to this account again in CLIProxyAPI."].exists)
        XCTAssertFalse(app.buttons["Reset limit"].exists)
        app.buttons["Account actions"].tap()
        let remove = app.buttons["Remove account"]
        XCTAssertTrue(remove.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Reconnect account"].exists)
        remove.tap()
        let explanation = app.staticTexts["The account stays away until you restore it in Settings under CLIProxyAPI. Nothing changes on the server."]
        XCTAssertTrue(explanation.waitForExistence(timeout: 10))
        // As a popover the dialog has no Cancel button; a tap beside it cancels.
        let cancel = app.buttons["Cancel"]
        if cancel.exists {
            cancel.tap()
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.9)).tap()
        }
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: explanation)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 10), .completed)

        let link = app.buttons["account-open-cliproxy"]
        XCTAssertTrue(scrollTo(link, in: app, requireFullyVisible: true))
        link.tap()
        let page = app.navigationBars["CLIProxyAPI"]
        XCTAssertTrue(page.waitForExistence(timeout: 10))
        removeCliProxy(in: app)
        XCTAssertTrue(page.exists)
        page.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Account details"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Account unavailable"].waitForExistence(timeout: 10))
    }

    func testUnreadableRegisterDetailDoesNotClaimAccountWasRemoved() throws {
        guard #available(iOS 16.4, *) else {
            throw XCTSkip("XCUIDevice.system.open requires iOS 16.4")
        }
        let app = launch(["-fixture-register-unreadable"])
        defer { app.terminate() }
        let overviewError = app.staticTexts["overview-register-unreadable"]
        XCTAssertTrue(overviewError.waitForExistence(timeout: 10))
        XCTAssertEqual(overviewError.label, "Can't read accounts")
        XCTAssertTrue(app.staticTexts["The accounts stored on this device could not be read. Pull down to try again."].exists)
        XCTAssertFalse(app.staticTexts["No accounts yet"].exists)
        XCTAssertFalse(app.staticTexts["Nothing to monitor yet"].exists)
        XCUIDevice.shared.system.open(URL(string: "usagelimits://account/codex:fixture")!)
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if confirm.waitForExistence(timeout: 3) { confirm.tap() }
        XCTAssertTrue(app.navigationBars["Account details"].waitForExistence(timeout: 10))
        let unreadable = app.staticTexts["account-register-unreadable"]
        XCTAssertTrue(unreadable.waitForExistence(timeout: 10))
        XCTAssertEqual(unreadable.label, "Can't read accounts")
        XCTAssertTrue(app.staticTexts["The accounts stored on this device could not be read. Pull down to try again."].exists)
        XCTAssertFalse(app.staticTexts["This account is no longer on this device."].exists)
        app.buttons["overview-close-detail"].tap()
        XCTAssertTrue(app.navigationBars["Overview"].waitForExistence(timeout: 10))
        let recover = app.buttons["overview-recover-register-fixture"]
        XCTAssertTrue(recover.waitForExistence(timeout: 10))
        recover.tap()
        XCTAssertTrue(app.staticTexts["No accounts yet"].waitForExistence(timeout: 10),
                      "a successful load must clear the register error without a refresh")
        XCTAssertFalse(overviewError.exists)
    }

    func testGermanCreditOnlyOverviewNamesUsageAccountsWithoutDuplicatingAdd() {
        let app = XCUIApplication()
        app.launchArguments = diagnosticLaunchArguments + [
            "-fixture-credits", "-fixture-credits-reset",
            "-AppleLanguages", "(de)", "-AppleLocale", "de_DE"
        ]
        app.launch()
        defer { app.terminate() }
        let title = app.staticTexts["overview-usage-empty-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertEqual(title.label, "Noch keine Nutzungskonten")
        XCTAssertFalse(app.buttons["overview-add-credit"].exists)
        XCTAssertTrue(scrollTo(app.buttons["overview-credits-add"], in: app))
    }

    func testCreditOnlyOverviewKeepsOneAddRouteAcrossNormalCompactExpandedAndHidden() {
        let app = launch(["-fixture-credits", "-fixture-credits-reset"])
        defer { app.terminate() }
        let title = app.staticTexts["overview-usage-empty-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertEqual(title.label, "No usage accounts yet")
        XCTAssertFalse(app.buttons["overview-add-credit"].exists)
        let groupAdd = app.buttons["overview-credits-add"]
        XCTAssertTrue(scrollTo(groupAdd, in: app))
        groupAdd.tap()
        XCTAssertTrue(app.navigationBars["Add credit balance"].waitForExistence(timeout: 10))
        app.buttons["Cancel"].tap()
        tabButton("Settings", in: app).tap()
        selectSegment("Compact", in: "settings-overview-credit-layout", app: app, towardStart: false)
        tabButton("Overview", in: app).tap()
        let secondaryAdd = app.buttons["overview-add-credit"]
        XCTAssertTrue(scrollTo(secondaryAdd, in: app))
        XCTAssertFalse(groupAdd.exists)
        secondaryAdd.tap()
        XCTAssertTrue(app.navigationBars["Add credit balance"].waitForExistence(timeout: 10))
        app.buttons["Cancel"].tap()
        let compact = app.buttons["overview-credits-compact"]
        XCTAssertTrue(scrollTo(compact, in: app, towardStart: false))
        compact.tap()
        XCTAssertTrue(scrollTo(groupAdd, in: app))
        XCTAssertFalse(secondaryAdd.exists)
        groupAdd.tap()
        XCTAssertTrue(app.navigationBars["Add credit balance"].waitForExistence(timeout: 10))
        app.buttons["Cancel"].tap()
        let collapse = app.buttons["overview-credits-collapse"]
        XCTAssertTrue(scrollTo(collapse, in: app))
        collapse.tap()
        XCTAssertTrue(scrollTo(secondaryAdd, in: app, towardStart: true))
        XCTAssertFalse(groupAdd.exists)
        tabButton("Settings", in: app).tap()
        setSwitch("settings-overview-show-credits", to: false, in: app, initially: true)
        tabButton("Overview", in: app).tap()
        XCTAssertTrue(scrollTo(secondaryAdd, in: app))
        XCTAssertFalse(compact.exists)
        secondaryAdd.tap()
        XCTAssertTrue(app.navigationBars["Add credit balance"].waitForExistence(timeout: 10))
        app.buttons["Cancel"].tap()
    }

    func testOverviewOpensAddCredit() {
        let app = launch()
        XCTAssertTrue(app.staticTexts["No accounts yet"].waitForExistence(timeout: 10))
        XCTAssertTrue(scrollTo(app.buttons["overview-add-account"], in: app))
        XCTAssertFalse(app.buttons["overview-add-credit"].exists)
        let add = app.buttons["overview-credits-add"]
        XCTAssertTrue(scrollTo(add, in: app))
        add.tap()
        XCTAssertTrue(app.navigationBars["Add credit balance"].waitForExistence(timeout: 10))
    }

    func testNotificationsOpensProviderRulesAndReturnsToSettings() {
        let app = launch()
        defer { app.terminate() }
        tabButton("Settings", in: app).tap()
        openSettingsPage("settings-notifications", title: "Notifications", in: app)
        for identifier in ["settings-low-prepaid-balance", "settings-quiet-hours"] {
            let toggle = app.switches[identifier]
            XCTAssertTrue(scrollTo(toggle, in: app, towardStart: false, requireFullyVisible: true))
            XCTAssertTrue(toggle.isEnabled)
        }
        openSettingsPage("settings-provider-rules", title: "Provider rules", in: app)
        XCTAssertTrue(app.staticTexts["Usage providers"].waitForExistence(timeout: 10))
        XCTAssertTrue(scrollTo(app.staticTexts["Credit providers"], in: app, towardStart: false))
        app.navigationBars["Provider rules"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Notifications"].waitForExistence(timeout: 10))
        app.navigationBars["Notifications"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
    }

    func testSettingsPagesKeepRefreshPinsAndPrivacyReachable() {
        let app = launch()
        defer { app.terminate() }
        tabButton("Settings", in: app).tap()
        openSettingsPage("settings-refresh", title: "Refresh", in: app)
        let note = app.staticTexts["iOS decides when to refresh and may refresh less often."]
        XCTAssertTrue(scrollTo(note, in: app))
        app.navigationBars["Refresh"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))

        openSettingsPage("settings-backup", title: "Backup & privacy", in: app)
        let privacy = app.staticTexts["Tokens are stored in the keychain and excluded from backups and device transfer. Moving to a new phone means signing in again."]
        XCTAssertTrue(scrollTo(privacy, in: app, towardStart: false))
        app.navigationBars["Backup & privacy"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))

        openSettingsPage("settings-lock-screen", title: "Lock Screen", in: app)
        XCTAssertTrue(scrollTo(app.switches["Show pinned accounts"], in: app))
        let creditPicker = app.descendants(matching: .any)["settings-lock-screen-credit"].firstMatch
        XCTAssertTrue(scrollTo(creditPicker, in: app, towardStart: false))
    }

    func testTheSettingsScreenOffersTheDisplaySwitches() {
        // The tier switch stays. Reset stamps are now always available in Overview.
        let app = launch()

        let settings = tabButton("Settings", in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()

        XCTAssertTrue(scrollTo(app.switches["Show subscription tier"], in: app, towardStart: false))
        XCTAssertTrue(scrollTo(app.segmentedControls["settings-percent-display"], in: app, towardStart: true))
        XCTAssertFalse(app.switches["Show renewal time"].exists)
    }

    func testTheAddAccountSheetOffersEveryProvider() {
        // Overview must still reach every provider's sign-in path.
        let app = launch()
        XCTAssertTrue(app.staticTexts["No accounts yet"].waitForExistence(timeout: 10))

        let add = app.buttons["overview-add-account"]
        XCTAssertTrue(scrollTo(add, in: app), "the add-account button should be there")
        add.tap()

        XCTAssertTrue(
            app.navigationBars["Add account"].waitForExistence(timeout: 10),
            "the add-account sheet should open")

        for provider in ["OpenAI Codex", "Claude", "Antigravity", "Grok", "Kimi", "Devin", "Meta Muse", "Z.ai GLM", "OpenCode Go"] {
            XCTAssertTrue(
                scrollTo(app.staticTexts[provider], in: app, towardStart: false),
                "\(provider) should be offered")
        }
    }

    func testLandscapeAndLargeTextKeepTheProviderPickerReachable() {
        let app = XCUIApplication()
        app.launchArguments += diagnosticLaunchArguments + [
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"
        ]
        app.launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        waitForOrientation(app, landscape: true)
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(app.staticTexts["No accounts yet"].waitForExistence(timeout: 10))
        let add = app.buttons["overview-add-account"]
        XCTAssertTrue(scrollTo(add, in: app))
        add.tap()
        XCTAssertTrue(app.navigationBars["Add account"].waitForExistence(timeout: 10))
        XCTAssertTrue(scrollTo(app.staticTexts["Kimi"], in: app))
        XCTAssertTrue(app.buttons["Cancel"].isHittable)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Landscape provider picker with large text"
        screenshot.lifetime = .keepAlways
        self.add(screenshot)
        app.buttons["Cancel"].tap()
        XCTAssertEqual(app.state, .runningForeground)
    }
}
