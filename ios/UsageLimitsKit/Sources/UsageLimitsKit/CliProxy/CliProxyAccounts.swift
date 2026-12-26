import Foundation

/// Which account of a CLIProxyAPI server is which account in the app.
///
/// The rules are the shared Android/iOS contract in `shared/test-vectors/cliproxy-accounts.json`;
/// the names in capitals below are the names used there. Nothing here reads a clock, a store or
/// the network.

/// Who an account is. Nil means unknown, and unknown never equals anything.
struct CliProxyIdentity: Codable, Sendable {
    let provider: ProviderID
    let email: String?
    /// Claude account.uuid, Antigravity id, xAI user_id. Codex has none.
    let stableID: String?
    /// Codex chatgpt_account_id or Claude organization.uuid.
    let workspace: String?

    init(provider: ProviderID, email: String?, stableID: String?, workspace: String?) {
        self.provider = provider
        self.email = email
        self.stableID = stableID
        self.workspace = workspace
    }

    /// What the external id of an unsigned row or a backup row says. Not for a direct Codex row:
    /// its external id can be a user id, so its workspace comes from its attributes.
    init(provider: ProviderID, externalID: String) {
        let plain = CliProxyExternalID(externalID).plain
        let isAddress = plain.unicodeScalars.contains("@")
        self.init(
            provider: provider,
            email: isAddress ? plain : nil,
            stableID: isAddress || provider == .codex ? nil : plain,
            workspace: !isAddress && provider == .codex ? plain : nil)
    }

    /// These values, and those of `other` where this identity knows none.
    func filled(from other: CliProxyIdentity) -> CliProxyIdentity {
        CliProxyIdentity(
            provider: provider,
            email: CliProxyText.knownEmail(email) ?? CliProxyText.knownEmail(other.email),
            stableID: stableID ?? other.stableID,
            workspace: workspace ?? other.workspace)
    }
}

/// One credential of the server. Straight from the list its identity holds only what the list
/// says; `CliProxyAccounts.identity` gives the one to group and reconcile with.
struct CliProxyServerAccount: Sendable {
    let id: String
    let identity: CliProxyIdentity
    let enabled: Bool
    let needsSignIn: Bool
    /// Its identity request was needed and gave no answer, and nothing is remembered for it.
    var unresolved = false
    /// The same, but something is remembered, from before the server last wrote the file. It still
    /// says where the file belongs, but another account can be behind it by now.
    var unconfirmed = false
    /// When the server last wrote the file, as it says so.
    var revision: String?
    /// Antigravity only.
    var project: String?
}

enum CliProxyRowKind: String, Sendable {
    /// Has a stored sign-in.
    case direct
    /// Came from the server.
    case synced
    /// Restored from a backup, without a stored sign-in.
    case unsigned
}

/// A stored account. `id` and `externalID` are independent: the id stays when a synced row
/// becomes direct.
struct CliProxyRow: Sendable {
    let id: String
    let kind: CliProxyRowKind
    let externalID: String
    let label: String?
    let identity: CliProxyIdentity
    let credentialIDs: [String]
    let hidden: Bool
    /// Antigravity only.
    var project: String?
}

/// The record that keeps an account away which the user removed in the app.
struct CliProxyRemoval: Codable, Sendable {
    let id: String
    let identity: CliProxyIdentity
    let credentialIDs: [String]
}

/// What the app knows about one credential from an earlier identity request.
struct CliProxyRememberedIdentity: Sendable, Codable {
    let provider: ProviderID
    let listedEmail: String?
    let listedWorkspace: String?
    let listedRevision: String?
    let email: String?
    let stableID: String?
    let workspace: String?
    let resolvedAt: Date
}

enum CliProxyGroupResult: String, Sendable {
    case added, synced, direct, removed
    /// It may be an account the app already has, and nothing says which. Nothing is added or read.
    case kept
}

/// One account of the server, with every credential file that belongs to it.
struct CliProxyGroupPlan: Sendable {
    /// Sorted by UTF-8 bytes.
    let credentialIDs: [String]
    let useCredentialID: String
    /// For an added or synced group the values the row stores afterwards, for the others what
    /// the server knows. A direct row is never changed.
    let identity: CliProxyIdentity
    let needsSignIn: Bool
    /// Whether the used credential is; then no usage is read through it.
    let unconfirmed: Bool
    /// Whether the used credential is.
    let unresolved: Bool
    /// The Google project to ask with; nil when neither the list nor the row knows one.
    let project: String?
    let result: CliProxyGroupResult
    /// The matched row or removal record; nil when added or kept.
    let matchedID: String?
}

