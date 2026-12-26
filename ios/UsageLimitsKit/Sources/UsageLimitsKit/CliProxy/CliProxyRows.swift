import Foundation

/// What a synced account stores in its attributes. None of it is secret, and none of it reaches a
/// widget or a notification.
enum CliProxyAttribute {
    static let source = "source"
    static let hidden = "cliproxyHidden"
    static let credentials = "cliproxyCredentials"
    /// Also stored for an account signed in directly under its address, when the synced entry it
    /// took over knew the id.
    static let stableID = "stableId"
    /// Also stored for a Claude account signed in directly.
    static let workspace = "workspace"
    static let codexWorkspace = "chatgpt_account_id"
    static let project = "project_id"
}

enum CliProxyReference {
    /// The credential reference of every synced account. Nothing is ever stored under it.
    static let none = "cliproxy:none"
    static let key = "cliproxy-management-key"

    /// Whether `reference` is one of the two above, so that no provider may be sent what it names.
    static func isReserved(_ reference: String) -> Bool {
        reference == none || reference == key
    }
}

extension ProviderAccount {
    /// A synced account the server disabled or dropped. It is stored and shown nowhere.
    var isCliProxyHidden: Bool { isCliProxy && attributes[CliProxyAttribute.hidden] == "true" }

    func hiddenByCliProxy() -> ProviderAccount {
        var attributes = attributes
        attributes[CliProxyAttribute.hidden] = "true"
        return with(attributes: attributes)
    }

    /// Without the names of its credential files, which say nothing on another server.
    func withoutCliProxyCredentials() -> ProviderAccount {
        var attributes = attributes
        attributes[CliProxyAttribute.credentials] = nil
        return with(attributes: attributes)
    }

    func with(attributes: [String: String]) -> ProviderAccount {
        ProviderAccount(
            id: id, provider: provider, externalAccountID: externalAccountID, email: email,
            displayName: displayName, plan: plan, credentialReference: credentialReference,
            createdAt: createdAt, lastSuccessfulSync: lastSuccessfulSync, attributes: attributes,
            instanceID: instanceID)
    }

    /// The local id of a new account. The slash before a digest would end the path of a widget's
    /// link to the account, so it is written differently here.
    static func localID(provider: ProviderID, externalID: String, taken: Set<String>) -> String {
        let id = "\(provider.rawValue):" + externalID.replacingOccurrences(of: "/", with: "~")
        return taken.contains(id) ? "\(provider.rawValue):\(UUID().uuidString)" : id
    }

    /// The visible row of one group of the server's list.
    ///
    /// - Parameters:
    ///   - use: the list entry of `group.useCredentialID`.
    ///   - identityPlan: the plan its identity request returned, if one was sent.
    static func synced(
        _ group: CliProxyGroupPlan, use: CliProxyCredential, identityPlan: String?,
        existing: ProviderAccount?, now: Date
    ) throws -> ProviderAccount {
        let provider = use.provider
        var attributes = [CliProxyAttribute.source: "cliproxy"]
        attributes[CliProxyAttribute.credentials] = String(
            decoding: try JSONEncoder().encode(group.credentialIDs), as: UTF8.self)
        attributes[CliProxyAttribute.stableID] = group.identity.stableID
        attributes[CliProxyAttribute.workspace] = group.identity.workspace
        if provider == .codex { attributes[CliProxyAttribute.codexWorkspace] = group.identity.workspace }
        attributes[CliProxyAttribute.project] = group.project

        let plan: String?
        if group.unconfirmed {
            // The file can hold another account by now, and so can what it says about the plan.
            plan = existing?.plan
        } else if provider == .codex {
            // The list repeats an old token's claim, while every usage read names the current plan.
            plan = existing?.plan ?? planLabel(use.plan)
        } else {
            plan = use.plan.flatMap { ClaudeUsageParser.parsePlan(["organization": ["rate_limit_tier": $0]]) }
                ?? identityPlan ?? existing?.plan
        }
        return ProviderAccount(
            // Without the word that marks an external id: the local id is in the widget's file.
            id: existing?.id ?? "\(provider.rawValue):\(UUID().uuidString)",
            provider: provider,
            externalAccountID: existing.flatMap { $0.isCliProxy ? $0.externalAccountID : nil }
                ?? "cliproxy:\(UUID().uuidString)",
            email: group.identity.email,
            displayName: existing?.displayName,
            plan: plan,
            credentialReference: CliProxyReference.none,
            createdAt: existing?.createdAt ?? now,
            lastSuccessfulSync: existing?.lastSuccessfulSync,
            attributes: attributes,
            instanceID: existing?.instanceID)
    }
}

