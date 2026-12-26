import XCTest
@testable import UsageLimitsKit

final class BackupTests: XCTestCase {
    private let time = Date(timeIntervalSince1970: 1_757_000_000)
    private let password = "A long, unique passphrase"
    private let layoutID = "87558519-6079-42C5-BA41-5F1143723AE1"
    private let creditID = "credit-moonshot-34d235a0d195c135-cn"

    private struct Vectors: Decodable {
        struct Row: Decodable {
            let name: String
            let version: Int
            let password: String
            let label: String
            let threshold: String
            let valid: Bool
        }
        let description: String
        let cases: [Row]
    }

    func testSharedBackupValidation() throws {
        let data = try Data(contentsOf: SharedVectors.file("backup.json"))
        let vectors = try SharedVectors.parse(Vectors.self, from: data)
        XCTAssertFalse(vectors.cases.isEmpty)
        for row in vectors.cases {
            let valid = BackupArchive.validVersion(row.version) && BackupArchive.validPassword(row.password)
                && BackupArchive.validLabel(row.label) && BackupArchive.validThreshold(row.threshold)
            XCTAssertEqual(valid, row.valid, row.name)
        }
    }

    private func archive() throws -> BackupArchive {
        let usage = ProviderAccount(id: "old-local-id", provider: .codex, externalAccountID: "work",
            email: "private@example.org", displayName: "Office", plan: nil, credentialReference: "source-ref",
            createdAt: time, lastSuccessfulSync: nil, attributes: ["accessToken": "sensitive-extra"], instanceID: "source-instance")
        let second = ProviderAccount(id: "old-kimi", provider: .kimi, externalAccountID: "intl:home",
            email: nil, displayName: "Home", plan: nil, credentialReference: "private-ref", createdAt: time,
            lastSuccessfulSync: nil, attributes: ["region": "intl", "project_id": "sensitive-extra"])
        let credit = CreditAccount(id: creditID, provider: .moonshot, label: "Travel", credentialReference: "api-key-ref",
            attributes: ["lowThreshold": "9.25", "region": "cn", "token": "sensitive-extra"], createdAt: time,
            instanceID: "source-credit-instance")
        var settings = AppSettings(syncIntervalMinutes: 60, overviewLayout: .dials, providerIcons: ["claude": "claude-color"],
            percentDisplay: .used, statusIconsEnabled: true, lockScreenCreditKey: credit.pinKey,
            pinnedAccountKeys: [usage.pinKey, second.pinKey])
        settings.notifications.mutedAccountIDs = [usage.id, "deleted-id"]
        settings.notifications.alertPolicy.quietHoursEnabled = true
        settings.notifications.alertPolicy.quietStartMinute = 1275
        settings.notifications.alertPolicy.notifyOnLowCredit = true
        settings.notifications.alertPolicy.providerOverrides = ["credit:moonshot": false, "codex": true]
        settings.notifications.alertPolicy.accountOverrides = [second.id: false, "credit:" + credit.id: true, "deleted-id": true]
        return try BackupArchive(accounts: [usage, second], credits: [credit], settings: settings,
            layouts: [WidgetPreset(id: layoutID, name: "Custom", accountIDs: [second.id, usage.id, "deleted-id"])])
    }

