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

/// Where a usage account of a backup goes.
enum CliProxyRestoreTarget: Sendable, Equatable {
    /// The id of a stored row, which stays as it is.
    case row(String)
    /// A new unsigned row.
    case new
    /// Another member of the same Codex workspace holds the external id, so there is no place.
    case leftOut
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

    /// For each usage account of one backup where it goes. No row is given to two accounts.
    static func restoreTargets(_ backups: [CliProxyBackupAccount], rows: [CliProxyRow]) -> [CliProxyRestoreTarget] {
        let subjects = backups.map { account in
            CliProxySubject(row: CliProxyRow(
                id: account.externalID, kind: .unsigned, externalID: account.externalID, label: account.label,
                identity: CliProxyIdentity(provider: account.provider, externalID: account.externalID),
                credentialIDs: [], hidden: false))
        }
        var free = rows
        var targets = [CliProxyRestoreTarget?](repeating: nil, count: backups.count)
        func place(_ index: Int, in row: CliProxyRow?) {
            guard let row else { return }
            targets[index] = .row(row.id)
            free.removeAll { CliProxyText($0.id) == CliProxyText(row.id) }
        }
        /// The free rows without those of a member another account of the backup names. Two members of
        /// a workspace can have the same masked address, so the label alone would mix them up.
        func candidates(_ index: Int) -> [CliProxyRow] {
            guard backups[index].provider == .codex, subjects[index].hintedDigest == nil else { return free }
            return free.filter { row in
                let known = member(row)
                guard let digest = known.ownDigest ?? known.hintedDigest else { return true }
                let named = CliProxyText(backups[index].externalID + "/" + digest.text)
                return !backups.contains { $0.provider == .codex && CliProxyText($0.externalID) == named }
            }
        }
        // For all of them first: a row with the same id must not go to an account that only fits.
        for index in backups.indices {
            place(index, in: holder(of: backups[index], subjects[index], rows: candidates(index)))
        }
        // The more an external id says, the earlier it is: one that names an organization or a member,
        // then an id, then only an address. Otherwise the vaguer one could take the row of the other.
        // Only Codex and Claude have a digest that says something.
        func rank(_ index: Int) -> Int {
            if [.codex, .claude].contains(backups[index].provider), subjects[index].hintedDigest != nil { return 0 }
            return isAddress(backups[index].externalID) ? 2 : 1
        }
        let open = backups.indices.filter { targets[$0] == nil }
        for index in (0...2).flatMap({ wanted in open.filter { rank($0) == wanted } }) {
            place(index, in: relative(of: subjects[index], rows: candidates(index)))
            if targets[index] == nil {
                // Every row counts here, also one that another account got.
                targets[index] = rows.contains { holds($0, backups[index]) } ? .leftOut : .new
            }
        }
        return targets.map { $0 ?? .new }
    }

    /// Whether a direct or unsigned row has the external id of `account`.
    private static func holds(_ row: CliProxyRow, _ account: CliProxyBackupAccount) -> Bool {
        row.kind != .synced && row.identity.provider == account.provider
            && CliProxyText(row.externalID) == CliProxyText(account.externalID)
    }

    private static func holder(
        of account: CliProxyBackupAccount, _ backup: CliProxySubject, rows: [CliProxyRow]
    ) -> CliProxyRow? {
        rows.first { row in
            guard holds(row, account) else { return false }
            // Members of one Codex workspace share its id. A digest, a user id or an address
            // already names the member, whatever an old label says.
            let isShared = account.provider == .codex && backup.hintedDigest == nil
                && row.identity.workspace.map(CliProxyText.init) == CliProxyText(account.externalID)
            return !(isShared && member(row).isAnotherAddress(than: backup))
        }
    }

    /// The row that is the account of `backup` although its external id is another one.
    private static func relative(of backup: CliProxySubject, rows: [CliProxyRow]) -> CliProxyRow? {
        let rows = rows.filter { $0.identity.provider == backup.identity.provider }
        let stored = rows.filter { $0.kind != .synced }
        if backup.identity.provider == .codex {
            if let row = only(stored.filter { member($0).isMember(namedBy: backup) }) { return row }
        } else if CliProxyAccounts.providers.contains(backup.identity.provider) {
            // Another phone can have stored the account under its address, or this one can. Not for
            // other providers: their sign-in compares whole external ids only.
            let renamed = stored.filter {
                (backup.email != nil || isAddress($0.externalID)) && !hasAnotherDigest($0, than: backup)
            }
            if let match = CliProxySubject.match(
                [backup], renamed.map(CliProxySubject.init(row:)), tiers: [.stableID, .email])[0] {
                return renamed[match]
            }
        }
        let tiers: [CliProxyTier] = [.stableID, .email, .restoredDigest, .restoredAddress, .restoredMask]
        return only(rows.filter { row in
            guard row.kind == .synced else { return false }
            let synced = CliProxySubject(row: row)
            return !synced.conflicts(with: backup) && tiers.contains { synced.fits(backup, in: $0) }
        })
    }