struct CliProxyPlan: Sendable {
    /// In order of their first credential id.
    let groups: [CliProxyGroupPlan]
    /// Every synced row that is hidden afterwards, also those that were hidden before. All other
    /// synced rows are visible.
    let hiddenRowIDs: [String]
    /// Every record that stays, with the values a matched one took over.
    let removals: [CliProxyRemoval]
}

enum CliProxyAccounts {

    // MARK: - Identities

    static let identityLifetime: TimeInterval = 24 * 60 * 60

    /// Whether the identity request has to be sent for a credential as the list gives it.
    static func shouldAskIdentity(
        _ listed: CliProxyServerAccount, remembered: CliProxyRememberedIdentity?, now: Date
    ) -> Bool {
        guard needsIdentity(listed) else { return false }
        guard let remembered, isSameCredential(listed, remembered), isSameRevision(listed, remembered) else { return true }
        let age = now.timeIntervalSince(remembered.resolvedAt)
        return age < 0 || age >= identityLifetime
    }

    /// Whether a credential is unresolved, given what is remembered after the requests of this
    /// pass. A good answer is remembered, so without one for the same entry there was none.
    static func isUnresolved(_ listed: CliProxyServerAccount, remembered: CliProxyRememberedIdentity?) -> Bool {
        needsIdentity(listed) && remembered.map { isSameCredential(listed, $0) } != true
    }

    /// Whether what is remembered is older than the file and was not confirmed in this pass. A good
    /// answer is remembered with the revision of the list, so without one there was none.
    static func isUnconfirmed(_ listed: CliProxyServerAccount, remembered: CliProxyRememberedIdentity?) -> Bool {
        guard needsIdentity(listed), let remembered else { return false }
        return isSameCredential(listed, remembered) && !isSameRevision(listed, remembered)
    }

    /// Whether the list alone does not say who an account is that could be asked.
    private static func needsIdentity(_ listed: CliProxyServerAccount) -> Bool {
        guard listed.enabled, !listed.needsSignIn else { return false }
        switch listed.identity.provider {
        case .claude, .antigravity, .xai:
            return true
        case .codex:
            return CliProxyText.knownEmail(listed.identity.email) == nil || listed.identity.workspace == nil
        case .kimi, .devin, .meta, .zai, .opencode, .ollama, .minimax, .ccode:
            return false
        }
    }

    /// What to remember after an answer to the identity request, or nil when the answer counts
    /// as failed; then `previous` stays as it is, with its time.
    static func remembering(
        _ answer: CliProxyIdentity, for listed: CliProxyServerAccount,
        previous: CliProxyRememberedIdentity?, now: Date
    ) -> CliProxyRememberedIdentity? {
        let provider = listed.identity.provider
        let listedEmail = CliProxyText.knownEmail(listed.identity.email)
        let listedWorkspace = Self.listedWorkspace(listed)
        var email = CliProxyText.knownEmail(answer.email)
        var workspace = provider == .codex || provider == .claude ? answer.workspace : nil
        if provider == .codex {
            guard listedEmail != nil || email != nil, listedWorkspace != nil || workspace != nil else { return nil }
        } else {
            guard let stableID = answer.stableID else { return nil }
            if let previous, isSameCredential(listed, previous),
               previous.stableID.map(CliProxyText.init) == CliProxyText(stableID) {
                if isSameRevision(listed, previous) {
                    email = email ?? previous.email
                    workspace = workspace ?? previous.workspace
                } else if provider == .claude, workspace == nil, previous.workspace != nil {
                    // The file can hold another organization of this account by now. Taken as good,
                    // the answer would match the entry of the remembered one by the account id.
                    return nil
                }
            }
        }
        return CliProxyRememberedIdentity(
            provider: provider, listedEmail: listedEmail, listedWorkspace: listedWorkspace,
            listedRevision: listed.revision, email: email,
            stableID: provider == .codex ? nil : answer.stableID, workspace: workspace, resolvedAt: now)
    }

    /// The identity a credential is grouped with. The age of `remembered` does not matter here.
    static func identity(
        of listed: CliProxyServerAccount, remembered: CliProxyRememberedIdentity?
    ) -> CliProxyIdentity {
        let known = remembered.flatMap { isSameCredential(listed, $0) ? $0 : nil }
        return CliProxyIdentity(
            provider: listed.identity.provider,
            email: CliProxyText.knownEmail(listed.identity.email) ?? CliProxyText.knownEmail(known?.email),
            stableID: known?.stableID,
            workspace: listedWorkspace(listed) ?? known?.workspace)
    }