    func testStoredV1RestoresNotificationChoicesAndReexportsIdenticalBytes() throws {
        let url = SharedVectors.file("backup-v1.json", directory: "ios/UsageLimitsKit/Tests/Fixtures")
        let data = try Data(contentsOf: url)
        let source = try BackupArchive.decode(data)
        let plan = try BackupRestore(source, accounts: [], credits: [], settings: AppSettings(), layouts: [])
        let notifications = plan.settings.notifications
        XCTAssertFalse(notifications.notifyBelow10Percent)
        XCTAssertFalse(notifications.notifyBelow20Percent)
        XCTAssertFalse(notifications.notifyOnAuthExpired)
        XCTAssertFalse(notifications.notifyOnExhausted)
        XCTAssertTrue(notifications.notifyOnResetApproaching)
        XCTAssertFalse(notifications.notifyOnResetCreditAvailable)
        XCTAssertFalse(notifications.notifyOnResetCreditExpiring)
        XCTAssertEqual(notifications.resetApproachingMinutes, 45)
        XCTAssertEqual(notifications.resetCreditExpiryLeadMinutes, 720)
        XCTAssertEqual(notifications.mutedAccountIDs, ["codex:work"])
        XCTAssertTrue(notifications.alertPolicy.quietHoursEnabled)
        XCTAssertEqual(notifications.alertPolicy.quietStartMinute, 1275)
        XCTAssertEqual(notifications.alertPolicy.quietEndMinute, 480)
        XCTAssertTrue(notifications.alertPolicy.notifyOnLowCredit)
        XCTAssertEqual(notifications.alertPolicy.providerOverrides, ["codex": true, "credit:moonshot": false])
        XCTAssertEqual(notifications.alertPolicy.accountOverrides, ["kimi:intl:home": false, "credit:" + creditID: true])
        let exported = try BackupArchive(accounts: plan.accounts, credits: plan.credits, settings: plan.settings,
                                         layouts: plan.layouts)
        XCTAssertEqual(try exported.encoded(), data)
    }

    func testV1ManualOrderReordersOnlyAccountsCarriedByTheBackup() throws {
        func row(_ id: String) -> ProviderAccount {
            ProviderAccount(id: id, provider: .devin, externalAccountID: id, email: nil, displayName: id,
                plan: nil, credentialReference: id, createdAt: time, lastSuccessfulSync: nil)
        }
        let a = row("a"), b = row("b"), server = row("server").with(attributes: [CliProxyAttribute.source: "cliproxy"])
        let local = [a, server, b]
        for exported in [[b, server, a], [server], [server, b]] {
            let backup = try BackupArchive(accounts: exported, credits: [],
                settings: AppSettings(accountsManuallyOrdered: true), layouts: [])
            let decoded = try BackupArchive.decode(backup.encoded())
            let plan = try BackupRestore(decoded, accounts: local, credits: [], settings: AppSettings(), layouts: [])
            let carriesOrder = exported.count == 3
            XCTAssertEqual(plan.accounts, carriesOrder ? [b, server, a] : local)
            XCTAssertEqual(plan.settings.accountsManuallyOrdered, carriesOrder)
        }
    }

    func testInvalidLocalLabelsUseSafeNamesOnlyOnExport() throws {
        let usage = ProviderAccount(id: "local", provider: .codex, externalAccountID: "work", email: nil,
            displayName: "Invalid\nname", plan: nil, credentialReference: "local-ref", createdAt: time, lastSuccessfulSync: nil)
        let credit = CreditAccount(id: creditID, provider: .moonshot, label: String(repeating: "é", count: 129),
            credentialReference: "local-credit", attributes: ["region": "cn"], createdAt: time)
        let layout = WidgetPreset(id: layoutID, name: "   ", accountIDs: [usage.id])
        let exported = try BackupArchive(accounts: [usage], credits: [credit], settings: AppSettings(), layouts: [layout])
        let decoded = try BackupArchive.decode(exported.encoded())
        XCTAssertEqual(decoded.usage.first?.label, usage.provider.displayName)
        XCTAssertEqual(decoded.credits.first?.label, credit.provider.displayName)
        XCTAssertEqual(decoded.layouts.first?.name, "Custom 1")
        XCTAssertEqual(decoded.layouts.first?.accountIndexes, [0])
    }

