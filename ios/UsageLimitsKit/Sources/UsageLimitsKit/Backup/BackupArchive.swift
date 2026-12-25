import Foundation

public enum BackupError: Error, Equatable {
    case invalid, authenticationFailed, encryptionUnavailable, restoreIncomplete
}

/// The encrypted file contains this projection, never a register, snapshot or credential reference.
/// Account-related preferences travel on their own row; layouts refer to positions in `usage`.
public struct BackupArchive: Codable, Sendable {
    struct Usage: Codable, Sendable {
        let provider: ProviderID
        let externalID: String
        let label: String
        let region: ProviderRegion?
        let pinned: Bool
        let muted: Bool
        let alerts: Bool?
    }

    struct Credit: Codable, Sendable {
        let provider: CreditProviderID
        let id: String
        let label: String
        let region: ProviderRegion?
        let teamID: String?
        let threshold: String?
        let pinned: Bool
        let alerts: Bool?

        /// The current id includes region and team. Pre-migration key digests have neither;
        /// restore checks those fields against the local account separately in both cases.
        var hasValidID: Bool {
            let prefix = "credit-\(provider.rawValue)-"
            guard id.hasPrefix(prefix) else { return false }
            let suffix = String(id.dropFirst(prefix.count))
            if suffix.range(of: #"\Akey-[0-9a-f]{1,16}\z"#, options: .regularExpression) != nil { return true }
            let digest = suffix.prefix(16)
            guard digest.count == 16, digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                return false
            }
            var expected = String(digest)
            if region == .cn { expected += "-cn" }
            if let teamID { expected += "-team-" + CreditAccount.shortDigest(teamID) }
            return suffix == expected
        }
    }

    struct Layout: Codable, Sendable {
        let id: String
        let name: String
        let accountIndexes: [Int]
    }

    let version: Int
    let usage: [Usage]
    let credits: [Credit]
    let layouts: [Layout]
    let preferences: BackupPreferences

    public var usageCount: Int { usage.count }
    public var creditCount: Int { credits.count }
    public var layoutCount: Int { layouts.count }

    init(accounts: [ProviderAccount], credits: [CreditAccount], settings: AppSettings, layouts: [WidgetPreset]) throws {
        version = 1
        // Accounts of a CLIProxyAPI server come back with the server, not with a backup.
        let accounts = accounts.filter { !$0.isCliProxy }
        // More can be stored: a pinned account can come back from the server beside three others.
        let pins = Set(PinnedAccounts.select(
            enabled: true, pinnedIDs: settings.pinnedAccountKeys, usageAccountIDs: accounts.map(\.pinKey)))
        let notifications = settings.notifications
        let overrides = notifications.alertPolicy.accountOverrides
        usage = accounts.map { account in
            Usage(provider: account.provider, externalID: account.externalAccountID,
                  label: Self.exportLabel(account.label, fallback: account.provider.displayName),
                  region: Self.region(of: account), pinned: pins.contains(account.pinKey),
                  muted: notifications.mutedAccountIDs.contains(account.id), alerts: overrides[account.id])
        }
        self.credits = credits.map { account in
            Credit(provider: account.provider, id: account.id,
                   label: Self.exportLabel(account.label, fallback: account.provider.displayName),
                   region: account.provider.hasRegion ? account.region : nil,
                   teamID: account.provider.acceptsTeamID ? account.teamID : nil,
                   threshold: account.attributes[CreditAccount.lowThresholdKey],
                   pinned: settings.lockScreenCreditKey == account.pinKey, alerts: overrides["credit:" + account.id])
        }
        let indexes = Dictionary(uniqueKeysWithValues: accounts.enumerated().map { ($0.element.id, $0.offset) })
        self.layouts = layouts.enumerated().map { index, layout in
            Layout(id: layout.id, name: Self.exportLabel(layout.name, fallback: "Custom \(index + 1)"),
                   accountIndexes: layout.accountIDs.compactMap { indexes[$0] })
        }
        preferences = BackupPreferences(settings)
        try validate()
    }