extension CliProxyState {
    /// Whether the removed account `entry` was restored since `before` and did not appear yet. The
    /// account comes back under a new id, so any new or changed entry of its provider counts.
    public func awaitsReturn(of entry: CliProxyAccountEntry, since before: CliProxyState) -> Bool {
        guard address != nil, !accounts.contains(where: { $0.id == entry.id }) else { return false }
        let known = before.accounts.map(\.withoutDistinction)
        return !accounts.contains {
            $0.provider == entry.provider && $0.status != .removed && $0.status != .hidden
                && !known.contains($0.withoutDistinction)
        }
    }
}

extension CliProxyAccountEntry {
    /// The entries of the page. Two with the same provider and masked address would read the same,
    /// so each of them also shows the end of its workspace or organization id, else of its account
    /// id. One that knows neither shows nothing more.
    static func distinguished(_ rows: [(entry: CliProxyAccountEntry, identity: CliProxyIdentity)]) -> [CliProxyAccountEntry] {
        func name(_ entry: CliProxyAccountEntry) -> [CliProxyText?] {
            [CliProxyText(entry.provider.rawValue), entry.maskedEmail.map { CliProxyText($0.lowercased()) }]
        }
        let uses = Dictionary(rows.map { (name($0.entry), 1) }, uniquingKeysWith: +)
        return rows.map { row in
            guard uses[name(row.entry), default: 0] > 1,
                  let id = row.identity.workspace ?? row.identity.stableID else { return row.entry }
            return row.entry.with(distinction: "…" + String(id.unicodeScalars.suffix(4)))
        }
    }

    /// The account alone. The ending comes and goes with the other entries of the page.
    fileprivate var withoutDistinction: CliProxyAccountEntry { with(distinction: nil) }

    private func with(distinction: String?) -> CliProxyAccountEntry {
        CliProxyAccountEntry(
            id: id, provider: provider, maskedEmail: maskedEmail, status: status, distinction: distinction)
    }
}

extension CliProxyAccounts {
    /// The providers whose accounts the app can read through the server.
    static let providers: Set<ProviderID> = [.claude, .codex, .xai, .antigravity]

    /// The stored accounts of `providers` as the rules see them.
    ///
    /// An account without a stored sign-in counts as unsigned. A store that cannot be read says
    /// nothing about that, so its accounts count as direct and stay as they are.
    static func rows(
        _ accounts: [ProviderAccount], of providers: Set<ProviderID> = providers, credentials: any CredentialStore
    ) async -> [CliProxyRow] {
        var rows: [CliProxyRow] = []
        for account in accounts where providers.contains(account.provider) {
            var hasSignIn = false
            if !account.isCliProxy {
                do {
                    hasSignIn = try await credentials.load(reference: account.credentialReference) != nil
                } catch {
                    hasSignIn = true
                }
            }
            rows.append(CliProxyRow(account, hasSignIn: hasSignIn))
        }
        return rows
    }
}

extension CliProxyRow {
    /// - Parameter hasSignIn: ignored for a synced account, which never has one.
    init(_ account: ProviderAccount, hasSignIn: Bool) {
        let attributes = account.attributes
        let external = CliProxyIdentity(provider: account.provider, externalID: account.externalAccountID)
        let workspace = attributes[
            account.provider == .codex ? CliProxyAttribute.codexWorkspace : CliProxyAttribute.workspace]
        let kind: CliProxyRowKind = account.isCliProxy ? .synced : hasSignIn ? .direct : .unsigned
        let stableID: String?
        switch kind {
        case .synced: stableID = attributes[CliProxyAttribute.stableID]
        case .direct: stableID = attributes[CliProxyAttribute.stableID] ?? external.stableID
        case .unsigned: stableID = external.stableID
        }
        self.init(
            id: account.id, kind: kind, externalID: account.externalAccountID, label: account.label,
            identity: CliProxyIdentity(
                provider: account.provider, email: account.email,
                stableID: stableID,
                workspace: workspace ?? (kind == .unsigned ? external.workspace : nil)),
            credentialIDs: attributes[CliProxyAttribute.credentials].flatMap {
                try? JSONDecoder().decode([String].self, from: Data($0.utf8))
            } ?? [],
            hidden: account.isCliProxyHidden,
            project: account.provider == .antigravity ? attributes[CliProxyAttribute.project] : nil)
    }
}

extension CliProxyServerAccount {
    /// Only what the list says.
    init(_ credential: CliProxyCredential) {
        self.init(
            id: credential.id,
            identity: CliProxyIdentity(
                provider: credential.provider, email: credential.email, stableID: nil, workspace: credential.workspace),
            enabled: credential.enabled, needsSignIn: credential.needsSignIn,
            revision: credential.revision, project: credential.project)
    }
}
