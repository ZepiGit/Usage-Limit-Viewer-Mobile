import Foundation

/// The accounts the user has connected, and the last usage read for each.
///
/// A JSON file rather than a database, because this holds a handful of records with no queries
/// worth indexing — and because the widget process already reads a file from the same shared
/// container, so there is one storage story rather than two.
///
/// It holds **no token material of any kind**. An account carries a `credentialReference`, which
/// names an entry in the keychain; the tokens themselves never enter this file. That separation
/// is the structural reason the cache can be written into a container the widget can read.
public actor AccountRepository {

    /// The last usage read for one account, or nothing if it has never synced.
    private struct Stored: Codable, Sendable {
        var account: ProviderAccount
        var snapshot: UsageSnapshot?

        /// Where the user dragged this account, or nil if they never have.
        ///
        /// Stored beside the account rather than on it, because it is a fact about this list
        /// and not about the account: the widget decodes `ProviderAccount` and has no business
        /// being handed a field it cannot act on. Nil rather than 0 so an account added after a
        /// reorder joins the end of the list instead of tying for the front.
        var sortOrder: Int?

        var automaticSyncNotBefore: TimeInterval? = nil
        var pendingResetConfirmationAt: Date? = nil
    }

    private let fileURL: URL
    private var records: [String: Stored] = [:]
    private var isLoaded = false
    /// Set while the file exists and could not be read or decoded. Cleared by a successful load.
    private var lastLoadFailure: AccountStoreError?

    /// Deliberately does no I/O.
    ///
    /// This actor is built during app launch, and an actor's initialiser is nonisolated: it runs
    /// inline on whichever thread constructed it, which here is the main thread before the first
    /// frame. Reading and decoding a file there is a stall the user watches. The read happens on
    /// this actor's own executor instead, at the first call that needs it.
    /// The file this repository writes, named once so a caller that needs to ask whether it
    /// exists — the install check does — cannot spell it differently.
    public static let fileName = "accounts.json"

    public init(directory: URL, fileName: String = AccountRepository.fileName) {
        self.fileURL = directory.appendingPathComponent(fileName)
    }

    /// Load the account register once successfully; retry unreadable or corrupt files.
    /// Only a missing file is an empty register. A failed read must block writes, since
    /// overwriting an unread register can strand the credentials its accounts reference.
    private func ensureLoaded() {
        guard !isLoaded else { return }
        switch Self.load(from: fileURL) {
        case .empty:
            records = [:]
            isLoaded = true
            lastLoadFailure = nil
        case .loaded(let stored):
            records = stored
            isLoaded = true
            lastLoadFailure = nil
        case .unreadable(let reason):
            lastLoadFailure = reason
        }
    }

    /// Refuses a mutation while the existing register is unaccounted for.
    ///
    /// Writing persists the whole file, so a write on top of a failed read replaces a register
    /// that may hold several accounts with whatever this one call knows about. Throwing keeps
    /// the file intact and surfaces the storage fault, which is recoverable; the overwrite is
    /// not.
    private func requireLoaded() throws {
        ensureLoaded()
        if let reason = lastLoadFailure { throw reason }
    }

    // MARK: - Reading

    public func accounts() -> [ProviderAccount] {
        ensureLoaded()
        return ordered().map(\.account)
    }

    public func usage() -> [AccountUsage] {
        ensureLoaded()
        return orderedUsage()
    }

    /// `usage()` for a caller that must tell a register it could not read from an empty one.
    ///
    /// `usage()` answers both with an empty list, which suits a caller that draws whatever is
    /// there. A screen that concludes "this account is gone" from that list needs the
    /// difference. A missing file is an empty register and does not throw; the read is tried
    /// again on every call until it succeeds.
    public func checkedUsage() throws -> [AccountUsage] {
        try requireLoaded()
        return orderedUsage()
    }

    private func orderedUsage() -> [AccountUsage] {
        ordered().map { AccountUsage(account: $0.account, snapshot: $0.snapshot) }
    }

    func automaticSyncNotBefore(accountID: String) -> TimeInterval? {
        ensureLoaded()
        return records[accountID]?.automaticSyncNotBefore
    }

    /// The user's own order where they have one, oldest first everywhere else.
    ///
    /// Accounts never dragged sort after every dragged one and keep their age order, so adding
    /// an account to a hand-arranged list appends it rather than dropping it into the middle.
    /// The id is the final tiebreak so the list a user sees cannot reshuffle because a
    /// dictionary rehashed.
    private func ordered() -> [Stored] {
        records.values.sorted { Self.sortKey($0) < Self.sortKey($1) }
    }

    private static func sortKey(_ stored: Stored) -> (Int, Date, String) {
        (stored.sortOrder ?? Int.max, stored.account.createdAt, stored.account.id)
    }

    // MARK: - Writing

    /// Inserts a new account or re-saves an existing one, decided here against the loaded
    /// register, never by an earlier read that could have returned empty.
    ///
    /// An insertion gets a fresh `instanceID`; a re-save keeps the stored one (a row from
    /// before instances existed keeps none). A pin names that instance, so a pin left behind
    /// for an earlier instance of the same account cannot select the new one.
    public func upsert(_ account: ProviderAccount) throws {
        try requireLoaded()
        // The snapshot is kept across an account being re-saved. Re-authenticating an account
        // updates its tokens, not its quota, and blanking the numbers would make a successful
        // sign-in look like a regression.
        var updated = records
        let instanceID: String?
        if let existing = records[account.id] {
            instanceID = existing.account.instanceID
        } else {
            instanceID = UUID().uuidString
        }
        // The snapshot AND the place in the list survive a re-save: re-authenticating an
        // account changes its tokens, not where the user put it.
        updated[account.id] = Stored(
            account: account.with(instanceID: instanceID),
            snapshot: records[account.id]?.snapshot,
            sortOrder: records[account.id]?.sortOrder,
            automaticSyncNotBefore: records[account.id]?.automaticSyncNotBefore,
            pendingResetConfirmationAt: records[account.id]?.pendingResetConfirmationAt)
        try persist(updated)
    }

    public func remove(id: String) throws {
        try requireLoaded()
        var updated = records
        updated[id] = nil
        try persist(updated)
    }

    /// Records the result of one sync.
    ///
    /// A failure keeps the previous windows and marks the snapshot failed, rather than replacing
    /// them with nothing. Showing yesterday's numbers with a staleness marker is far more useful
    /// than blanking a card because one refresh did not come back — and the caller can tell the
    /// two apart, which it could not if the windows were simply gone.
    public func record(_ outcome: SyncOutcome, at time: Date, accountCreatedAt: Date? = nil,
                       accountInstanceID: String? = nil) throws {
        try requireLoaded()
        var updated = records
        switch outcome {
        case .success(let accountID, let result):
            guard var stored = updated[accountID],
                  accountCreatedAt == nil || (stored.account.createdAt == accountCreatedAt
                    && stored.account.instanceID == accountInstanceID) else { return }
            let previous = stored.snapshot
            stored.snapshot = UsageSnapshot(
                accountID: accountID,
                fetchedAt: time,
                status: result.status,
                windows: result.windows,
                resetCredits: result.resetCredits,
                resetCreditCount: result.resetCreditCount,
                // Carried through rather than dropped. The client goes to the trouble of reading
                // this off the one source that reports it; losing it here would leave the redeem
                // control gated on the held count, which is the exact bug that reading it was
                // meant to fix.
                applicableResetCreditCount: result.applicableResetCreditCount,
                errorMessage: result.errorMessage,
                connectionStatus: result.connectionStatus)
            if stored.account.provider == .claude, stored.pendingResetConfirmationAt == nil,
               let snapshot = stored.snapshot,
               !snapshot.confirmedResetWindowIDs(previous: previous).isEmpty {
                stored.pendingResetConfirmationAt = time
            }
            if let rateLimit = result.rateLimit {
                stored.automaticSyncNotBefore = RateLimitCooldown.deadline(from: time, retryAfter: rateLimit.retryAfter)
            } else if result.status != .failed {
                stored.automaticSyncNotBefore = nil
            }
            if let plan = result.plan, plan != stored.account.plan {
                stored.account = stored.account.withPlan(plan)
            }
            updated[accountID] = stored

        case .failure(let accountID, let message), .rateLimited(let accountID, let message, _):
            guard var stored = updated[accountID],
                  accountCreatedAt == nil || (stored.account.createdAt == accountCreatedAt
                    && stored.account.instanceID == accountInstanceID) else { return }
            if case .rateLimited(_, _, let retryAfter) = outcome {
                stored.automaticSyncNotBefore = RateLimitCooldown.deadline(from: time, retryAfter: retryAfter)
            }
            let previous = stored.snapshot
            stored.snapshot = UsageSnapshot(
                accountID: accountID,
                // The original fetch time is kept: the data is exactly as old as it was, and the
                // failure is carried separately. Stamping it with now would make stale numbers
                // look freshly confirmed.
                fetchedAt: previous?.fetchedAt ?? time,
                status: .failed,
                windows: previous?.windows ?? [],
                resetCredits: previous?.resetCredits ?? [],
                resetCreditCount: previous?.resetCreditCount,
                applicableResetCreditCount: previous?.applicableResetCreditCount,
                errorMessage: message,
                connectionStatus: Self.connectionStatus(afterFailure: message, previous: previous?.connectionStatus),
                lastAttemptAt: time)
            updated[accountID] = stored
        }

        try persist(updated)
    }

    /// The connection state a failed read leaves. An expired sign-in asks for a new one. A refused
    /// read (HTTP 403) shows the provider accepted the sign-in, so a reconnect an earlier failure
    /// asked for no longer holds: an earlier build stored every 403 as an expired sign-in.
    /// Anything else says nothing about the sign-in and keeps what was known.
    private static func connectionStatus(afterFailure message: String, previous: ConnectionStatus?) -> ConnectionStatus {
        if ConnectionStatus.legacy(status: .failed, message: message) == .reconnectRequired { return .reconnectRequired }
        if message == StoredMessage.accessDeniedMessage, previous == .reconnectRequired { return .unknown }
        return previous ?? .unknown
    }

    /// Clears all pending marks in the same atomic register replacement before returning them.
    public func claimPendingResetConfirmations() throws -> Set<String> {
        try requireLoaded()
        var updated = records
        var claimed = Set<String>()
        for (id, var stored) in records where stored.pendingResetConfirmationAt != nil {
            stored.pendingResetConfirmationAt = nil
            updated[id] = stored
            claimed.insert(id)
        }
        if !claimed.isEmpty { try persist(updated) }
        return claimed
    }

    /// Writes the order the user dragged the accounts into.
    ///
    /// The whole list is renumbered rather than two entries swapped, because a partial write
    /// leaves an order that is neither the old one nor the new one — and the list is short
    /// enough that renumbering it costs nothing.
    ///
    /// Ids this caller does not know about are left alone: an account added on another screen
    /// while the overview was open keeps whatever place it had rather than being renumbered to
    /// the front. Same rule as the Android repository.
    public func reorder(ids: [String]) throws {
        try requireLoaded()
        var updated = records
        for (index, id) in ids.enumerated() {
            guard var stored = updated[id] else { continue }
            stored.sortOrder = index
            updated[id] = stored
        }
        try persist(updated)
    }

    // MARK: - Persistence

    /// Writes a candidate state, and only then makes it the state readers see.
    ///
    /// Mutating `records` first and writing afterwards meant a failed write left the change
    /// live in memory: the UI showed an account as removed, or a snapshot as updated, while
    /// the file on disk still said otherwise — and the next launch reverted it. Atomic file
    /// replacement protects the FILE from a half-write; it does nothing for the actor's own
    /// dictionary. Committing last is what keeps the two agreeing.
    ///
    /// There is deliberately no suspension point between the write and the commit, so no other
    /// call on this actor can observe the interval between them.
    private func persist(_ updated: [String: Stored]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]

        let ordered = updated.values.sorted { Self.sortKey($0) < Self.sortKey($1) }

        // Atomic, because the widget process can be reading the same container while this
        // writes. A half-written file decodes to nothing, and a list that empties itself
        // occasionally is worse than one that lags.
        try encoder
            .encode(ordered)
            .write(to: fileURL, options: ContainerFile.writingOptions)

        records = updated
    }

    /// What a read attempt found.
    private enum Loaded {
        /// No file. A first launch, or a container that has never been written.
        case empty
        case loaded([String: Stored])
        /// The file is there and this process could not turn it into records.
        case unreadable(AccountStoreError)
    }

    private static func load(from url: URL) -> Loaded {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            // `fileExists` answers even when the contents cannot be opened, so a protected or
            // briefly unavailable file is not mistaken for one that was never written.
            return FileManager.default.fileExists(atPath: url.path)
                ? .unreadable(.unreadable)
                : .empty
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let stored = try? decoder.decode([Stored].self, from: data) else {
            // Deliberately NOT empty. Undecodable content is a register this build cannot
            // read, not an absence of accounts, and the difference decides whether the next
            // write preserves it or destroys it.
            return .unreadable(.corrupt)
        }
        // A duplicate id would silently drop an account through `uniqueKeysWithValues`, and
        // uniquing keeps the later record rather than trapping.
        return .loaded(Dictionary(stored.map { ($0.account.id, $0) }, uniquingKeysWith: { _, later in later }))
    }
}