    private static func listedWorkspace(_ listed: CliProxyServerAccount) -> String? {
        listed.identity.provider == .codex ? listed.identity.workspace : nil
    }

    /// Compares list entries, not identities, so here unknown equals unknown.
    private static func isSameCredential(
        _ listed: CliProxyServerAccount, _ remembered: CliProxyRememberedIdentity
    ) -> Bool {
        listed.identity.provider == remembered.provider
            && CliProxyText.email(listed.identity.email) == CliProxyText.email(remembered.listedEmail)
            && listedWorkspace(listed).map(CliProxyText.init) == remembered.listedWorkspace.map(CliProxyText.init)
    }

    /// Not part of `isSameCredential`: a renewed token changes the revision too. Unknown equals
    /// unknown here as well.
    private static func isSameRevision(
        _ listed: CliProxyServerAccount, _ remembered: CliProxyRememberedIdentity
    ) -> Bool {
        listed.revision.map(CliProxyText.init) == remembered.listedRevision.map(CliProxyText.init)
    }

    // MARK: - Reconcile

    /// The direct Claude rows whose organization has to be read with their own sign-in before
    /// `reconcile`, because the server names one for their account. Even a single one can be
    /// another than the row's own.
    static func claudeRowsToRead(accounts: [CliProxyServerAccount], rows: [CliProxyRow]) -> [String] {
        claudeRows(rows, groups: grouped(accounts)) { groups in groups.contains { $0.subject.workspace != nil } }
    }

