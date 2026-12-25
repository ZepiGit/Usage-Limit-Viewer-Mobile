import Foundation

/// Where a direct sign-in is stored.
struct CliProxySignInPlacement: Sendable {
    /// The row that becomes or stays direct and is shown; nil for a new one.
    let rowID: String?
    let externalID: String
    /// The values of the row afterwards.
    let identity: CliProxyIdentity
    /// Unsigned rows that are the same account. They are deleted; their pins, mutes and layouts
    /// point to `rowID` afterwards.
    let deletedRowIDs: [String]
}

/// A usage account as a backup names it.
struct CliProxyBackupAccount: Sendable {
    let provider: ProviderID
    let externalID: String
    let label: String?
}

/// SIGN-IN and RESTORE of `shared/test-vectors/cliproxy-accounts.json`.
enum CliProxySignIn {

    /// Which row a direct sign-in belongs to and the external id it is stored under. `externalID`
    /// is the plain id the provider gives. Nil means that no free external id can be formed: the
    /// sign-in fails and changes nothing.
    static func place(_ signIn: CliProxyIdentity, externalID: String, rows: [CliProxyRow]) -> CliProxySignInPlacement? {
        let subject = CliProxySubject(id: externalID, identity: signIn, credentialIDs: [])
        let rows = rows.filter { $0.identity.provider == signIn.provider }
        let found = find(subject, externalID: externalID, rows: rows)
        let identity = signIn.filled(from: found.map(inheritance) ?? signIn)

        if let found, found.kind != .synced {
            return CliProxySignInPlacement(
                rowID: found.id, externalID: found.externalID, identity: identity, deletedRowIDs: [])
        }

        let digest = subject.ownDigest?.text ?? subject.email.map { CreditAccount.shortDigest($0.text) }
        let otherID = digest.map { externalID + "/" + $0 }
        func holders(_ candidate: String) -> [CliProxyRow] {
            rows.filter { CliProxyText($0.externalID) == CliProxyText(candidate) }
        }
        if let found, let otherID {
            let duplicates = holders(otherID).filter { $0.kind == .unsigned }
            if !duplicates.isEmpty {
                return CliProxySignInPlacement(
                    rowID: found.id, externalID: otherID, identity: identity, deletedRowIDs: duplicates.map(\.id))
            }
        }
        // A found row is synced here, and its `cliproxy:` id never equals either of the two.
        guard let free = [externalID, otherID].compactMap({ $0 }).first(where: { holders($0).isEmpty }) else { return nil }
        return CliProxySignInPlacement(rowID: found?.id, externalID: free, identity: identity, deletedRowIDs: [])
    }

    /// What a sign-in takes over from the row it is stored in. A synced Claude row can be another
    /// organization of the same address, and the direct sign-in decides from then on, so its
    /// organization stays unknown until the app has read it.
    private static func inheritance(_ row: CliProxyRow) -> CliProxyIdentity {
        let known = CliProxySubject(row: row).identity
        guard row.kind == .synced, known.provider == .claude else { return known }
        return CliProxyIdentity(provider: .claude, email: known.email, stableID: known.stableID, workspace: nil)
    }

    /// For each usage account of one backup the row it belongs to, or nil for a new unsigned row.
    /// No row is given to two accounts.
    static func restoreTargets(_ backups: [CliProxyBackupAccount], rows: [CliProxyRow]) -> [String?] {
        var free = rows
        var targets = [String?](repeating: nil, count: backups.count)
        func place(_ index: Int) {
            guard let id = restoreTarget(backups[index], rows: free) else { return }
            targets[index] = id
            free.removeAll { CliProxyText($0.id) == CliProxyText(id) }
        }
        // An account with a digest says which organization or member it is, so one without must
        // not take its row first.
        let withDigest = backups.map { CliProxyExternalID($0.externalID).digest != nil }
        for index in backups.indices where withDigest[index] { place(index) }
        for index in backups.indices where !withDigest[index] { place(index) }
        return targets
    }

    private static func restoreTarget(_ account: CliProxyBackupAccount, rows: [CliProxyRow]) -> String? {
        let externalID = account.externalID
        let rows = rows.filter { $0.identity.provider == account.provider }
        if let same = rows.first(where: {
            $0.kind != .synced && CliProxyText($0.externalID) == CliProxyText(externalID)
        }) {
            return same.id
        }
        let backup = CliProxySubject(row: CliProxyRow(
            id: externalID, kind: .unsigned, externalID: externalID, label: account.label,
            identity: CliProxyIdentity(provider: account.provider, externalID: externalID), credentialIDs: [], hidden: false))
        let tiers: [CliProxyTier] = [.stableID, .email, .restoredHint]
        return only(rows.filter { row in
            guard row.kind == .synced else { return false }
            let synced = CliProxySubject(row: row)
            return !synced.conflicts(with: backup) && tiers.contains { synced.fits(backup, in: $0) }
        })?.id
    }

    /// The first step that finds exactly one row decides.
    private static func find(_ signIn: CliProxySubject, externalID: String, rows: [CliProxyRow]) -> CliProxyRow? {
        for kind in [CliProxyRowKind.direct, .unsigned, .synced] {
            if let row = only(rows.filter {
                $0.kind == kind && signIn.fits(CliProxySubject(row: $0), in: .key)
            }) { return row }
        }

        let stored = rows.filter { $0.kind != .synced }
        if let digest = signIn.ownDigest {
            let discriminated = CliProxyText(externalID + "/" + digest.text)
            if let row = only(stored.filter { CliProxyText($0.externalID) == discriminated }) { return row }
        }

        let plain = CliProxyText(externalID)
        if let row = only(stored.filter { row in
            guard CliProxyText(row.externalID) == plain else { return false }
            let subject = CliProxySubject(row: row)
            // Without an address nothing says which member of the workspace signed in.
            if signIn.identity.provider == .codex, signIn.email == nil,
               subject.email != nil || subject.hintedMask != nil || subject.hintedDigest != nil { return false }
            return !signIn.conflicts(with: subject)
        }) { return row }

        let synced = rows.filter { $0.kind == .synced }
        let partner = CliProxySubject.match(
            [signIn], synced.map(CliProxySubject.init(row:)), tiers: CliProxyTier.match)[0]
        return partner.map { synced[$0] }
    }

    private static func only(_ rows: [CliProxyRow]) -> CliProxyRow? {
        rows.count == 1 ? rows[0] : nil
    }
}

extension PinnedAccounts {
    /// PINS of `shared/test-vectors/cliproxy-accounts.json`: the list to store, or nil when the
    /// pin is refused and the stored list stays as it is. All values are pin keys
    /// (`ProviderAccount.pinKey`); `pin` nil only drops the pins of accounts that are gone.
    public static func storing(
        pin: String?, in stored: [String], visible: [String], hidden: [String]
    ) -> [String]? {
        let visible = Set(visible.map(CliProxyText.init))
        let existing = visible.union(hidden.map(CliProxyText.init))
        func withoutGone() -> [String] { stored.filter { existing.contains(CliProxyText($0)) } }

        guard let pin else { return withoutGone() }
        let wanted = CliProxyText(pin)
        guard visible.contains(wanted) else { return nil }
        if stored.contains(where: { CliProxyText($0) == wanted }) { return stored }
        guard stored.filter({ visible.contains(CliProxyText($0)) }).count < limit else { return nil }
        return withoutGone() + [pin]
    }
}