    func testRoundTripRemapsPinsPoliciesAndLayoutsWithoutTransferringSecrets() async throws {
        let data = try archive().encoded()
        let json = String(decoding: data, as: UTF8.self)
        for forbidden in ["source-ref", "private-ref", "api-key-ref", "sensitive-extra", "private@example.org",
                          "source-instance", "source-credit-instance", "old-local-id", "old-kimi", "deleted-id",
                          "accessToken", "credentialReference", "project_id", "attributes"] {
            XCTAssertFalse(json.contains(forbidden), forbidden)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let credentials = InMemoryCredentialStore(credentials: [
            "live": OAuthCredentials(accessToken: "unchanged"), "kimi:intl:home": OAuthCredentials(accessToken: "orphan"),
            "credit:" + creditID: OAuthCredentials(accessToken: "orphan-credit")])
        let container = UsageLimitsContainer(directory: directory, credentials: credentials)
        let presets = WidgetPresetStore(fileURL: directory.appendingPathComponent("widgets.json"))
        let live = ProviderAccount(id: "new-id", provider: .codex, externalAccountID: "work", email: nil,
            displayName: "Live identity", plan: "Pro", credentialReference: "live", createdAt: time, lastSuccessfulSync: time,
            attributes: ["local-only": "retained"])
        try await container.add(live)
        let before = try await container.checkedUsage().map(\.account)
        let source = try BackupArchive.decode(data)
        let restored = try await container.restoreBackup(source, presets: presets)
        let reopened = UsageLimitsContainer(directory: directory, credentials: credentials)
        let accounts = try await reopened.checkedUsage().map(\.account)
        let credits = try await reopened.checkedCredits().map(\.account)
        let layouts = try await presets.load()
        let loaded = await reopened.settings()
        let references = try await credentials.allReferences()
        let liveCredential = try await credentials.load(reference: "live")
        XCTAssertEqual(liveCredential?.accessToken, "unchanged")
        XCTAssertEqual(references, ["credit:" + creditID, "kimi:intl:home", "live"])
        XCTAssertEqual(accounts.first, before.first)
        XCTAssertEqual(accounts.map(\.id), ["new-id", "kimi:intl:home"])
        let missing = try XCTUnwrap(accounts.last)
        XCTAssertFalse(references.contains(missing.credentialReference))
        XCTAssertEqual(missing.attributes, ["region": "intl"])
        XCTAssertEqual(missing.label, "Home")
        let credit = try XCTUnwrap(credits.first)
        XCTAssertFalse(references.contains(credit.credentialReference))
        XCTAssertEqual(credit.lowThreshold(for: "CNY"), Decimal(string: "9.25"))
        XCTAssertEqual(credit.region, .cn)
        XCTAssertEqual(loaded, restored.settings)
        XCTAssertEqual(restored.leftOutCount, 0)
        XCTAssertEqual(loaded.overviewLayout, .dials)
        XCTAssertEqual(loaded.percentDisplay, .used)
        XCTAssertEqual(loaded.pinnedAccountKeys, accounts.map(\.pinKey))
        XCTAssertEqual(loaded.lockScreenCreditKey, credit.pinKey)
        XCTAssertEqual(loaded.notifications.mutedAccountIDs, ["new-id"])
        XCTAssertEqual(loaded.notifications.alertPolicy.accountOverrides, ["kimi:intl:home": false, "credit:" + creditID: true])
        XCTAssertEqual(loaded.notifications.alertPolicy.providerOverrides, ["codex": true, "credit:moonshot": false])
        XCTAssertEqual(loaded.notifications.alertPolicy.quietStartMinute, 1275)
        XCTAssertTrue(loaded.notifications.alertPolicy.notifyOnLowCredit)
        XCTAssertEqual(layouts, [WidgetPreset(id: layoutID, name: "Custom", accountIDs: [missing.id, live.id])])
        try await reopened.restoreBackup(source, presets: presets)
        let repeated = try await reopened.checkedCredits().map(\.account)
        XCTAssertEqual(repeated, credits)
    }

    func testMalformedImportsAreRejectedBeforeRestore() throws {
        let json = try String(decoding: archive().encoded(), as: UTF8.self)
        for (original, malformed) in [
            (#""version":1"#, #""version":2"#), (#""version":1"#, #""version":1,"version":1"#),
            (#""version":1"#, #""version":1,"credentialReference":"live""#),
            (#""quietStartMinute":1275"#, #""quietStartMinute":1440"#),
            (#""quietStartMinute":1275"#, #""quietStartMinute":1275,"quietStartMinute":1275"#),
            (#""quietStartMinute":1275"#, #""quietStartMinute":1275,"unknown":true"#),
            (#""notifyBelow10Percent":true,"#, ""),
            (#""notifyBelow20Percent":true"#, #""notifyBelow20Percent":true,"notifyBelow20Percent":true"#),
            (#""mutedAccountIDs":[]"#, #""mutedAccountIDs":["local"]"#),
            (#""accountOverrides":{}"#, #""accountOverrides":{"local":true}"#),
            (#""label":"Office""#, #""label":"  ""#), (#""label":"Travel""#, #""label":"""#),
            (#""name":"Custom""#, #""name":"bad\nlayout""#),
            (#""accountIndexes":[1,0]"#, #""accountIndexes":[1,2]"#),
            (#""accountIndexes":[1,0]"#, #""accountIndexes":[0,0]"#),
            (#""region":"intl""#, #""region":"cn""#), (creditID, "credit-moonshot-untrusted-cn"),
            (#""threshold":"9.25""#, #""threshold":"9.25invalid""#),
            ("claude-color", "arbitrary-icon")
        ] {
            let invalid = json.replacingOccurrences(of: original, with: malformed)
            XCTAssertNotEqual(json, invalid, original)
            XCTAssertThrowsError(try BackupArchive.decode(Data(invalid.utf8)), malformed)
        }
        XCTAssertThrowsError(try BackupArchive.open(Data(repeating: 0, count: BackupArchive.maximumFileSize + 1), password: password))
    }

    func testUnreadableJournalBlocksRestoreWithoutReplacingRecoveryData() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = directory.appendingPathComponent("backup-restore-journal.json")
        let damaged = Data("{".utf8)
        try damaged.write(to: journal)
        let container = UsageLimitsContainer(directory: directory, credentials: InMemoryCredentialStore())
        let presets = WidgetPresetStore(fileURL: directory.appendingPathComponent("layouts.json"))
        do {
            try await container.restoreBackup(archive(), presets: presets)
            XCTFail("Restore must not overwrite an unreadable journal")
        } catch is DecodingError {}
        XCTAssertEqual(try Data(contentsOf: journal), damaged)
        let usage = try await container.checkedUsage()
        XCTAssertTrue(usage.isEmpty)
    }

    func testFailedLayoutWriteRollsBackBothRegisters() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = UsageLimitsContainer(directory: directory, credentials: InMemoryCredentialStore())
        let presets = WidgetPresetStore(fileURL: directory.appendingPathComponent("missing/layouts.json"))
        do {
            try await container.restoreBackup(archive(), presets: presets)
            XCTFail("The parent directory is missing")
        } catch { XCTAssertTrue(error is CocoaError) }
        let reopened = UsageLimitsContainer(directory: directory, credentials: InMemoryCredentialStore())
        let usage = try await reopened.checkedUsage()
        let credits = try await reopened.checkedCredits()
        let settings = await reopened.settings()
        XCTAssertTrue(usage.isEmpty)
        XCTAssertTrue(credits.isEmpty)
        XCTAssertEqual(settings, AppSettings())
    }

    #if canImport(CryptoKit) && canImport(CommonCrypto)
    func testAuthenticatedEncryptionRejectsTamperAndWrongPassword() throws {
        let original = try archive()
        let file = try original.encrypted(password: password)
        let reopened = try BackupArchive.open(file, password: password)
        XCTAssertEqual(try reopened.encoded(), try original.encoded())
        XCTAssertNotEqual(try original.encrypted(password: password), file)
        XCTAssertThrowsError(try BackupArchive.open(file, password: "different password")) { error in
            XCTAssertEqual(error as? BackupError, .authenticationFailed)
        }
        for offset in [0, file.count / 2, file.count - 1] {
            var tampered = file
            tampered[offset] ^= 1
            XCTAssertThrowsError(try BackupArchive.open(tampered, password: password))
        }
    }
    #else
    func testWithoutAppleCryptoExportFailsClosed() throws {
        let original = try archive()
        XCTAssertThrowsError(try original.encrypted(password: password)) { error in
            XCTAssertEqual(error as? BackupError, .encryptionUnavailable)
        }
    }
    #endif
}
