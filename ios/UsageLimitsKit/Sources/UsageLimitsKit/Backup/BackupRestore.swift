import Foundation

private struct BackupJournal: Codable {
    let accounts: [ProviderAccount]
    let credits: [CreditAccount]
    let settings: AppSettings
    let layouts: [WidgetPreset]

    func write(to url: URL) throws {
        let data = try JSONEncoder().encode(self)
        try data.write(to: url, options: [.atomic])
    }
}

extension UsageLimitsContainer {
    private var restoreJournalURL: URL {
        containerDirectory.appendingPathComponent("backup-restore-journal.json")
    }

    /// Runs `operation` while no alert is posted and no synced account or sign-in is written.
    private func withRegisterHeld<T: Sendable>(
        _ operation: @escaping @Sendable (isolated UsageLimitsContainer) async throws -> T
    ) async throws -> T {
        try await withNotificationDelivery { container in
            await container.cliProxySync.changes.acquire()
            defer { container.cliProxySync.changes.release() }
            return try await operation(container)
        }
    }

    private func rollBackInterruptedRestore(presets: WidgetPresetStore) async throws {
        guard FileManager.default.fileExists(atPath: restoreJournalURL.path) else { return }
        let data = try Data(contentsOf: restoreJournalURL)
        let journal = try JSONDecoder().decode(BackupJournal.self, from: data)
        let current = try await repository.allUsage().map(\.account)
        // The server decides about its accounts, not the journal: one it added since stays, and
        // one that is gone since does not come back.
        let known = Set(journal.accounts.map(\.id))
        let live = Set(current.map(\.id))
        let accounts = journal.accounts.filter { !$0.isCliProxy || live.contains($0.id) }
            + current.filter { $0.isCliProxy && !known.contains($0.id) }
        try await repository.restoreMetadata(accounts, replacing: current)
        try await creditRepository.restoreMetadata(journal.credits, replacing: try await checkedCredits().map(\.account))
        if try await presets.load() != journal.layouts { try await presets.save(journal.layouts) }
        _ = try await save(settings: journal.settings)
        try FileManager.default.removeItem(at: restoreJournalURL)
    }

    public func encryptedBackup(password: String, presets: WidgetPresetStore = .shared) async throws -> Data {
        let archive = try await withRegisterHeld { container in
            try await container.rollBackInterruptedRestore(presets: presets)
            return try await BackupArchive(accounts: container.checkedUsage().map(\.account),
                credits: container.checkedCredits().map(\.account), settings: container.checkedSettings(), layouts: presets.load())
        }
        return try archive.encrypted(password: password)
    }

    /// Run before reading preferences on launch, including a background-only launch.
    public func recoverInterruptedBackup(presets: WidgetPresetStore = .shared) async throws {
        guard FileManager.default.fileExists(atPath: restoreJournalURL.path) else { return }
        try await withRegisterHeld { container in
            try await container.rollBackInterruptedRestore(presets: presets)
        }
    }

    /// What a restore came to.
    public struct RestoreReport: Sendable {
        /// The settings as they are stored afterwards.
        public let settings: AppSettings
        /// How many accounts were not restored because another member of the same Codex workspace
        /// has their place.
        public let leftOutCount: Int
    }

    @discardableResult
    public func restoreBackup(_ archive: BackupArchive, presets: WidgetPresetStore = .shared) async throws -> RestoreReport {
        try archive.validate()
        return try await withRegisterHeld { container in
            try await container.rollBackInterruptedRestore(presets: presets)
            return try await container.applyBackup(archive, presets: presets)
        }
    }

    private func applyBackup(_ archive: BackupArchive, presets: WidgetPresetStore) async throws -> RestoreReport {
        let previousUsage = try await repository.allUsage().map(\.account)
        let previousCredits = try await checkedCredits().map(\.account)
        let previousLayouts = try await presets.load()
        let previousSettings = try await checkedSettings()
        let aliases = try await creditAliases(for: archive.credits, local: previousCredits)
        let rows = await CliProxyAccounts.rows(previousUsage, credentials: credentials)
        let plan = try BackupRestore(archive, accounts: previousUsage, rows: rows, credits: previousCredits, aliases: aliases,
                                     settings: previousSettings, layouts: previousLayouts)
        let journal = BackupJournal(accounts: previousUsage, credits: previousCredits, settings: previousSettings,
                                    layouts: previousLayouts)
        try Task.checkCancellation()
        try journal.write(to: restoreJournalURL)
        do {
            if plan.accounts != previousUsage {
                try await repository.restoreMetadata(plan.accounts, replacing: previousUsage)
            }
            if plan.credits != previousCredits {
                try await creditRepository.restoreMetadata(plan.credits, replacing: previousCredits)
            }
            if plan.layouts != previousLayouts {
                try await presets.save(plan.layouts)
            }
            let stored = try await save(settings: plan.settings)
            try FileManager.default.removeItem(at: restoreJournalURL)
            return RestoreReport(settings: stored, leftOutCount: plan.leftOutCount)
        } catch {
            do {
                try await rollBackInterruptedRestore(presets: presets)
            } catch {
                throw BackupError.restoreIncomplete
            }
            throw error
        }
    }

