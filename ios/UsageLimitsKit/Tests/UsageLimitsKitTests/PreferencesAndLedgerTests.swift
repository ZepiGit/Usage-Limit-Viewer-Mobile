import XCTest
@testable import UsageLimitsKit

/// The two things that have to survive the process dying.
///
/// Settings, because a preferences screen that forgets is worse than no preferences screen. And
/// the notification ledger, because the evaluator decides an account has BECOME low — a claim
/// that means nothing without a memory of what it said last time. Both are read by a background
/// task in a different process from the one that wrote them, so both are files rather than
/// anything held in memory.
final class PreferencesAndLedgerTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_757_000_000)
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("prefs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Settings

    func testASettingSurvivesAReopen() async throws {
        let store = SettingsStore(directory: directory)
        var settings = AppSettings()
        settings.syncIntervalMinutes = 180
        settings.notifications.notifyOnExhausted = false
        try await store.save(settings)

        let reopened = await SettingsStore(directory: directory).settings()

        XCTAssertEqual(reopened.syncIntervalMinutes, 180)
        XCTAssertFalse(reopened.notifications.notifyOnExhausted)
    }

    /// Normalization must preserve preferences outside the fields it adjusts.
    func testEveryDisplayPreferenceSurvivesASave() async throws {
        let store = SettingsStore(directory: directory)
        var settings = AppSettings()
        settings.showSubscriptionTier = false
        settings.showRenewalTime = true
        settings.accountsManuallyOrdered = true
        settings.percentDisplay = .used
        settings.overviewLayout = .dials
        settings.notifications.mutedAccountIDs = ["acct-1", "acct-2"]

        let returned = try await store.save(settings)

        // What `save` reports and what the next launch reads have to agree: the settings screen
        // renders the former and the user judges it by the latter.
        XCTAssertEqual(returned, settings)
        let reopened = await SettingsStore(directory: directory).settings()
        XCTAssertFalse(reopened.showSubscriptionTier)
        XCTAssertTrue(reopened.showRenewalTime)
        XCTAssertTrue(reopened.accountsManuallyOrdered)
        XCTAssertEqual(reopened.percentDisplay, .used)
        XCTAssertEqual(reopened.overviewLayout, .dials)
        XCTAssertEqual(reopened.notifications.mutedAccountIDs, ["acct-1", "acct-2"])
    }

    func testClaudeCodeAnimationOffSurvivesDecodingAndAReopen() async throws {
        struct StoredAnimation: Decodable {
            let animateClaudeCodeIcon: Bool?
        }

        let json = #"{"animateClaudeCodeIcon":false,"providerIcons":{"claude":"custom"},"overviewLayout":"dials","percentDisplay":"used"}"#
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        let stored = try await SettingsStore(directory: directory).save(settings)
        let reopened = await SettingsStore(directory: directory).settings()

        for state in [settings, stored, reopened] {
            let data = try JSONEncoder().encode(state)
            XCTAssertEqual(try JSONDecoder().decode(StoredAnimation.self, from: data).animateClaudeCodeIcon, false)
            XCTAssertEqual(state.providerIcons, ["claude": "custom"])
            XCTAssertEqual(state.overviewLayout, .dials)
            XCTAssertEqual(state.percentDisplay, .used)
        }
    }

    func testClaudeCodeAnimationDefaultsToOnWithoutResettingOtherChoices() async throws {
        XCTAssertTrue(AppSettings().animateClaudeCodeIcon)
        for animation in ["", #", "animateClaudeCodeIcon":null"#, #", "animateClaudeCodeIcon":"unknown""#, #", "animateClaudeCodeIcon":true"#] {
            let json = #"{"overviewLayout":"dials","percentDisplay":"used"\#(animation)}"#
            let data = Data(json.utf8)
            let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
            XCTAssertTrue(decoded.animateClaudeCodeIcon, json)

            try data.write(to: directory.appendingPathComponent("settings.json"))
            let reopened = await SettingsStore(directory: directory).settings()
            XCTAssertEqual(reopened, decoded, json)
            XCTAssertEqual(reopened.overviewLayout, .dials, json)
            XCTAssertEqual(reopened.percentDisplay, .used, json)
        }
    }

    func testSavedLayoutKeepsItsStableJSONValue() throws {
        let settings = try JSONDecoder().decode(AppSettings.self,
            from: Data(#"{"overviewLayout":"dials","showRenewalTime":true}"#.utf8))
        let encoded = try JSONEncoder().encode(settings.normalised())
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(saved["overviewLayout"] as? String, "dials")
        XCTAssertTrue(settings.showRenewalTime)
    }

    private func assertCreditChoices(
        _ settings: AppSettings, layout: String, first: String, visible: Bool,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let data = try JSONEncoder().encode(settings)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], file: file, line: line)
        XCTAssertEqual(json["overviewCreditLayout"] as? String, layout, file: file, line: line)
        XCTAssertEqual(json["overviewShowFirst"] as? String, first, file: file, line: line)
        XCTAssertEqual(json["overviewShowCredits"] as? Bool, visible, file: file, line: line)
    }

    func testCreditChoicesKeepTheirStableJSONValuesThroughNormalisationAndAReopen() async throws {
        for (layout, first, visible) in [("compact", "creditAccounts", false), ("normal", "usageProviders", true)] {
            let json = """
                {"overviewCreditLayout":"\(layout)","overviewShowFirst":"\(first)","overviewShowCredits":\(visible),
                 "overviewLayout":"dials","percentDisplay":"used","syncIntervalMinutes":180,
                 "showSubscriptionTier":false,"showRenewalTime":true,"accountsManuallyOrdered":true,
                 "statusIconsEnabled":true,"pinnedAccountKeys":["b","a"],
                 "notifications":{"notifyOnExhausted":false,"mutedAccountIDs":["acct-1"]}}
                """
            let settings = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
            let stored = try await SettingsStore(directory: directory).save(settings)
            let reopened = await SettingsStore(directory: directory).settings()

            try assertCreditChoices(settings, layout: layout, first: first, visible: visible)
            try assertCreditChoices(stored, layout: layout, first: first, visible: visible)
            try assertCreditChoices(reopened, layout: layout, first: first, visible: visible)
            XCTAssertEqual(reopened, stored)
            XCTAssertEqual(reopened.overviewLayout, .dials)
            XCTAssertEqual(reopened.percentDisplay, .used)
            XCTAssertEqual(reopened.syncIntervalMinutes, 180)
            XCTAssertFalse(reopened.showSubscriptionTier)
            XCTAssertTrue(reopened.showRenewalTime)
            XCTAssertTrue(reopened.accountsManuallyOrdered)
            XCTAssertTrue(reopened.statusIconsEnabled)
            XCTAssertEqual(reopened.pinnedAccountKeys, ["b", "a"])
            XCTAssertFalse(reopened.notifications.notifyOnExhausted)
            XCTAssertEqual(reopened.notifications.mutedAccountIDs, ["acct-1"])
        }
    }

    func testNewAndOldSettingsUseNormalVisibleCreditsAfterUsageProviders() async throws {
        try assertCreditChoices(AppSettings(), layout: "normal", first: "usageProviders", visible: true)
        try Data(#"{"overviewLayout":"dials","percentDisplay":"used","showRenewalTime":true}"#.utf8)
            .write(to: directory.appendingPathComponent("settings.json"))

        let old = await SettingsStore(directory: directory).settings()

        try assertCreditChoices(old, layout: "normal", first: "usageProviders", visible: true)
        XCTAssertEqual(old.overviewLayout, .dials)
        XCTAssertEqual(old.percentDisplay, .used)
        XCTAssertTrue(old.showRenewalTime)
    }

    func testEachAbsentCreditChoiceDefaultsWithoutResettingItsNeighbours() async throws {
        for (json, layout, first, visible) in [
            (#"{"overviewShowFirst":"creditAccounts","overviewShowCredits":false,"overviewLayout":"dials"}"#,
             "normal", "creditAccounts", false),
            (#"{"overviewCreditLayout":"compact","overviewShowCredits":false,"overviewLayout":"dials"}"#,
             "compact", "usageProviders", false),
            (#"{"overviewCreditLayout":"compact","overviewShowFirst":"creditAccounts","overviewLayout":"dials"}"#,
             "compact", "creditAccounts", true),
        ] {
            try Data(json.utf8).write(to: directory.appendingPathComponent("settings.json"))
            let settings = await SettingsStore(directory: directory).settings()
            try assertCreditChoices(settings, layout: layout, first: first, visible: visible)
            XCTAssertEqual(settings.overviewLayout, .dials)
        }
    }

    func testAnUnknownCreditLayoutKeepsTheOtherCreditChoices() async throws {
        let json = #"{"overviewCreditLayout":"tiles","overviewShowFirst":"creditAccounts","overviewShowCredits":false,"percentDisplay":"used"}"#
        try Data(json.utf8).write(to: directory.appendingPathComponent("settings.json"))

        let settings = await SettingsStore(directory: directory).settings()

        try assertCreditChoices(settings, layout: "normal", first: "creditAccounts", visible: false)
        XCTAssertEqual(settings.percentDisplay, .used)
    }

    func testAnUnknownFirstBlockKeepsTheOtherCreditChoices() async throws {
        let json = #"{"overviewCreditLayout":"compact","overviewShowFirst":"alphabetical","overviewShowCredits":false,"percentDisplay":"used"}"#
        try Data(json.utf8).write(to: directory.appendingPathComponent("settings.json"))

        let settings = await SettingsStore(directory: directory).settings()

        try assertCreditChoices(settings, layout: "compact", first: "usageProviders", visible: false)
        XCTAssertEqual(settings.percentDisplay, .used)
    }

    func testAnUnknownCreditsVisibilityKeepsTheOtherCreditChoices() async throws {
        let json = #"{"overviewCreditLayout":"compact","overviewShowFirst":"creditAccounts","overviewShowCredits":"unknown","percentDisplay":"used"}"#
        try Data(json.utf8).write(to: directory.appendingPathComponent("settings.json"))

        let settings = await SettingsStore(directory: directory).settings()

        try assertCreditChoices(settings, layout: "compact", first: "creditAccounts", visible: true)
        XCTAssertEqual(settings.percentDisplay, .used)
    }

    func testPinnedAccountPreferencesSurviveNormalisationAndAReopen() async throws {
        let store = SettingsStore(directory: directory)
        var settings = AppSettings(statusIconsEnabled: true, pinnedAccountKeys: ["b", "a"])
        settings.syncIntervalMinutes = 5

        let stored = try await store.save(settings)
        let reopened = await SettingsStore(directory: directory).settings()

        XCTAssertEqual(stored.syncIntervalMinutes, AppSettings.minimumSyncIntervalMinutes)
        XCTAssertTrue(stored.statusIconsEnabled)
        XCTAssertEqual(stored.pinnedAccountKeys, ["b", "a"])
        XCTAssertEqual(reopened, stored)
    }

    func testSettingsFromBeforePinnedAccountsKeepTheirChoicesWithPinsOff() async throws {
        let json = #"{"syncIntervalMinutes": 120, "showRenewalTime": true, "percentDisplay": "used", "notifications": {"notifyOnExhausted": false}}"#
        try Data(json.utf8).write(to: directory.appendingPathComponent("settings.json"))

        let settings = await SettingsStore(directory: directory).settings()

        XCTAssertFalse(settings.statusIconsEnabled)
        XCTAssertEqual(settings.pinnedAccountKeys, [])
        XCTAssertEqual(settings.syncIntervalMinutes, 120)
        XCTAssertTrue(settings.showRenewalTime)
        XCTAssertEqual(settings.percentDisplay, .used)
        XCTAssertFalse(settings.notifications.notifyOnExhausted)
    }

    /// A file from before these preferences existed must keep every value it does state, and
    /// take the defaults only for what it does not.
    func testAFileWithoutTheDisplayPreferencesTakesTheirDefaults() async throws {
        let json = #"{"syncIntervalMinutes": 60}"#
        try Data(json.utf8).write(to: directory.appendingPathComponent("settings.json"))

        let settings = await SettingsStore(directory: directory).settings()

        XCTAssertEqual(settings.syncIntervalMinutes, 60)
        XCTAssertTrue(settings.showSubscriptionTier)
        XCTAssertFalse(settings.showRenewalTime)
        XCTAssertFalse(settings.accountsManuallyOrdered)
        XCTAssertEqual(settings.percentDisplay, .left)
        XCTAssertEqual(settings.overviewLayout, .list)
        XCTAssertTrue(settings.notifications.mutedAccountIDs.isEmpty)
    }

    func testAnUnknownOverviewLayoutPreservesOtherStoredChoices() async throws {
        let json = #"{"overviewLayout":"tiles","showSubscriptionTier":false,"showRenewalTime":true,"percentDisplay":"used"}"#
        try Data(json.utf8).write(to: directory.appendingPathComponent("settings.json"))

        let settings = await SettingsStore(directory: directory).settings()

        XCTAssertEqual(settings.overviewLayout, .list)
        XCTAssertFalse(settings.showSubscriptionTier)
        XCTAssertTrue(settings.showRenewalTime)
        XCTAssertEqual(settings.percentDisplay, .used)
    }

    /// One unknown enum name must not fail the whole decode: the file holds every other
    /// preference, and failing it would reset them all.
    func testAnUnknownPercentDisplayNameTakesTheDefaultWithoutResettingTheRest() async throws {
        let json = #"{"syncIntervalMinutes": 60, "percentDisplay": "sideways"}"#
        try Data(json.utf8).write(to: directory.appendingPathComponent("settings.json"))

        let settings = await SettingsStore(directory: directory).settings()

        XCTAssertEqual(settings.percentDisplay, .left)
        XCTAssertEqual(settings.syncIntervalMinutes, 60)
    }

    func testDefaultsRatherThanAFailureWhenNothingIsStored() async {
        let settings = await SettingsStore(directory: directory).settings()

        XCTAssertEqual(settings.syncIntervalMinutes, AppSettings.defaultSyncIntervalMinutes)
    }

    func testAFileThatCannotBeOpenedYetKeepsItsChoices() async throws {
        let file = directory.appendingPathComponent("settings.json")
        try await SettingsStore(directory: directory).save(AppSettings(pinnedAccountKeys: ["b", "a"]))
        let stored = try Data(contentsOf: file)
        // A directory where the file belongs exists and cannot be opened as data, which is the
        // shape a protected file has before the first unlock.
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let store = SettingsStore(directory: directory)

        let meanwhile = await store.settings()
        XCTAssertEqual(meanwhile, AppSettings())
        do {
            try await store.save(AppSettings(syncIntervalMinutes: 180))
            XCTFail("a save must not replace choices that could not be read")
        } catch {
            XCTAssertEqual(error as? AccountStoreError, .unreadable)
        }

        try FileManager.default.removeItem(at: file)
        try stored.write(to: file)
        try await store.update { $0.showRenewalTime = true }

        let reopened = await SettingsStore(directory: directory).settings()
        XCTAssertEqual(reopened.pinnedAccountKeys, ["b", "a"], "the same store must read again")
        XCTAssertTrue(reopened.showRenewalTime)
    }

    func testAFileThatDoesNotDecodeFallsBackToDefaults() async throws {
        // Preferences, not data: losing them costs a trip back to the settings screen, where
        // refusing to launch over the file would cost the whole app.
        try "not json".write(
            to: directory.appendingPathComponent("settings.json"),
            atomically: true, encoding: .utf8)

        let settings = await SettingsStore(directory: directory).settings()

        XCTAssertEqual(settings.syncIntervalMinutes, AppSettings.defaultSyncIntervalMinutes)
    }

    func testAnIntervalBelowTheMinimumIsRaisedOnTheWayIn() async throws {
        let store = SettingsStore(directory: directory)

        let stored = try await store.save(AppSettings(syncIntervalMinutes: 1))

        XCTAssertEqual(stored.syncIntervalMinutes, 5)
    }

    func testAFileWrittenWithATooSmallIntervalIsRaisedOnTheWayOut() async throws {
        // A hand-edited or downgraded file is the other direction the floor can be bypassed
        // from, and it reaches the scheduler just the same.
        try #"{"syncIntervalMinutes":1,"notifications":{}}"#.write(
            to: directory.appendingPathComponent("settings.json"),
            atomically: true, encoding: .utf8)

        let settings = await SettingsStore(directory: directory).settings()

        XCTAssertEqual(settings.syncIntervalMinutes, 5)
    }

    func testASettingsFileFromAnOlderVersionKeepsWhatItDoesSay() async throws {
        // Synthesised decoding requires every key, so adding one toggle later would make every
        // stored file undecodable — and an undecodable file means "use defaults", silently
        // wiping every preference the user had set. A missing key is a version difference.
        try #"{"syncIntervalMinutes":120,"notifications":{"notifyOnExhausted":false}}"#.write(
            to: directory.appendingPathComponent("settings.json"),
            atomically: true, encoding: .utf8)

        let settings = await SettingsStore(directory: directory).settings()

        XCTAssertEqual(settings.syncIntervalMinutes, 120)
        XCTAssertFalse(settings.notifications.notifyOnExhausted)
        // Untouched by the file, so it keeps its default rather than becoming false.
        XCTAssertTrue(settings.notifications.notifyBelow20Percent)
    }

    func testTheStaleThresholdFollowsTheChosenInterval() async throws {
        // The setting that made a fixed one-hour threshold wrong: at a three-hour interval
        // every snapshot was older than an hour before the next arrived, so every account read
        // stale permanently.
        let store = SettingsStore(directory: directory)
        let stored = try await store.save(AppSettings(syncIntervalMinutes: 180))

        XCTAssertEqual(stored.staleAfter, 2 * 180 * 60)
    }

    // MARK: - The ledger

    private func event(_ key: String, account: String = "a") -> NotificationEvaluator.Event {
        NotificationEvaluator.Event(accountId: account, key: key, line: "line for \(key)")
    }

    /// One account with one 5-hour window, `remaining` percent left, fetched at `fetchedAt`.
    private func lowAccount(_ id: String, remaining: Double = 15, at fetchedAt: Date) -> AccountSummary {
        AccountSummary(
            accountId: id, label: "Account \(id)",
            snapshot: UsageSnapshot(
                accountID: id, fetchedAt: fetchedAt, status: .ok,
                windows: [UsageWindow(
                    id: "w", label: "5h limit", category: .fiveHour, usedPercent: 100 - remaining,
                    periodSeconds: 18_000, resetAt: nil, exhausted: false)]))
    }

    func testAnEventIsClaimedOnceAndOnlyOnce() async throws {
        let clock = MovableClock(now)
        let ledger = NotificationLedger(directory: directory, now: { clock.now })

        let first = try await ledger.evaluateAndClaim(
            accounts: [lowAccount("a", at: clock.now)], settings: NotificationSettings(),
            percentDisplay: .left)
        clock.advance(by: 1_800)
        let second = try await ledger.evaluateAndClaim(
            accounts: [lowAccount("a", at: clock.now)], settings: NotificationSettings(),
            percentDisplay: .left)

        XCTAssertEqual(first.count, 1)
        XCTAssertTrue(second.isEmpty)
    }

    func testAClaimAndTheEvaluatorStateSurviveTheProcess() async throws {
        // The whole reason this is a file. An account at 15% would otherwise be announced afresh
        // on every launch, and on every background refresh after one.
        let ledger = NotificationLedger(directory: directory, now: { [now] in now })
        let claimed = try await ledger.evaluateAndClaim(
            accounts: [lowAccount("a", at: now)], settings: NotificationSettings(),
            percentDisplay: .left)
        let key = try XCTUnwrap(claimed.first?.key)

        let reopened = NotificationLedger(directory: directory, now: { [now] in now })

        let delivered = await reopened.hasDelivered(key)
        let state = await reopened.states()["a"]
        XCTAssertTrue(delivered)
        XCTAssertEqual(state?.lowQuotaActive, true)
        XCTAssertEqual(state?.lastProcessedFetchedAt, now)
    }

    private func claiming(_ keys: [String], into memory: inout NotificationLedger.Stored, at time: Date) {
        let events = keys.map { event($0) }
        _ = NotificationLedger.advance(
            &memory, with: NotificationEvaluator.Outcome(states: [], events: events, standing: []),
            at: time)
    }

    func testReClaimingDoesNotExtendAKeyRetention() {
        // Otherwise a still-true condition re-stated on every sync would keep its key alive for
        // ever, and the episode it belongs to could never age out.
        var memory = NotificationLedger.Stored()
        claiming(["a|0|low"], into: &memory, at: now)

        // Re-claimed just before it would age out...
        claiming(["a|0|low"], into: &memory, at: now.addingTimeInterval(NotificationLedger.retention - 60))
        // ...and then a sync past the original claim's retention.
        claiming(["unrelated"], into: &memory, at: now.addingTimeInterval(NotificationLedger.retention + 60))

        XCTAssertNil(memory.delivered["a|0|low"])
    }

    func testAKeyIsRememberedForLongerThanAnyRealEpisode() {
        // A monthly window's exhaustion must not be re-announced because the record aged out
        // mid-month.
        var memory = NotificationLedger.Stored()
        claiming(["a|0|exhausted"], into: &memory, at: now)

        claiming(["unrelated"], into: &memory, at: now.addingTimeInterval(31 * 24 * 60 * 60))

        XCTAssertNotNil(memory.delivered["a|0|exhausted"])
    }

    func testForgettingAnAccountClearsItsKeysAndNotItsNeighbours() async throws {
        // A re-added account under the same id would otherwise inherit records saying every one
        // of its edges had already been announced, and go silent while genuinely low.
        let ledger = NotificationLedger(directory: directory, now: { [now] in now })
        let claimed = try await ledger.evaluateAndClaim(
            accounts: [lowAccount("a", at: now), lowAccount("b", at: now)],
            settings: NotificationSettings(), percentDisplay: .left)
        let keyA = try XCTUnwrap(claimed.first { $0.accountId == "a" }?.key)
        let keyB = try XCTUnwrap(claimed.first { $0.accountId == "b" }?.key)

        try await ledger.forget(accountID: "a")

        let goneA = await ledger.hasDelivered(keyA)
        let keptB = await ledger.hasDelivered(keyB)
        let states = await ledger.states()
        XCTAssertFalse(goneA)
        XCTAssertTrue(keptB)
        XCTAssertNil(states["a"])
        XCTAssertNotNil(states["b"])
    }

    func testAnUnreadableLedgerIsEmptyRatherThanFatal() async throws {
        // Re-announcing an edge is a repeated message the user can see. Announcing nothing is
        // the failure they cannot.
        try "not json".write(
            to: directory.appendingPathComponent("notifications.json"),
            atomically: true, encoding: .utf8)

        let ledger = NotificationLedger(directory: directory, now: { [now] in now })
        let claimed = try await ledger.evaluateAndClaim(
            accounts: [lowAccount("a", at: now)], settings: NotificationSettings(),
            percentDisplay: .left)

        XCTAssertEqual(claimed.count, 1)
    }

    // MARK: - What counts as a credit you have

    private func snapshot(
        rows: [ResetCredit], count: Int?, applicable: Int?
    ) -> UsageSnapshot {
        UsageSnapshot(
            accountID: "a", fetchedAt: now, status: .ok, windows: [],
            resetCredits: rows, resetCreditCount: count,
            applicableResetCreditCount: applicable)
    }

    func testACountWithoutRowsStillCounts() {
        // The shape Codex actually serves in its usage payload: a count and no rows at all.
        // Counting rows told a user holding two credits that they had none.
        let stored = snapshot(rows: [], count: 2, applicable: 2)

        XCTAssertEqual(stored.heldResetCredits, 2)
        XCTAssertEqual(stored.spendableResetCredits, 2)
    }

    func testASpentCreditIsNotOneYouHold() {
        // A consumed credit is still listed. Counting it says the user has one to spend.
        let stored = snapshot(
            rows: [ResetCredit(id: "c1", grantedAt: nil, expiresAt: nil, status: "consumed")],
            count: nil, applicable: nil)

        XCTAssertEqual(stored.heldResetCredits, 0)
    }

    func testHoldingCreditsIsNotTheSameAsBeingAbleToSpendOne() {
        // The distinction the whole applicable count exists for: two in the balance, none that
        // applies to the limit in force.
        let stored = snapshot(rows: [], count: 2, applicable: 0)

        XCTAssertEqual(stored.heldResetCredits, 2)
        XCTAssertEqual(stored.spendableResetCredits, 0)
    }
    // MARK: - Arithmetic on a decoded interval

    /// `2 * minutes * 60` is Int arithmetic and trapped past Int.max / 120. The interval comes
    /// off a settings file with a floor and no ceiling, so a hand-edited or corrupt file could
    /// crash every launch. Against the Int version this test aborts the process.
    func testAHugeSyncIntervalDoesNotOverflowTheStaleThreshold() {
        XCTAssertEqual(
            Severity.staleAfter(syncIntervalMinutes: Int.max),
            TimeInterval(Int.max) * 120)
    }

    // MARK: - One ledger step

    /// A failed commit must leave the transition retryable.
    ///
    /// Split across save-then-claim, a failed first write left the ledger's cache advanced
    /// (lastProcessedFetchedAt moved) and its file not; the retry then read the same snapshot
    /// as a replay and skipped its quota edges. The warning was consumed and never returned,
    /// with no crash and nothing posted.
    func testAFailedLedgerWriteDoesNotConsumeTheTransition() async throws {
        // A directory that does not exist yet: the first write fails, and creating it afterwards
        // is "write access restored".
        let missing = directory.appendingPathComponent("not-yet")
        let now = Date(timeIntervalSince1970: 1_757_000_000)
        let clock = MovableClock(now)
        let ledger = NotificationLedger(directory: missing, now: { clock.now })
        let low = AccountSummary(
            accountId: "acct", label: "Account acct",
            snapshot: UsageSnapshot(
                accountID: "acct", fetchedAt: now, status: .ok,
                windows: [UsageWindow(
                    id: "w", label: "5h limit", category: .fiveHour, usedPercent: 85,
                    periodSeconds: 18_000, resetAt: nil, exhausted: false)]))

        do {
            _ = try await ledger.evaluateAndClaim(
                accounts: [low], settings: NotificationSettings(), percentDisplay: .left)
            XCTFail("the first write must fail: the directory does not exist")
        } catch {
            // Expected.
        }

        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        let retried = try await ledger.evaluateAndClaim(
            accounts: [low], settings: NotificationSettings(), percentDisplay: .left)

        XCTAssertEqual(
            retried.map(\.line), ["Account acct · 5h limit: less than 20% remaining"],
            "the transition must still be announced once the write succeeds")
        // And once more, to prove the claim then holds.
        clock.advance(by: 1)
        let again = try await ledger.evaluateAndClaim(
            accounts: [low], settings: NotificationSettings(), percentDisplay: .left)
        XCTAssertTrue(again.isEmpty)
    }

    func testTheLedgerWordsAnAlertInTheModeItIsGiven() async throws {
        let now = Date(timeIntervalSince1970: 1_757_000_000)
        let ledger = NotificationLedger(directory: directory, now: { now })
        let low = AccountSummary(
            accountId: "acct", label: "Account acct",
            snapshot: UsageSnapshot(
                accountID: "acct", fetchedAt: now, status: .ok,
                windows: [UsageWindow(
                    id: "w", label: "5h limit", category: .fiveHour, usedPercent: 85,
                    periodSeconds: 18_000, resetAt: nil, exhausted: false)]))

        let claimed = try await ledger.evaluateAndClaim(
            accounts: [low], settings: NotificationSettings(), percentDisplay: .used)

        XCTAssertEqual(claimed.map(\.line), ["Account acct · 5h limit: more than 80% used"])
    }

    // MARK: - The ledger reads its own clock

    /// One account with one 5-hour window, `remaining` percent left, fetched at `fetchedAt`.
    private func reading(remaining: Double, at fetchedAt: Date) -> AccountSummary {
        AccountSummary(
            accountId: "acct", label: "Account acct",
            snapshot: UsageSnapshot(
                accountID: "acct", fetchedAt: fetchedAt, status: .ok,
                windows: [UsageWindow(
                    id: "w", label: "5h limit", category: .fiveHour, usedPercent: 100 - remaining,
                    periodSeconds: 18_000, resetAt: nil, exhausted: false)]))
    }

    /// Two evaluations racing: one picked up the older snapshot, the other the newer one, and
    /// the newer one reached the ledger first.
    ///
    /// When the caller read the clock before awaiting the ledger, the late one arrived with a
    /// time earlier than the stamp the newer reading had just left. The replay guard took that
    /// stamp for one written while the clock ran ahead, ignored it, and evaluated the older
    /// reading: a warning about a dip the newer reading had already ended. The order is forced
    /// here by the clock seam and the sequence of awaits, not by timing.
    func testAnOlderSnapshotEvaluatedAfterANewerOneSaysNothing() async throws {
        let clock = MovableClock(now)
        let ledger = NotificationLedger(directory: directory, now: { clock.now })
        let older = reading(remaining: 15, at: now)
        // The racing caller has picked up `older` here; the newer reading is taken a minute on.
        clock.advance(by: 60)
        let newer = reading(remaining: 50, at: clock.now)

        let first = try await ledger.evaluateAndClaim(
            accounts: [newer], settings: NotificationSettings(), percentDisplay: .left)
        XCTAssertEqual(first.map(\.line), [])

        let late = try await ledger.evaluateAndClaim(
            accounts: [older], settings: NotificationSettings(), percentDisplay: .left)

        XCTAssertEqual(late.map(\.line), [], "the older reading must not be evaluated after the newer one")
        let state = await ledger.states()["acct"]
        XCTAssertEqual(state?.lowQuotaActive, false)
        XCTAssertEqual(state?.lastProcessedFetchedAt, newer.snapshot?.fetchedAt)
    }

    /// A background refresh told to stop after every wait before the claim: reading the
    /// accounts, reading the settings, reaching the ledger.
    func testACancelledEvaluationClaimsNothing() async throws {
        let ledger = NotificationLedger(directory: directory, now: { [now] in now })
        let low = reading(remaining: 15, at: now)

        let cancelled = Task { () -> [NotificationEvaluator.Event] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ledger.evaluateAndClaim(
                accounts: [low], settings: NotificationSettings(), percentDisplay: .left)
        }
        do {
            _ = try await cancelled.value
            XCTFail("a cancelled evaluation must not claim")
        } catch is CancellationError {
            // Expected.
        }

        // Nothing was claimed, so the next run still says it.
        let posts = try await ledger.evaluateAndClaim(
            accounts: [low], settings: NotificationSettings(), percentDisplay: .left)
        XCTAssertEqual(posts.map(\.line), ["Account acct · 5h limit: less than 20% remaining"])
    }

    // MARK: - Standing findings reach the caller

    /// An account whose provider rejected its credential, as `SyncEngine` records it.
    private func signInExpired(at fetchedAt: Date) -> AccountSummary {
        AccountSummary(
            accountId: "acct", label: "Account acct",
            snapshot: UsageSnapshot(
                accountID: "acct", fetchedAt: fetchedAt, status: .failed, windows: [],
                errorMessage: NotificationEvaluator.signInExpiredMessage))
    }

    /// A healthy account holding `credits` reset credits it can spend.
    private func holdingCredits(_ credits: Int, at fetchedAt: Date) -> AccountSummary {
        AccountSummary(
            accountId: "acct", label: "Account acct",
            snapshot: UsageSnapshot(
                accountID: "acct", fetchedAt: fetchedAt, status: .ok,
                windows: [UsageWindow(
                    id: "w", label: "5h limit", category: .fiveHour, usedPercent: 20,
                    periodSeconds: 18_000, resetAt: nil, exhausted: false)],
                resetCreditCount: credits, applicableResetCreditCount: credits))
    }

    /// One delivery the system accepts in full: claim, post, confirm.
    private func posted(
        _ ledger: NotificationLedger, _ account: AccountSummary
    ) async throws -> [NotificationEvaluator.Event] {
        let posts = try await ledger.evaluateAndClaim(
            accounts: [account], settings: NotificationSettings(), percentDisplay: .left)
        try await ledger.confirm(posts)
        return posts
    }

    /// The ledger returned only claimed edges, so "needs to be reconnected" was built and then
    /// dropped: a user whose sign-in lapsed was never told.
    func testAnExpiredSignInIsPostedOnceAndAgainOnlyAfterItCleared() async throws {
        let clock = MovableClock(now)
        let ledger = NotificationLedger(directory: directory, now: { clock.now })

        let first = try await posted(ledger, signInExpired(at: clock.now))
        XCTAssertEqual(first.map(\.line), ["Account acct needs to be reconnected"])
        XCTAssertEqual(first.map(\.key), ["acct|needs-reconnect"])
        XCTAssertEqual(first.map(\.accountId), ["acct"])
        XCTAssertEqual(first.map(\.isStanding), [true], "posted without sound")

        // Unchanged, and read back from the file as a background refresh would: a dismissed
        // notification must not come back on every sync.
        clock.advance(by: 60)
        let reopened = NotificationLedger(directory: directory, now: { clock.now })
        let unchanged = try await posted(reopened, signInExpired(at: clock.now))
        XCTAssertEqual(unchanged.map(\.line), [])

        // Signed in again: the condition clears and its key is forgotten.
        clock.advance(by: 60)
        let cleared = try await posted(reopened, holdingCredits(0, at: clock.now))
        XCTAssertEqual(cleared.map(\.line), [])

        // Rejected once more: news again.
        clock.advance(by: 60)
        let returned = try await posted(reopened, signInExpired(at: clock.now))
        XCTAssertEqual(returned.map(\.line), ["Account acct needs to be reconnected"])
    }

    func testAvailableResetCreditsArePostedAgainOnlyWhenTheCountChanges() async throws {
        let clock = MovableClock(now)
        let ledger = NotificationLedger(directory: directory, now: { clock.now })

        let first = try await posted(ledger, holdingCredits(1, at: clock.now))
        XCTAssertEqual(first.map(\.line), ["Account acct · 1 reset credit available"])

        clock.advance(by: 60)
        let same = try await posted(ledger, holdingCredits(1, at: clock.now))
        XCTAssertEqual(same.map(\.line), [])

        // The same key, so the scheduler replaces the earlier notification with the new count.
        clock.advance(by: 60)
        let more = try await posted(ledger, holdingCredits(2, at: clock.now))
        XCTAssertEqual(more.map(\.line), ["Account acct · 2 reset credits available"])
        XCTAssertEqual(more.map(\.key), ["acct|credits-available"])
    }

    /// The scheduler posts a standing finding without sound and an edge with it, so the ledger
    /// must hand back which is which, also when both arrive in one pass.
    func testOnlyTheStandingFindingIsMarkedToArriveWithoutSound() async throws {
        let ledger = NotificationLedger(directory: directory, now: { [now] in now })
        let lowWithACredit = AccountSummary(
            accountId: "acct", label: "Account acct",
            snapshot: UsageSnapshot(
                accountID: "acct", fetchedAt: now, status: .ok,
                windows: [UsageWindow(
                    id: "w", label: "5h limit", category: .fiveHour, usedPercent: 85,
                    periodSeconds: 18_000, resetAt: nil, exhausted: false)],
                resetCreditCount: 1, applicableResetCreditCount: 1))

        let posts = try await posted(ledger, lowWithACredit)

        XCTAssertEqual(posts.map(\.line), [
            "Account acct · 5h limit: less than 20% remaining",
            "Account acct · 1 reset credit available",
        ])
        XCTAssertEqual(posts.map(\.isStanding), [false, true])
    }

    func testForgettingAnAccountForgetsWhatItsStandingFindingsSaid() async throws {
        // Removed and added back under the same id, the account's unchanged finding is news to
        // the account the user just added.
        let clock = MovableClock(now)
        let ledger = NotificationLedger(directory: directory, now: { clock.now })
        _ = try await posted(ledger, holdingCredits(1, at: clock.now))

        try await ledger.forget(accountID: "acct")

        clock.advance(by: 60)
        let again = try await posted(ledger, holdingCredits(1, at: clock.now))
        XCTAssertEqual(again.map(\.line), ["Account acct · 1 reset credit available"])
    }

    func testALedgerWrittenBeforeStandingFindingsKeepsItsClaims() async throws {
        // The file an earlier build wrote has no `standing` key. Unreadable, it would count as
        // empty and every delivered threshold would be announced again after the upgrade.
        try #"{"delivered":{"acct|w|1|warning":{"accountId":"acct","at":"2025-09-04T15:33:20Z"}},"states":[]}"#
            .write(
                to: directory.appendingPathComponent("notifications.json"),
                atomically: true, encoding: .utf8)

        let delivered = await NotificationLedger(directory: directory).hasDelivered("acct|w|1|warning")

        XCTAssertTrue(delivered)
    }

}