    /// GROUP, RECONCILE and UNRESOLVED. `accounts` carry the identities of `identity(of:remembered:)`. A row
    /// without an organization, because its read failed, takes no part in the matching when the
    /// server lists its account in several; what nothing else matches of its account is not added either.
    static func reconcile(
        accounts: [CliProxyServerAccount], complete: Bool, rows: [CliProxyRow], removals: [CliProxyRemoval]
    ) -> CliProxyPlan {
        let groups = grouped(accounts)
        let ambiguous = Set(claudeRows(rows, groups: groups) { $0.count > 1 }.map(CliProxyText.init))
        var plans = [CliProxyGroupPlan?](repeating: nil, count: groups.count)

        /// Matches the groups that are still open and returns the pairs.
        func settle(
            _ candidates: [CliProxySubject], as result: CliProxyGroupResult, tiers: [CliProxyTier] = CliProxyTier.match
        ) -> [(group: CliProxyGroup, candidate: CliProxySubject)] {
            let pending = groups.indices.filter { plans[$0] == nil }
            let partners = CliProxySubject.match(pending.map { groups[$0].subject }, candidates, tiers: tiers)
            return zip(pending, partners).compactMap { index, partner in
                guard let partner else { return nil }
                plans[index] = groups[index].plan(result, matching: candidates[partner])
                return (groups[index], candidates[partner])
            }
        }

        let direct = rows.filter { $0.kind == .direct && !ambiguous.contains(CliProxyText($0.id)) }
            .map(CliProxySubject.init(row:))
        let matchedDirect = settle(direct, as: .direct)
        let covered = matchedDirect.map { $0.group.subject }
        // Of every kind.
        var matchedRows = Set(matchedDirect.map { CliProxyText($0.candidate.id) })

        let records = removals.map(CliProxySubject.init(removal:))
        var matchedRemovals = settle(records, as: .removed)

        // A synced row that fits an account with a direct row belongs to that account, never to
        // another organization of the same address.
        let openKeys = Set(groups.indices.filter { plans[$0] == nil }.compactMap { groups[$0].subject.key })
        let everySynced = rows.filter { $0.kind == .synced }.map(CliProxySubject.init(row:))
        let synced = everySynced.filter { row in
            if let key = row.key, openKeys.contains(key) { return true }
            return !covered.contains { $0.matches(row, in: CliProxyTier.match) }
        }
        matchedRows.formUnion(settle(synced, as: .synced).map { CliProxyText($0.candidate.id) })

        let unsigned = rows.filter { $0.kind == .unsigned }.map(CliProxySubject.init(row:))
        matchedRows.formUnion(
            settle(unsigned, as: .synced, tiers: [.restoredDigest, .restoredAddress, .restoredMask] + CliProxyTier.match)
                .map { CliProxyText($0.candidate.id) })

        // One of these groups is the undecided row's own account, and nothing says which. Added,
        // that account would be shown twice; the next successful read decides.
        let undecided = rows.filter { $0.kind == .direct && ambiguous.contains(CliProxyText($0.id)) }
            .map(CliProxySubject.init(row:)).sorted { CliProxyText.precedes($0.id, $1.id) }
        for index in groups.indices where plans[index] == nil {
            let subject = groups[index].subject
            if let row = undecided.first(where: {
                $0.identity.provider == subject.identity.provider && $0.stableID == subject.stableID
            }) {
                plans[index] = groups[index].plan(.direct, matching: row)
            }
        }

        // UNRESOLVED. Such a group could be an account the app already has, so it must not add a
        // second entry, take over another account or hide its own.
        let unresolved = keyed(accounts.filter { $0.enabled && $0.unresolved })
            .sorted { CliProxyText.precedes($0.members[0].id, $1.members[0].id) }
        let resolvedSubjects = groups.map(\.subject)
        var unresolvedPlans: [CliProxyGroupPlan] = []
        /// With the synced entries that kept the group from being given away.
        var unsettled: [(group: CliProxyGroup, owners: [CliProxySubject])] = []
        // As they are before any of these groups is settled, so that the order of the files does
        // not matter.
        let hiddenBefore = Set(rows.filter(\.hidden).map { CliProxyText($0.id) })
        let unmatchedSynced = synced.filter {
            let id = CliProxyText($0.id)
            return !matchedRows.contains(id) && !hiddenBefore.contains(id)
        }
        for group in unresolved {
            let subject = group.subject
            func only(_ candidates: [CliProxySubject], in tiers: [CliProxyTier]) -> CliProxySubject? {
                let fitting = candidates.filter { subject.matches($0, in: tiers) }
                return fitting.count == 1 ? fitting[0] : nil
            }
            // A file name alone does not give the usage of a file to an entry that is known by its
            // address or id: another account can be signed in under the same name.
            let openSynced = synced.filter {
                !matchedRows.contains(CliProxyText($0.id))
                    && (($0.email == nil && $0.stableID == nil) || subject.fits($0, in: .email))
            }
            let ownDirect = only(direct, in: CliProxyTier.match)
            let ownRecord = only(records, in: CliProxyTier.match)
            // Given away, the file would be missing for the entry it belongs to, which a complete
            // list then hides.
            let owners = ownDirect == nil && ownRecord == nil ? [] : unmatchedSynced.filter {
                !subject.conflicts(with: $0) && (subject.email == nil || subject.isRelative($0))
            }
            if !owners.isEmpty {
                unsettled.append((group, owners))
            } else if let row = ownDirect {
                matchedRows.insert(CliProxyText(row.id))
                unresolvedPlans.append(group.plan(.direct, matching: row))
            } else if let record = ownRecord {
                matchedRemovals.append((group: group, candidate: record))
                unresolvedPlans.append(group.plan(.removed, matching: record))
            } else if let row = only(openSynced, in: [.credential]) {
                matchedRows.insert(CliProxyText(row.id))
                unresolvedPlans.append(group.plan(.synced, matching: row))
            } else {
                unsettled.append((group, []))
            }
        }

        // Only now is it known what nothing has matched, whatever the order of the files.
        let matchedRecords = Set(matchedRemovals.map { CliProxyText($0.candidate.id) })
        let openRecords = records.filter { !matchedRecords.contains(CliProxyText($0.id)) }
        let openUnsigned = unsigned.filter { !matchedRows.contains(CliProxyText($0.id)) }
        // Without hidden ones: an account deleted long ago must not keep a new one away.
        let openRows = rows.filter {
            $0.kind != .unsigned && !$0.hidden && !matchedRows.contains(CliProxyText($0.id))
        }.map(CliProxySubject.init(row:))
        let others: [CliProxySubject] = direct + undecided + records + resolvedSubjects
        var untouched: Set<CliProxyText> = []
        for (group, owners) in unsettled {
            let subject = group.subject
            var relatives = owners + everySynced.filter(subject.isRelative)
            relatives += openUnsigned.filter { !subject.contradictsMask(of: $0) && !subject.conflicts(with: $0) }
            var isKept = others.contains(where: subject.isRelative)
            if subject.email == nil {
                relatives += openRows.filter { !subject.conflicts(with: $0) }
                isKept = isKept || openRecords.contains { !subject.conflicts(with: $0) }
            }
            if isKept || !relatives.isEmpty {
                untouched.formUnion(relatives.map { CliProxyText($0.id) })
                unresolvedPlans.append(group.plan(.kept, matching: nil))
            } else {
                unresolvedPlans.append(group.plan(.added, matching: nil))
            }
        }

        let hidden = rows.filter { row in
            let id = CliProxyText(row.id)
            guard row.kind == .synced, !matchedRows.contains(id) else { return false }
            return row.hidden || (complete && !untouched.contains(id))
        }
        // The user brought these accounts back with a direct sign-in. One that also fits another
        // group stays, because it may keep that one away.
        let subjects = resolvedSubjects + unresolved.map(\.subject)
        let coveredIDs = Set(covered.map { CliProxyText($0.id) })
        let ended = records.filter { record in
            let fitting = subjects.filter { $0.matches(record, in: CliProxyTier.match) }
            return fitting.count == 1 && coveredIDs.contains(CliProxyText(fitting[0].id))
        }
        var kept = Dictionary(removals.map { (CliProxyText($0.id), $0) }, uniquingKeysWith: { first, _ in first })
        for (group, matched) in matchedRemovals {
            guard let record = kept[CliProxyText(matched.id)] else { continue }
            let credentialIDs = Set(record.credentialIDs.map(CliProxyText.init)).union(group.subject.credentialIDs)
            kept[CliProxyText(record.id)] = CliProxyRemoval(
                id: record.id, identity: record.identity.filled(from: group.subject.identity),
                credentialIDs: credentialIDs.map(\.text).sorted(by: CliProxyText.precedes))
        }
        for record in ended { kept[CliProxyText(record.id)] = nil }
        let resolvedPlans = zip(groups, plans).map { group, plan in plan ?? group.plan(.added, matching: nil) }
        return CliProxyPlan(
            groups: (resolvedPlans + unresolvedPlans)
                .sorted { CliProxyText.precedes($0.credentialIDs[0], $1.credentialIDs[0]) },
            hiddenRowIDs: hidden.map(\.id).sorted(by: CliProxyText.precedes),
            removals: kept.values.sorted { CliProxyText.precedes($0.id, $1.id) })
    }

