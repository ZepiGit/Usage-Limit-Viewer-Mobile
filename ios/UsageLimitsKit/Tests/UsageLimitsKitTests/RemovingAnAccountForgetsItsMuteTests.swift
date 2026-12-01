import XCTest
@testable import UsageLimitsKit

/// A mute is a choice about one account, and it goes when the account goes.
///
/// iOS files an account under `provider:externalAccountID`, so signing in to the same provider
/// account again files it under the same id. The mute left in the settings then silenced the
/// account added back, which the user never muted. Android gives the new row a new id, so its
/// mute never carried over.
final class RemovingAnAccountForgetsItsMuteTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_757_000_000)
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mute-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func account(_ id: String) -> ProviderAccount {
        ProviderAccount(
            id: id,
            provider: .codex,
            externalAccountID: "ext-\(id)",
            email: "\(id)@example.com",
            displayName: nil,
            plan: nil,
            credentialReference: "ref-\(id)",
            createdAt: Date(timeIntervalSince1970: 0),
            lastSuccessfulSync: nil)
    }

    func testRemovingAnAccountRemovesItsMuteAndKeepsTheOthers() async throws {
        // No request is made: adding, removing and saving settings stay on disk.
        let subject = UsageLimitsContainer(
            directory: directory, credentials: InMemoryCredentialStore(), now: { [now] in now })
        try await subject.add(account("a"))
        try await subject.add(account("b"))
        var settings = await subject.settings()
        settings.notifications.mutedAccountIDs = ["a", "b"]
        try await subject.save(settings: settings)

        try await subject.remove(id: "a")
        try await subject.add(account("a"))

        let inUse = await subject.settings().notifications.mutedAccountIDs
        XCTAssertEqual(inUse, ["b"], "the account added back must not inherit the old mute")
        let onDisk = await SettingsStore(directory: directory).settings().notifications.mutedAccountIDs
        XCTAssertEqual(onDisk, ["b"])
    }

    /// The settings the app holds after a removal. It saves them whole on the next change, so a
    /// copy still holding the mute wrote it back to disk and the re-added account went silent
    /// again; an edit not saved yet must survive the removal.
    func testTheSettingsTheAppHoldsLoseTheRemovedAccountsPinAndMuteAndKeepEverythingElse() {
        var held = AppSettings(percentDisplay: .used, statusIconsEnabled: true, pinnedAccountKeys: ["pin-a", "pin-b"])
        held.notifications.mutedAccountIDs = ["a", "b"]
        held.syncIntervalMinutes = 180

        let kept = UsageLimitsContainer.forgetting("a", pinKey: "pin-a", in: held)

        var expected = held
        expected.pinnedAccountKeys = ["pin-b"]
        expected.notifications.mutedAccountIDs = ["b"]
        XCTAssertEqual(kept, expected)
    }
}
