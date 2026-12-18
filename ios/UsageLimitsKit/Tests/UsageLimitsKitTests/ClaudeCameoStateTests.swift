import XCTest
@testable import UsageLimitsKit

final class ClaudeCameoStateTests: XCTestCase {
    private func gate(_ phase: AppOpeningCoordinator.Phase, visible: Bool = true) -> ClaudeCameoState.Gate {
        .init(phase: phase, visible: visible, motionAllowed: true, animateFigure: true)
    }

    func testColdStartAndTransientInterruptionsDoNotOfferACameo() {
        var state = ClaudeCameoState()
        state.update(gate(.active), now: 0, roll: 0)
        XCTAssertNil(state.selected)
        state.update(gate(.inactive), now: 1, roll: 0)
        state.update(gate(.active), now: 2, roll: 1)
        XCTAssertNil(state.selected)
    }

    func testSecondForegroundRollsOnceEvenIfColdStartWasHidden() {
        var state = ClaudeCameoState()
        state.update(gate(.active, visible: false), now: 0, roll: 0)
        state.update(gate(.active), now: 1, roll: 0)
        XCTAssertNil(state.selected)
        state.update(gate(.background), now: 2, roll: 0)
        state.update(gate(.active), now: 3, roll: 7)
        XCTAssertEqual(state.selected, .peekBottom)
        state.update(gate(.active), now: 4, roll: 19)
        XCTAssertEqual(state.selected, .peekBottom)
    }

    func testCooldownRunsForTwentyMinutesFromEndNotStart() {
        var state = secondForeground()
        state.start(now: 11)
        state.stop(now: 15)
        XCTAssertNil(state.selected)
        state.update(gate(.background), now: 20, roll: 0)
        state.update(gate(.active), now: 1214, roll: 1)
        XCTAssertNil(state.selected)
        state.update(gate(.background), now: 1214.5, roll: 0)
        state.update(gate(.active), now: 1215, roll: 1)
        XCTAssertEqual(state.selected, .peekRight)
    }

    func testBackgroundEndsVisibleCameoAndStartsCooldownImmediately() {
        var state = secondForeground()
        state.start(now: 11)
        state.update(gate(.background), now: 12, roll: 0)
        XCTAssertNil(state.selected)
        XCTAssertNil(state.startedAt)
        state.update(gate(.active), now: 13, roll: 1)
        XCTAssertNil(state.selected)
        state.update(gate(.background), now: 14, roll: 0)
        state.update(gate(.active), now: 1212, roll: 1)
        XCTAssertEqual(state.selected, .peekRight)
    }

    func testBackgroundDuringOpeningDelayDoesNotSpendCooldown() {
        var state = secondForeground()
        state.update(gate(.background), now: 10.2, roll: 0)
        XCTAssertNil(state.selected)
        state.update(gate(.active), now: 11, roll: 19)
        XCTAssertEqual(state.selected, .walkRightToLeft)
    }

    private func secondForeground() -> ClaudeCameoState {
        var state = ClaudeCameoState()
        state.update(gate(.active), now: 0, roll: 0)
        state.update(gate(.background), now: 1, roll: 0)
        state.update(gate(.active), now: 10, roll: 3)
        XCTAssertEqual(state.selected, .walkLeftToRight)
        return state
    }
}