    /// Whether the external ids name two organizations, where the row itself does not know its own.
    private static func hasAnotherDigest(_ row: CliProxyRow, than backup: CliProxySubject) -> Bool {
        guard row.identity.workspace == nil, let wanted = backup.hintedDigest,
              let digest = CliProxyExternalID(row.externalID).hint(for: row.identity.provider) else { return false }
        return CliProxyText(digest) != wanted
    }

    /// A stored row with what its label and its digest say, also when it has a sign-in: without an
    /// address of its own nothing else tells the members of a workspace apart.
    private static func member(_ row: CliProxyRow) -> CliProxySubject {
        CliProxySubject(row: CliProxyRow(
            id: row.id, kind: .unsigned, externalID: row.externalID, label: row.label, identity: row.identity,
            credentialIDs: [], hidden: row.hidden))
    }

    /// The first step that finds exactly one row decides.
    private static func find(_ signIn: CliProxySubject, externalID: String, rows: [CliProxyRow]) -> CliProxyRow? {
        let synced = rows.filter { $0.kind == .synced }
        let syncedSubjects = synced.map(CliProxySubject.init(row:))
        var tiers = CliProxyTier.match
        /// DOUBT, for a stored row that only the address found. Any other account with this address that
        /// is not the same one could have signed in as well, and then the address decides nothing.
        func isInDoubt(_ row: CliProxyRow) -> Bool {
            guard signIn.identity.provider != .codex, row.kind != .synced else { return false }
            let subject = CliProxySubject(row: row)
            guard rows.contains(where: {
                let other = CliProxySubject(row: $0)
                return other.id != subject.id && signIn.matches(other, in: [.email]) && other.conflicts(with: subject)
            }) else { return false }
            tiers = [.key, .stableID, .credential]
            return true
        }

        func rowByKey(_ kind: CliProxyRowKind, alsoUnderID: Bool = false) -> CliProxyRow? {
            guard let row = only(rows.filter {
                $0.kind == kind && signIn.key != nil && signIn.key == key(of: $0, for: signIn, alsoUnderID: alsoUnderID)
            }), signIn.stableID != nil || !isInDoubt(row) else { return nil }
            return row
        }
        if let row = rowByKey(.direct) { return row }
        // Only now, or two direct rows of one account would both fit and the sign-in would add a third.
        if signIn.identity.provider != .codex, signIn.stableID == nil, signIn.workspace != nil,
           let row = rowByKey(.direct, alsoUnderID: true) { return row }
        if let row = rowByKey(.unsigned) { return row }
        if let row = rowByKey(.synced) { return row }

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
        }), signIn.stableID != nil || !isInDoubt(row) { return row }

        if signIn.identity.provider != .codex {
            // The provider does not always name the id, and then the address is the external id. So
            // one account can have been stored under the other of the two.
            let renamed = stored.filter { isAddress(externalID) || isAddress($0.externalID) }
            let subjects = renamed.map(CliProxySubject.init(row:))
            if let match = CliProxySubject.match([signIn], subjects, tiers: [.stableID])[0] { return renamed[match] }
            // The id says more than an address, so an unsigned row leaves the sign-in to the synced one
            // the last step finds.
            let idIsSynced = CliProxySubject.match([signIn], syncedSubjects, tiers: [.stableID])[0] != nil
            func rowByAddress(_ tier: CliProxyTier) -> CliProxyRow? {
                guard let match = CliProxySubject.match([signIn], subjects, tiers: [tier])[0] else { return nil }
                return idIsSynced && renamed[match].kind == .unsigned ? nil : renamed[match]
            }
            if let row = rowByAddress(.restoredAddress) { return row }
            if let row = rowByAddress(.email), !isInDoubt(row) { return row }
        }

        let partner = CliProxySubject.match([signIn], syncedSubjects, tiers: tiers)[0]
        return partner.map { synced[$0] }
    }

    /// The KEY of `row` as `signIn` can know it. A direct row can have an id that a sign-in without
    /// one cannot name. It is left out for a row stored under its address, and with `alsoUnderID` for
    /// any. For the latter the sign-in must know its workspace, because the address can belong to
    /// several.
    private static func key(of row: CliProxyRow, for signIn: CliProxySubject, alsoUnderID: Bool) -> CliProxyKey? {
        let subject = CliProxySubject(row: row)
        guard signIn.stableID == nil, row.kind == .direct,
              alsoUnderID || isAddress(row.externalID) else { return subject.key }
        return CliProxyKey(CliProxyIdentity(
            provider: subject.identity.provider, email: subject.identity.email, stableID: nil,
            workspace: subject.identity.workspace))
    }

    private static func isAddress(_ externalID: String) -> Bool {
        CliProxyExternalID(externalID).plain.unicodeScalars.contains("@")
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
