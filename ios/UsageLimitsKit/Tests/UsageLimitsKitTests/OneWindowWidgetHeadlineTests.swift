import XCTest
@testable import UsageLimitsKit

/// A widget with room for one window shows the account headline, not the five-hour summary row.
///
/// The fixture is the two-window account from the review: five-hour at 80 % left, weekly at 5 %
/// left. By the headline rule the weekly window speaks for the account; the selection's summary
/// row is the five-hour one. Every value is synthetic.
final class OneWindowWidgetHeadlineTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_757_000_000)
    private let staleAfter: TimeInterval = 3600
    /// The weekly window resets first, so after it falls due only the five-hour window is open.
    private var weeklyReset: Date { now.addingTimeInterval(1800) }
    private var fiveHourReset: Date { now.addingTimeInterval(7200) }

    private func snapshot() -> GlanceSnapshot {
        let fiveHour = GlanceRow(label: "5h limit", category: .fiveHour, remainingPercent: 80,
            resetAt: fiveHourReset, severity: .healthy)
        let weekly = GlanceRow(label: "Weekly", category: .weekly, remainingPercent: 5,
            resetAt: weeklyReset, severity: .low)
        let account = GlanceAccount(id: "codex", title: "OpenAI Codex", subtitle: nil,
            rows: [fiveHour, weekly], severity: .low, fetchedAt: now.addingTimeInterval(-60),
            providerID: "codex", connectionStatus: .connected)
        let export = GlanceSnapshot(accounts: [account], accountCount: 1, updatedAt: account.fetchedAt,
            nextResetAt: weeklyReset, overallSeverity: .low, summaryLineShort: nil, summaryLineLong: nil,
            staleAfter: staleAfter, percentDisplay: .left, statusIconsEnabled: false, pinnedAccountIDs: [])
        // The selection the Usage Ring and the Usage Limits tiles run, which sets the summary rows.
        return export.selecting(scope: .mostCritical, now: now)
    }

    private func figure(_ focus: WidgetFocus, at date: Date) -> String {
        focus.account.presentation(of: focus.row, at: date, staleAfter: staleAfter, mode: .left).token
    }

    func testTheLeadShowsItsWeeklyHeadlineRatherThanTheFiveHourSummary() throws {
        let snapshot = snapshot()
        XCTAssertEqual(snapshot.summaryLineShort?.label, "5h limit", "precondition: the summary is the five-hour row")

        let focus = try XCTUnwrap(WidgetFocus(snapshot: snapshot, at: now))

        XCTAssertEqual(focus.account.id, "codex")
        XCTAssertEqual(focus.row?.label, "Weekly")
        XCTAssertEqual(focus.row?.resetAt, weeklyReset)
        XCTAssertEqual(figure(focus, at: now), "5")
    }

    func testTheShownWindowMovesToTheFiveHourOnceTheWeeklyResetFallsDue() throws {
        let snapshot = snapshot()
        let justBefore = weeklyReset.addingTimeInterval(-1)

        let before = try XCTUnwrap(WidgetFocus(snapshot: snapshot, at: justBefore))
        XCTAssertEqual(before.row?.label, "Weekly")
        XCTAssertEqual(figure(before, at: justBefore), "5")

        let after = try XCTUnwrap(WidgetFocus(snapshot: snapshot, at: weeklyReset))
        XCTAssertEqual(after.row?.label, "5h limit")
        XCTAssertEqual(after.row?.resetAt, fiveHourReset)
        XCTAssertEqual(figure(after, at: weeklyReset), "80")
    }

    // MARK: - The reset sentence beside the shown window

    /// A one-account selection whose weekly window reports a reset two minutes ago.
    private func passedWeekly(fetchedAgo: TimeInterval, withFiveHour: Bool) -> GlanceSnapshot {
        let weekly = GlanceRow(label: "Weekly", category: .weekly, remainingPercent: 5,
            resetAt: now.addingTimeInterval(-120), severity: .low)
        let fiveHour = GlanceRow(label: "5h limit", category: .fiveHour, remainingPercent: 80,
            resetAt: fiveHourReset, severity: .healthy)
        let account = GlanceAccount(id: "codex", title: "OpenAI Codex", subtitle: nil,
            rows: withFiveHour ? [fiveHour, weekly] : [weekly], severity: .low,
            fetchedAt: now.addingTimeInterval(-fetchedAgo), providerID: "codex", connectionStatus: .connected)
        return GlanceSnapshot(accounts: [account], accountCount: 1, updatedAt: account.fetchedAt,
            nextResetAt: withFiveHour ? fiveHourReset : nil, overallSeverity: .low,
            summaryLineShort: nil, summaryLineLong: nil, staleAfter: staleAfter, percentDisplay: .left,
            statusIconsEnabled: false, pinnedAccountIDs: [])
    }

    func testAReadingTakenAfterItsReportedResetIsCurrentAndAsksForNoRefresh() throws {
        // Read a minute ago, after the weekly reset the provider still reports.
        let focus = try XCTUnwrap(WidgetFocus(snapshot: passedWeekly(fetchedAgo: 60, withFiveHour: true), at: now))

        XCTAssertEqual(focus.row?.label, "Weekly")
        XCTAssertEqual(figure(focus, at: now), "5")
        XCTAssertEqual(focus.account.readingValidity(of: focus.row, at: now, staleAfter: staleAfter), .current)
        XCTAssertNil(focus.account.resetLine(of: focus.row, at: now),
            "a fresh reading must not say a refresh is pending")
    }

    func testAResetPassedSinceTheReadSaysARefreshIsPending() throws {
        // Read ten minutes ago, before the weekly reset two minutes ago: no open window is left.
        let focus = try XCTUnwrap(WidgetFocus(snapshot: passedWeekly(fetchedAgo: 600, withFiveHour: false), at: now))

        XCTAssertEqual(focus.row?.label, "Weekly")
        XCTAssertEqual(focus.account.readingValidity(of: focus.row, at: now, staleAfter: staleAfter), .resetDue)
        XCTAssertEqual(focus.account.resetLine(of: focus.row, at: now), "Reset · refresh pending")
    }
}