    /// The direct Claude rows without an organization, by the groups that have their account id.
    private static func claudeRows(
        _ rows: [CliProxyRow], groups: [CliProxyGroup], where isIncluded: ([CliProxyGroup]) -> Bool
    ) -> [String] {
        rows.filter { row in
            guard row.kind == .direct, row.identity.provider == .claude, row.identity.workspace == nil,
                  let stableID = CliProxySubject(row: row).stableID else { return false }
            return isIncluded(groups.filter {
                $0.subject.identity.provider == .claude && $0.subject.stableID == stableID
            })
        }.map(\.id)
    }

    /// One group per KEY, and one for each account without a KEY, in no order.
    private static func keyed(_ accounts: [CliProxyServerAccount]) -> [CliProxyGroup] {
        var keyed: [CliProxyKey: [CliProxyServerAccount]] = [:]
        var groups: [CliProxyGroup] = []
        for account in accounts {
            if let key = CliProxyKey(account.identity) {
                keyed[key, default: []].append(account)
            } else {
                groups.append(CliProxyGroup([account]))
            }
        }
        return groups + keyed.values.map(CliProxyGroup.init)
    }

    /// GROUP, in order of the first credential id.
    private static func grouped(_ accounts: [CliProxyServerAccount]) -> [CliProxyGroup] {
        var pending = keyed(accounts.filter { $0.enabled && !$0.unresolved })
        var merged: [CliProxyGroup] = []
        for tier in [CliProxyTier.stableID, .email] {
            let partners = pending.indices.map { index -> Int? in
                let candidates = pending.indices.filter {
                    $0 != index && pending[index].subject.fits(pending[$0].subject, in: tier)
                        && !pending[index].subject.conflicts(with: pending[$0].subject)
                }
                return candidates.count == 1 ? candidates[0] : nil
            }
            var rest: [CliProxyGroup] = []
            for index in pending.indices {
                if let partner = partners[index], partners[partner] == index {
                    if index < partner { merged.append(CliProxyGroup(pending[index].members + pending[partner].members)) }
                } else {
                    rest.append(pending[index])
                }
            }
            pending = rest
        }
        return (merged + pending).sorted { CliProxyText.precedes($0.members[0].id, $1.members[0].id) }
    }
}

// MARK: - Matching

/// Text compared by code points, as the contract and Android do. Swift's own `String` equality
/// also equates different spellings of one character, which would merge two accounts.
struct CliProxyText: Hashable, Sendable {
    let text: String

    init(_ text: String) { self.text = text }

    static func == (left: CliProxyText, right: CliProxyText) -> Bool {
        left.text.utf8.elementsEqual(right.text.utf8)
    }

    func hash(into hasher: inout Hasher) {
        for byte in text.utf8 { hasher.combine(byte) }
    }