    /// Only a local key can prove that a legacy FNV id and a region/team-scoped SHA id
    /// describe the same balance. Neither the key nor its reference travels in the archive.
    private func creditAliases(for rows: [BackupArchive.Credit], local: [CreditAccount]) async throws -> [String: CreditAccount] {
        var aliases: [String: CreditAccount] = [:]
        for account in local {
            let prefix = "credit-\(account.provider.rawValue)-"
            let legacy = account.id.hasPrefix(prefix + "key-")
            guard rows.contains(where: { row in
                row.provider == account.provider && row.teamID == account.teamID
                    && (row.region ?? .intl) == account.region && row.id.hasPrefix(prefix + "key-") != legacy
            }), let key = try await credentials.load(reference: account.credentialReference)?.accessToken,
                !key.isEmpty else { continue }
            let oldID = prefix + Self.pastedKeyIdentity(key)
            let modernID = CreditAccount.accountID(provider: account.provider, key: key,
                                                   region: account.region, teamID: account.teamID)
            let alias = legacy ? modernID : oldID
            guard account.id == (legacy ? oldID : modernID), rows.contains(where: {
                $0.id == alias && $0.teamID == account.teamID && ($0.region ?? .intl) == account.region
            }) else { continue }
            guard aliases.updateValue(account, forKey: alias) == nil else { throw BackupError.invalid }
        }
        return aliases
    }
}

struct BackupRestore {
    var accounts: [ProviderAccount] = []
    var credits: [CreditAccount] = []
    var layouts: [WidgetPreset] = []
    var settings: AppSettings
    private(set) var leftOutCount = 0