    static func region(of account: ProviderAccount) -> ProviderRegion? {
        guard !ProviderRegion.options(for: account.provider).isEmpty else { return nil }
        return account.attributes[ProviderRegion.key].flatMap(ProviderRegion.init(rawValue:))
            ?? ProviderRegion.defaultRegion(for: account.provider)
    }

    private static func exportLabel(_ label: String, fallback: @autoclosure () -> String) -> String {
        validLabel(label) ? label : fallback()
    }

    static func validLabel(_ text: String, limit: Int = 256) -> Bool {
        text.utf8.count <= limit && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !text.utf8.contains { $0 < 32 || $0 == 127 }
    }

    static func validThreshold(_ text: String) -> Bool {
        guard text.utf8.count <= 170,
              text.range(of: #"\A[0-9]+(?:\.[0-9]+)?\z"#, options: .regularExpression) != nil else { return false }
        // Decimal(string:) can silently round. Compare the plain digits, ignoring only redundant zeros.
        var canonical = text.drop(while: { $0 == "0" })
        if canonical.contains(".") {
            while canonical.last == "0" { canonical = canonical.dropLast() }
            if canonical.last == "." { canonical = canonical.dropLast() }
        }
        let plain = canonical.first == "." ? "0" + canonical : String(canonical)
        guard let value = Decimal(string: plain, locale: Locale(identifier: "en_US_POSIX")) else { return false }
        return value > 0 && value.description == plain
    }

    static func validVersion(_ version: Int) -> Bool { version == 1 }

    func validate() throws {
        guard Self.validVersion(version), usage.count <= 256, credits.count <= 256, layouts.count <= 128,
              Set(usage.map { "\($0.provider.rawValue):\($0.externalID)" }).count == usage.count,
              Set(credits.map(\.id)).count == credits.count, Set(layouts.map(\.id)).count == layouts.count,
              usage.filter(\.pinned).count <= PinnedAccounts.limit, credits.filter(\.pinned).count <= 1
        else { throw BackupError.invalid }
        for account in usage {
            let options = ProviderRegion.options(for: account.provider)
            guard Self.validLabel(account.label), Self.validLabel(account.externalID, limit: 512),
                  account.region.map(options.contains) ?? options.isEmpty else { throw BackupError.invalid }
            if let alternate = options.first(where: { $0 != ProviderRegion.defaultRegion(for: account.provider) }) {
                guard account.externalID.hasPrefix(alternate.rawValue + ":") == (account.region == alternate) else {
                    throw BackupError.invalid
                }
            }
        }
        for credit in credits {
            guard Self.validLabel(credit.label), (credit.region != nil) == credit.provider.hasRegion,
                  credit.threshold.map(Self.validThreshold) ?? true else { throw BackupError.invalid }
            if let teamID = credit.teamID {
                guard credit.provider.acceptsTeamID,
                      teamID.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil
                else { throw BackupError.invalid }
            }
            guard credit.hasValidID else { throw BackupError.invalid }
        }
        for layout in layouts {
            guard UUID(uuidString: layout.id) != nil, Self.validLabel(layout.name),
                  layout.accountIndexes.count <= usage.count,
                  Set(layout.accountIndexes).count == layout.accountIndexes.count,
                  layout.accountIndexes.allSatisfy(usage.indices.contains) else { throw BackupError.invalid }
        }
        try preferences.validate()
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    static func decode(_ data: Data) throws -> BackupArchive {
        guard data.count <= maximumFileSize else { throw BackupError.invalid }
        let archive = try JSONDecoder().decode(Self.self, from: data)
        try archive.validate()
        // Version 1 has one wire representation. Reject unknown or duplicate keys rather
        // than silently dropping fields from an unrecognised format during restore.
        guard try archive.encoded() == data else { throw BackupError.invalid }
        return archive
    }
}