    static func precedes(_ left: String, _ right: String) -> Bool {
        left.utf8.lexicographicallyPrecedes(right.utf8)
    }

    /// Without space, tab, LF and CR at both ends. Not `.whitespacesAndNewlines`: that set and
    /// Kotlin's `trim()` disagree on U+001C to U+001F and U+0085, and both apps must read the same
    /// id. By scalars, because CR LF is one Character.
    static func trimmed(_ text: String) -> String {
        func isKept(_ scalar: Unicode.Scalar) -> Bool {
            scalar != " " && scalar != "\t" && scalar != "\n" && scalar != "\r"
        }
        let scalars = text.unicodeScalars
        guard let first = scalars.firstIndex(where: isKept), let last = scalars.lastIndex(where: isKept) else { return "" }
        return String(scalars[first...last])
    }

    /// The address as it is stored: trimmed, and nil when nothing is left.
    static func knownEmail(_ email: String?) -> String? {
        guard let trimmed = email.map(Self.trimmed), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// The address as it is compared.
    static func email(_ email: String?) -> CliProxyText? {
        knownEmail(email).map { CliProxyText($0.lowercased()) }
    }
}

/// An external id taken apart at its first slash.
struct CliProxyExternalID: Sendable {
    let plain: String
    let digest: String?

    init(_ externalID: String) {
        let scalars = externalID.unicodeScalars
        guard let slash = scalars.firstIndex(of: "/") else {
            plain = externalID
            digest = nil
            return
        }
        plain = String(scalars[..<slash])
        digest = String(scalars[scalars.index(after: slash)...])
    }

    /// The digest as far as it says something about the account. A Claude sign-in that names no
    /// organization is stored under its address with the digest of that same address when the plain
    /// address is taken, and that digest names no organization.
    func hint(for provider: ProviderID) -> String? {
        if provider == .claude, plain.unicodeScalars.contains("@"), let address = CliProxyText.email(plain),
           digest == CreditAccount.shortDigest(address.text) { return nil }
        return digest
    }
}

/// KEY. An unknown workspace is part of it, so two keys without one are equal.
enum CliProxyKey: Hashable, Sendable {
    case stable(ProviderID, id: CliProxyText, workspace: CliProxyText?)
    case address(ProviderID, workspace: CliProxyText?, email: CliProxyText)

    init?(_ identity: CliProxyIdentity) {
        let workspace = identity.workspace.map(CliProxyText.init)
        if let stableID = identity.stableID {
            self = .stable(identity.provider, id: CliProxyText(stableID), workspace: workspace)
        } else if let email = CliProxyText.email(identity.email) {
            self = .address(identity.provider, workspace: workspace, email: email)
        } else {
            return nil
        }
    }
}

enum CliProxyTier: Sendable {
    case key, stableID, credential, email
    /// The three extra tiers for unsigned rows, before the others. The digest is first, because two
    /// members of a workspace can have the same masked address, and because a Claude row with an id
    /// and one with an address can name the same organization. `restoredAddress` is the digest of a
    /// Claude row that is stored under its address and so has no id to compare.
    case restoredDigest, restoredAddress, restoredMask

    /// The four MATCH tiers.
    static let match: [CliProxyTier] = [.key, .stableID, .credential, .email]
}

/// A group, row, record or sign-in as the matching sees it, with its comparable values prepared.
struct CliProxySubject: Sendable {
    let id: String
    /// With the address of the external id where that is the row's address.
    let identity: CliProxyIdentity
    let email: CliProxyText?
    let stableID: CliProxyText?
    let workspace: CliProxyText?
    let key: CliProxyKey?
    let credentialIDs: Set<CliProxyText>
    /// The hints of an unsigned row; nil for everything else.
    let hintedDigest: CliProxyText?
    let hintedMask: CliProxyText?
    let project: String?

    init(
        id: String, identity: CliProxyIdentity, credentialIDs: [String],
        hintedDigest: String? = nil, hintedMask: CliProxyText? = nil, project: String? = nil
    ) {
        self.id = id
        self.identity = identity
        email = CliProxyText.email(identity.email)
        stableID = identity.stableID.map(CliProxyText.init)
        workspace = identity.workspace.map(CliProxyText.init)
        key = CliProxyKey(identity)
        self.credentialIDs = Set(credentialIDs.map(CliProxyText.init))
        self.hintedDigest = hintedDigest.map(CliProxyText.init)
        self.hintedMask = hintedMask
        self.project = project
    }

    init(removal: CliProxyRemoval) {
        self.init(id: removal.id, identity: removal.identity, credentialIDs: removal.credentialIDs)
    }