/// Why the account register could not be used.
public enum AccountStoreError: Error, Equatable, Sendable {
    /// The file is present and could not be opened — data protection, or a transient I/O fault.
    case unreadable
    /// The file was read and could not be decoded.
    case corrupt
}

/// Adapts the repository to the sync engine's sink.
///
/// Separate from the repository so the engine depends on the narrow protocol rather than on a
/// storage type, and so a failure to persist an outcome can be swallowed here — the sink is
/// best-effort by contract, and one unwritable file must not fail the account it belongs to.
public struct RepositorySink: SyncSink {
    private let repository: AccountRepository

    public init(repository: AccountRepository) {
        self.repository = repository
    }

    public func record(_ outcome: SyncOutcome, at time: Date, accountCreatedAt: Date, accountInstanceID: String?) async {
        try? await repository.record(outcome, at: time, accountCreatedAt: accountCreatedAt, accountInstanceID: accountInstanceID)
    }

    public func automaticSyncNotBefore(accountID: String) async -> TimeInterval? {
        await repository.automaticSyncNotBefore(accountID: accountID)
    }
}

private extension ProviderAccount {
    /// The provider's own name for the plan, once a sync has reported one.
    func withPlan(_ plan: String) -> ProviderAccount {
        ProviderAccount(
            id: id,
            provider: provider,
            externalAccountID: externalAccountID,
            email: email,
            displayName: displayName,
            plan: plan,
            credentialReference: credentialReference,
            createdAt: createdAt,
            lastSuccessfulSync: lastSuccessfulSync,
            attributes: attributes,
            instanceID: instanceID)
    }
}