    /// - Parameters:
    ///   - local: every stored account, the hidden ones too.
    ///   - rows: the accounts among them that a CLIProxyAPI server could list.
    init(_ archive: BackupArchive, accounts local: [ProviderAccount], rows: [CliProxyRow] = [], credits localCredits: [CreditAccount],
         aliases: [String: CreditAccount] = [:], settings current: AppSettings, layouts localLayouts: [WidgetPreset]) throws {
        settings = archive.preferences.settings
        let now = Date()
        var remaining = Set(local.map(\.id))
        // Decided for all of them before any is placed; other providers have no `rows`.
        let targets = CliProxySignIn.restoreTargets(archive.usage.map {
            CliProxyBackupAccount(provider: $0.provider, externalID: $0.externalID, label: $0.label)
        }, rows: rows)
        // By position in the archive, which its layouts refer to; nil for one that is left out.
        var placedIDs: [String?] = []
        for (row, target) in zip(archive.usage, targets) {
            let matches: [ProviderAccount]
            let canonicalID: String
            if CliProxyAccounts.providers.contains(row.provider) {
                switch target {
                case .row(let id): matches = local.filter { $0.id == id }
                case .new: matches = []
                case .leftOut:
                    placedIDs.append(nil)
                    leftOutCount += 1
                    continue
                }
                canonicalID = ProviderAccount.localID(
                    provider: row.provider, externalID: row.externalID, taken: Set(local.map(\.id) + accounts.map(\.id)))
            } else {
                matches = local.filter { $0.provider == row.provider && $0.externalAccountID == row.externalID }
                canonicalID = "\(row.provider.rawValue):\(row.externalID)"
            }
            let account: ProviderAccount
            if let existing = matches.first {
                guard matches.count == 1, BackupArchive.region(of: existing) == row.region else { throw BackupError.invalid }
                remaining.remove(existing.id)
                // The provider owns a live account's identity and display name. Never let a
                // file relabel the credentials a user is about to spend or reconnect with.
                account = existing
            } else {
                guard !local.contains(where: { $0.id == canonicalID }) else { throw BackupError.invalid }
                account = ProviderAccount(id: canonicalID, provider: row.provider, externalAccountID: row.externalID,
                    email: nil, displayName: row.label, plan: nil, credentialReference: Self.inertReference(),
                    createdAt: now, lastSuccessfulSync: nil, attributes: row.region.map { [ProviderRegion.key: $0.rawValue] } ?? [:],
                    instanceID: UUID().uuidString)
            }
            accounts.append(account)
            placedIDs.append(account.id)
            if row.pinned { settings.pinnedAccountKeys.append(account.pinKey) }
            if row.muted { settings.notifications.mutedAccountIDs.insert(account.id) }
            settings.notifications.alertPolicy.accountOverrides[account.id] = row.alerts
        }
        for account in local where remaining.contains(account.id) {
            accounts.append(account)
            if current.notifications.mutedAccountIDs.contains(account.id) { settings.notifications.mutedAccountIDs.insert(account.id) }
            settings.notifications.alertPolicy.accountOverrides[account.id] = current.notifications.alertPolicy.accountOverrides[account.id]
        }
        // V1 carries the order of the exported rows only. A server account absent from the
        // archive must not jump to the end just because the backup enables manual order.
        if settings.accountsManuallyOrdered {
            let restored = accounts.filter { !remaining.contains($0.id) && !$0.isCliProxyHidden }.map(\.id)
            let existing = Set(local.map(\.id))
            let register = local + accounts.filter { !existing.contains($0.id) }
            accounts = OverviewOrder.manual(restored).applying(to: register, id: \.id)
            if restored.count < 2 { settings.accountsManuallyOrdered = current.accountsManuallyOrdered }
        }
        // The backup knows nothing about these, so their pins stay as far as the limit allows.
        var visiblePins = accounts.filter { !$0.isCliProxyHidden && settings.pinnedAccountKeys.contains($0.pinKey) }.count
        for account in local where account.isCliProxy && remaining.contains(account.id)
            && current.pinnedAccountKeys.contains(account.pinKey) {
            if !account.isCliProxyHidden {
                guard visiblePins < PinnedAccounts.limit else { continue }
                visiblePins += 1
            }
            settings.pinnedAccountKeys.append(account.pinKey)
        }

        let creditByID = Dictionary(uniqueKeysWithValues: localCredits.map { ($0.id, $0) })
        var included = Set<String>()
        for row in archive.credits {
            let account: CreditAccount
            if let existing = creditByID[row.id] ?? aliases[row.id] {
                guard aliases[row.id] == nil || creditByID[row.id] == nil,
                      existing.provider == row.provider, existing.teamID == row.teamID,
                      (!row.provider.hasRegion || existing.region == row.region) else { throw BackupError.invalid }
                account = existing.restoring(label: row.label, threshold: row.threshold, sortOrder: credits.count)
            } else {
                var attributes: [String: String] = [:]
                attributes[CreditAccount.regionKey] = row.region?.rawValue
                attributes[CreditAccount.teamIDKey] = row.teamID
                attributes[CreditAccount.lowThresholdKey] = row.threshold
                account = CreditAccount(id: row.id, provider: row.provider, label: row.label,
                    credentialReference: Self.inertReference(), attributes: attributes, sortOrder: credits.count,
                    createdAt: now, instanceID: UUID().uuidString)
            }
            guard included.insert(account.id).inserted else { throw BackupError.invalid }
            credits.append(account)
            if row.pinned { settings.lockScreenCreditKey = account.pinKey }
            settings.notifications.alertPolicy.accountOverrides["credit:" + account.id] = row.alerts
        }
        for account in localCredits where !included.contains(account.id) {
            credits.append(account.restoring(label: account.label, threshold: account.attributes[CreditAccount.lowThresholdKey],
                                             sortOrder: credits.count))
            let key = "credit:" + account.id
            settings.notifications.alertPolicy.accountOverrides[key] = current.notifications.alertPolicy.accountOverrides[key]
        }
        let synced = Set(local.filter(\.isCliProxy).map(\.id))
        for layout in archive.layouts {
            let restored = layout.accountIndexes.compactMap { placedIDs[$0] }
            // All its accounts were left out. Empty, it would replace the one that is here.
            if restored.isEmpty, !layout.accountIndexes.isEmpty { continue }
            // An export leaves synced accounts out of a layout; restoring it must not remove them.
            let kept = localLayouts.first { $0.id == layout.id }?.accountIDs
                .filter { synced.contains($0) && !restored.contains($0) } ?? []
            layouts.append(WidgetPreset(id: layout.id, name: layout.name, accountIDs: restored + kept))
        }
        let restoredIDs = Set(layouts.map(\.id))
        layouts.append(contentsOf: localLayouts.filter { !restoredIDs.contains($0.id) })
    }

    // A reference generated here can never point at an orphaned keychain item for this id.
    private static func inertReference() -> String { "restore:" + UUID().uuidString }
}