    init(row: CliProxyRow) {
        var identity = row.identity
        guard row.kind != .synced else {
            self.init(id: row.id, identity: identity, credentialIDs: row.credentialIDs, project: row.project)
            return
        }
        let external = CliProxyExternalID(row.externalID)
        if external.plain.unicodeScalars.contains("@") {
            identity = CliProxyIdentity(
                provider: identity.provider,
                email: CliProxyText.knownEmail(identity.email) ?? external.plain,
                // Not from the external id, but a direct row can have it from a synced one.
                stableID: row.kind == .direct ? identity.stableID : nil, workspace: identity.workspace)
        }
        let isUnsigned = row.kind == .unsigned
        self.init(
            id: row.id, identity: identity, credentialIDs: row.credentialIDs,
            hintedDigest: isUnsigned ? external.hint(for: identity.provider) : nil,
            hintedMask: isUnsigned ? row.label.flatMap(Self.mask(label:)) : nil, project: row.project)
    }

    /// The digest that tells accounts with the same plain external id apart, nil when the value
    /// it is made of is unknown or the provider has none.
    var ownDigest: CliProxyText? {
        switch identity.provider {
        case .codex: return email.map { CliProxyText(CreditAccount.shortDigest($0.text)) }
        case .claude: return workspace.map { CliProxyText(CreditAccount.shortDigest($0.text)) }
        case .antigravity, .xai, .kimi, .devin, .meta, .zai, .opencode, .ollama, .minimax, .ccode: return nil
        }
    }

    /// CONFLICT, including the extra conflicts of an unsigned row on either side.
    func conflicts(with other: CliProxySubject) -> Bool {
        if identity.provider != other.identity.provider { return true }
        if Self.differ(stableID, other.stableID) || Self.differ(workspace, other.workspace) { return true }
        if Self.differ(email, other.email), stableID == nil || other.stableID == nil { return true }
        return contradictsHints(of: other) || other.contradictsHints(of: self)
    }

    /// Whether `other` is a candidate in this tier. For the three extra ones it is the unsigned row.
    func fits(_ other: CliProxySubject, in tier: CliProxyTier) -> Bool {
        switch tier {
        case .key: return key != nil && key == other.key
        case .stableID: return stableID != nil && stableID == other.stableID
        case .credential: return !credentialIDs.isDisjoint(with: other.credentialIDs)
        case .email: return email != nil && email == other.email
        case .restoredDigest:
            guard other.hintedDigest != nil, other.hintedDigest == ownDigest else { return false }
            switch identity.provider {
            case .codex: return workspace != nil && workspace == other.workspace
            case .claude: return stableID != nil && stableID == other.stableID
            case .antigravity, .xai, .kimi, .devin, .meta, .zai, .opencode, .ollama, .minimax, .ccode: return false
            }
        case .restoredAddress:
            return identity.provider == .claude && other.stableID == nil && email != nil && email == other.email
                && other.hintedDigest != nil && other.hintedDigest == ownDigest
        case .restoredMask:
            return identity.provider == .codex && workspace != nil && workspace == other.workspace
                && other.hintedMask != nil && other.hintedMask == ownMask
        }
    }

    /// Whether `other` does not conflict and fits in one of `tiers`.
    func matches(_ other: CliProxySubject, in tiers: [CliProxyTier]) -> Bool {
        !conflicts(with: other) && tiers.contains { fits(other, in: $0) }
    }

    /// Whether `other` has the same address or credential file, even where the two conflict.
    func isRelative(_ other: CliProxySubject) -> Bool {
        identity.provider == other.identity.provider && (fits(other, in: .email) || fits(other, in: .credential))
    }

    /// MATCH: for each left entry the index of its partner on the right.
    static func match(_ left: [CliProxySubject], _ right: [CliProxySubject], tiers: [CliProxyTier]) -> [Int?] {
        var partners = [Int?](repeating: nil, count: left.count)
        var taken = [Bool](repeating: false, count: right.count)
        for tier in tiers {
            var suitors = [Int](repeating: 0, count: right.count)
            var pairs: [(left: Int, right: Int)] = []
            for leftIndex in left.indices where partners[leftIndex] == nil {
                var candidates = 0
                var last = 0
                for rightIndex in right.indices where !taken[rightIndex] {
                    guard left[leftIndex].fits(right[rightIndex], in: tier),
                          !left[leftIndex].conflicts(with: right[rightIndex]) else { continue }
                    suitors[rightIndex] += 1
                    candidates += 1
                    last = rightIndex
                }
                if candidates == 1 { pairs.append((leftIndex, last)) }
            }
            for pair in pairs where suitors[pair.right] == 1 {
                partners[pair.left] = pair.right
                taken[pair.right] = true
            }
        }
        return partners
    }

    private static func differ(_ left: CliProxyText?, _ right: CliProxyText?) -> Bool {
        guard let left, let right else { return false }
        return left != right
    }

    private func contradictsHints(of row: CliProxySubject) -> Bool {
        if let hinted = row.hintedDigest, let own = ownDigest, own != hinted { return true }
        return identity.provider == .codex && contradictsMask(of: row)
    }

    /// Whether the label of the unsigned `row` shows another address. A CONFLICT for Codex only;
    /// for every provider such a row is no relative of an unresolved group.
    func contradictsMask(of row: CliProxySubject) -> Bool {
        guard let hinted = row.hintedMask, email != nil else { return false }
        return ownMask != hinted
    }

    /// Whether what is known of this row's address differs from the one the label of the backup
    /// account `backup` shows. Nothing known is no difference.
    func isAnotherAddress(than backup: CliProxySubject) -> Bool {
        guard let wanted = backup.hintedMask else { return false }
        return email == nil ? hintedMask != nil && hintedMask != wanted : ownMask != wanted
    }

    /// Whether this Codex row is the member of the workspace that `backup` names by its digest or
    /// its masked address, and nothing else says that it is another one.
    func isMember(namedBy backup: CliProxySubject) -> Bool {
        guard workspace != nil, workspace == backup.workspace, !isAnotherAddress(than: backup) else { return false }
        let digest = ownDigest ?? hintedDigest
        if Self.differ(digest, backup.hintedDigest) { return false }
        let mask = email == nil ? hintedMask : ownMask
        return (digest != nil && digest == backup.hintedDigest) || (mask != nil && mask == backup.hintedMask)
    }

    /// The masked address. Not `ProviderAccount.maskedEmail`: that one keeps a whole grapheme
    /// cluster and does not trim, while the contract takes the first code point of the trimmed
    /// address.
    private var ownMask: CliProxyText? {
        guard let scalars = CliProxyText.knownEmail(identity.email)?.unicodeScalars, let first = scalars.first,
              let at = scalars.firstIndex(of: "@"), at != scalars.startIndex else { return nil }
        return CliProxyText((String(first) + "***" + String(scalars[at...])).lowercased())
    }

    /// A label of the form `a***@example.test`, as it is compared. `ProviderAccount.masked` keeps a
    /// whole grapheme cluster, which can be several code points, while only the first one counts.
    private static func mask(label: String) -> CliProxyText? {
        let scalars = CliProxyText.trimmed(label).unicodeScalars
        guard let at = scalars.firstIndex(of: "@"), scalars.index(after: at) != scalars.endIndex else { return nil }
        let head = scalars[..<at]
        let shown = head.dropLast(3)
        guard head.suffix(3).elementsEqual("***".unicodeScalars), String(shown).count == 1,
              let first = shown.first else { return nil }
        return CliProxyText((String(first) + "***" + String(scalars[at...])).lowercased())
    }
}

/// The enabled credentials of one account.
private struct CliProxyGroup {
    /// Sorted by id, never empty.
    let members: [CliProxyServerAccount]
    let use: CliProxyServerAccount
    let subject: CliProxySubject

    var credentialIDs: [String] { members.map(\.id) }

    init(_ accounts: [CliProxyServerAccount]) {
        let members = accounts.sorted { CliProxyText.precedes($0.id, $1.id) }
        let use = members.first { !$0.needsSignIn && !$0.unconfirmed } ?? members.first { !$0.needsSignIn } ?? members[0]
        self.members = members
        self.use = use
        subject = CliProxySubject(
            id: members[0].id,
            identity: members.reduce(use.identity) { $0.filled(from: $1.identity) },
            credentialIDs: members.map(\.id),
            project: use.project ?? members.lazy.compactMap(\.project).first)
    }

    func plan(_ result: CliProxyGroupResult, matching match: CliProxySubject?) -> CliProxyGroupPlan {
        var identity = subject.identity
        if result == .synced, let match { identity = identity.filled(from: match.identity) }
        return CliProxyGroupPlan(
            credentialIDs: credentialIDs, useCredentialID: use.id, identity: identity,
            // The used credential needs a sign-in only when every one does.
            needsSignIn: use.needsSignIn, unconfirmed: use.unconfirmed, unresolved: use.unresolved,
            project: subject.project ?? (result == .synced ? match?.project : nil),
            result: result, matchedID: match?.id)
    }
}
