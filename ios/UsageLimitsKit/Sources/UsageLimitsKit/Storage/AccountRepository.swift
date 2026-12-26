import Foundation

/// Connected accounts, their latest usage and a bounded history of measured windows.
/// Each reading and its history are committed in the same atomic file replacement.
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
        // Missing on upgrades. Only new measurements belong in history, not cached windows.
        var samples: [UsageSample]? = nil

        mutating func record(_ result: UsageResult, at time: Date) {
            let previous = snapshot
            let reading = UsageSnapshot(
                accountID: account.id,
                fetchedAt: time,
                status: result.status,
                windows: result.windows,
                resetCredits: result.resetCredits,
                resetCreditCount: result.resetCreditCount,
                applicableResetCreditCount: result.applicableResetCreditCount,
                errorMessage: result.errorMessage,
                // Beside such a sentence the answer says nothing about the sign-in on the server.
                connectionStatus: StoredMessage.comesFromCliProxy(result.errorMessage)
                    ? previous?.connectionStatus ?? .unknown : result.connectionStatus)
            snapshot = reading
            if account.provider == .claude, pendingResetConfirmationAt == nil,
               !reading.confirmedResetWindowIDs(previous: previous).isEmpty {
                pendingResetConfirmationAt = time
            }
            if let rateLimit = result.rateLimit {
                automaticSyncNotBefore = RateLimitCooldown.deadline(from: time, retryAfter: rateLimit.retryAfter)
            } else if !reading.failed {
                automaticSyncNotBefore = nil
            }
            if !reading.failed {
                account = account.withSync(plan: result.plan ?? account.plan, lastSuccessfulSync: time)
            }
            retainHistory(adding: UsageTrends.samples(snapshot: reading), at: time)
        }

        /// Takes over `new`, which has this row's id.
        mutating func resave(_ new: ProviderAccount) {
            let changesSides = account.isCliProxy != new.isCliProxy
            account = AccountRepository.resaved(new, over: account)
            // The last reading was made with the other sign-in, the app's own or the server's.
            if changesSides { snapshot = snapshot?.withoutConnection() }
        }

        mutating func retainHistory(adding new: [UsageSample] = [], at time: Date) {
            guard samples != nil || !new.isEmpty else { return }
            let kept = UsageTrends.retained(samples: (samples ?? []) + new, now: time)
            samples = kept.isEmpty ? nil : kept
        }
    }

    private let fileURL: URL
    private let now: @Sendable () -> Date
    private var records: [String: Stored] = [:]
    private var encodedRows: [String: Data] = [:]
    private(set) var rowEncodings = 0
    private var isLoaded = false
    /// How often the file was replaced. Only the tests read it.
    private(set) var writes = 0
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

    public init(directory: URL, fileName: String = AccountRepository.fileName,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.fileURL = directory.appendingPathComponent(fileName)
        self.now = now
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

    // Every read leaves out the accounts a CLIProxyAPI server disabled or dropped, except
    // `allUsage()`.

    public func accounts() -> [ProviderAccount] {
        ensureLoaded()
        return visible().map(\.account)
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

    /// `checkedUsage()` with the hidden accounts, for whoever changes the register as a whole:
    /// the server's list, a sign-in, a backup.
    func allUsage() throws -> [AccountUsage] {
        try requireLoaded()
        return ordered().map(Self.reading)
    }

    private func orderedUsage() -> [AccountUsage] {
        visible().map(Self.reading)
    }

    private static func reading(_ stored: Stored) -> AccountUsage {
        AccountUsage(
            account: stored.account, snapshot: stored.snapshot, automaticSyncNotBefore: stored.automaticSyncNotBefore)
    }

    private func visible() -> [Stored] {
        ordered().filter { !$0.account.isCliProxyHidden }
    }

    public func history(accountID: String) throws -> [UsageSample] {
        try requireLoaded()
        guard let stored = records[accountID], !stored.account.isCliProxyHidden,
              let samples = stored.samples else { return [] }
        return UsageTrends.retained(samples: samples, now: now())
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
    public func upsert(_ account: ProviderAccount, initialUsage: UsageResult? = nil, at time: Date? = nil) throws {
        try requireLoaded()
        var updated = records
        var stored: Stored
        if let existing = records[account.id] {
            stored = existing
            stored.resave(account)
        } else {
            stored = Stored(account: account.with(instanceID: UUID().uuidString), snapshot: nil, sortOrder: nil)
        }
        // A pasted key has already returned a reading. Commit it with the login, not in a second write.
        if let initialUsage { stored.record(initialUsage, at: time ?? now()) }
        updated[account.id] = stored
        try persist(updated)
    }

    /// `account` as the row that already holds it stores it.
    private static func resaved(_ account: ProviderAccount, over existing: ProviderAccount) -> ProviderAccount {
        let kept = account.with(instanceID: existing.instanceID)
        guard let success = existing.lastSuccessfulSync, success != account.lastSuccessfulSync else { return kept }
        return kept.withSync(plan: account.plan, lastSuccessfulSync: success)
    }

    /// Saves and deletes several accounts in one file replacement, or changes nothing. A saved
    /// account that exists keeps its instance, reading, history and place.
    ///
    /// - Parameter signedIn: saved accounts whose sign-in works by now, so that an earlier reading must
    ///   not ask for a new one any more.
    func merge(
        _ accounts: [ProviderAccount], removing ids: [String] = [], signedIn: Set<String> = []
    ) throws {
        try requireLoaded()
        var updated = records
        var isChanged = false
        for id in ids where updated.removeValue(forKey: id) != nil { isChanged = true }
        for account in accounts {
            var stored = updated[account.id]
                ?? Stored(account: account.with(instanceID: UUID().uuidString), snapshot: nil, sortOrder: nil)
            let previous = stored
            stored.resave(account)
            if signedIn.contains(account.id) { stored.snapshot = stored.snapshot?.withoutNeededSignIn() }
            guard updated[account.id] == nil || stored.account != previous.account
                || stored.snapshot != previous.snapshot else { continue }
            updated[account.id] = stored
            isChanged = true
        }
        if isChanged { try persist(updated) }
    }

    /// Restore metadata and order without replacing locally measured usage or cooldowns.
    func restoreMetadata(_ accounts: [ProviderAccount], replacing original: [ProviderAccount]) throws {
        try requireLoaded()
        let matches = ordered().elementsEqual(original) { stored, expected in
            let live = stored.account
            guard let sync = live.lastSuccessfulSync else { return live == expected }
            return live == expected.withSync(plan: live.plan, lastSuccessfulSync: sync)
        }
        guard matches else { throw AccountStoreError.corrupt }
        var updated: [String: Stored] = [:]
        for (index, account) in accounts.enumerated() {
            guard updated[account.id] == nil else { throw AccountStoreError.corrupt }
            if var stored = records[account.id] {
                // Restore only moves a live account. A refresh may have updated its plan and sync date.
                stored.sortOrder = index
                updated[account.id] = stored
            } else {
                let inserted = account.with(instanceID: account.instanceID ?? UUID().uuidString)
                updated[account.id] = Stored(account: inserted, snapshot: nil, sortOrder: index)
            }
        }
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
        try record(outcome, at: time, accountCreatedAt: accountCreatedAt,
                   accountInstanceID: accountInstanceID, synced: nil)
    }

    /// - Parameter synced: whether the reading came through the CLIProxyAPI server. It is dropped
    ///   when the account has changed sides since, because it says nothing about the other one.
    func record(_ outcome: SyncOutcome, at time: Date, accountCreatedAt: Date?,
                accountInstanceID: String?, synced: Bool?) throws {
        let reading = SyncReading(
            outcome: outcome, time: time, accountCreatedAt: accountCreatedAt, accountInstanceID: accountInstanceID)
        try record([reading], synced: synced)
    }

    /// Records several readings in one file replacement. One that no longer applies is left out;
    /// without any that does, nothing is written.
    func record(_ readings: [SyncReading], synced: Bool?) throws {
        try requireLoaded()
        var updated = records
        var reusable = encodedRows
        var isChanged = false
        for reading in readings where Self.apply(reading, synced: synced, to: &updated) {
            isChanged = true
            reusable[reading.outcome.accountID] = nil
        }
        if isChanged { try persist(updated, reusing: reusable) }
    }

    /// Returns false, with `updated` as it was, when the reading is about no account that is there now.
    private static func apply(_ reading: SyncReading, synced: Bool?, to updated: inout [String: Stored]) -> Bool {
        let time = reading.time
        guard var stored = updated[reading.outcome.accountID],
              synced == nil || stored.account.isCliProxy == synced,
              reading.accountCreatedAt == nil || (stored.account.createdAt == reading.accountCreatedAt
                && stored.account.instanceID == reading.accountInstanceID) else { return false }
        switch reading.outcome {
        case .success(_, let result):
            stored.record(result, at: time)

        case .failure(let accountID, let message), .rateLimited(let accountID, let message, _):
            if case .rateLimited(_, _, let retryAfter) = reading.outcome {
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
                connectionStatus: reading.keepsConnection
                    ? previous?.connectionStatus ?? .unknown
                    : connectionStatus(afterFailure: message, previous: previous?.connectionStatus),
                lastAttemptAt: time)
            stored.retainHistory(at: time)
        }
        updated[reading.outcome.accountID] = stored
        return true
    }

    /// The connection state a failed read leaves. An expired sign-in asks for a new one. A refused
    /// read (HTTP 403) shows the provider accepted the sign-in, so a reconnect an earlier failure
    /// asked for no longer holds: an earlier build stored every 403 as an expired sign-in.
    /// Anything else says nothing about the sign-in and keeps what was known.
    private static func connectionStatus(afterFailure message: String, previous: ConnectionStatus?) -> ConnectionStatus {
        if message == CliProxyMessage.signInRequired.text { return .reconnectRequired }
        if ConnectionStatus.legacy(status: .failed, message: message) == .reconnectRequired { return .reconnectRequired }
        if message == StoredMessage.accessDeniedMessage, previous == .reconnectRequired { return .unknown }
        return previous ?? .unknown
    }

    /// Clears all pending marks in the same atomic register replacement before returning them.
    /// The mark of a hidden account is cleared too, so that its return does not celebrate an old reset.
    public func claimPendingResetConfirmations() throws -> Set<String> {
        try requireLoaded()
        var updated = records
        var claimed = Set<String>()
        var isChanged = false
        for (id, var stored) in records where stored.pendingResetConfirmationAt != nil {
            stored.pendingResetConfirmationAt = nil
            updated[id] = stored
            isChanged = true
            if !stored.account.isCliProxyHidden { claimed.insert(id) }
        }
        if isChanged { try persist(updated) }
        return claimed
    }

    /// Renumber the whole register, leaving a hidden account in its slot even when it was
    /// visible at the start of the drag. Return the previous order in case saving the flag fails.
    @discardableResult
    public func reorder(ids: [String]) throws -> [String] {
        try requireLoaded()
        let before = ordered().map(\.account.id)
        let visible = ids.filter { records[$0]?.account.isCliProxyHidden == false }
        let order = OverviewOrder.manual(visible).applying(to: before, id: \.self)
        var updated = records
        for (index, id) in order.enumerated() {
            updated[id]?.sortOrder = index
        }
        try persist(updated)
        return before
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
    private func persist(_ updated: [String: Stored], reusing rows: [String: Data] = [:]) throws {
        let ordered = updated.values.sorted { Self.sortKey($0) < Self.sortKey($1) }
        // Refresh commits each reply independently. Only that path knows which rows, including
        // their histories, stayed untouched. All other mutations start with an empty cache.
        let encoder = SnapshotJSON.encoder()
        var encoded = rows
        let parts = try ordered.map { row in
            if let bytes = rows[row.account.id] { return bytes }
            let bytes = try encoder.encode(row)
            encoded[row.account.id] = bytes
            rowEncodings += 1
            return bytes
        }
        var data = Data(capacity: parts.reduce(2) { $0 + $1.count + 1 })
        data.append(UInt8(ascii: "["))
        for part in parts {
            if data.count > 1 { data.append(UInt8(ascii: ",")) }
            data.append(part)
        }
        data.append(UInt8(ascii: "]"))
        try data.write(to: fileURL, options: ContainerFile.writingOptions)

        encodedRows = encoded
        records = updated
        writes += 1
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

        guard let stored = try? SnapshotJSON.decoder().decode([Stored].self, from: data) else {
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

/// One outcome with the time it was made and the account it was made for.
struct SyncReading: Sendable {
    let outcome: SyncOutcome
    let time: Date
    /// Nil applies to whatever account has the id now.
    let accountCreatedAt: Date?
    let accountInstanceID: String?
    /// For a failure without a usage request, which says nothing about the sign-in.
    var keepsConnection = false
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
        try? await repository.record(
            outcome, at: time, accountCreatedAt: accountCreatedAt, accountInstanceID: accountInstanceID, synced: false)
    }

    public func automaticSyncNotBefore(accountID: String) async -> TimeInterval? {
        await repository.automaticSyncNotBefore(accountID: accountID)
    }
}

private extension UsageSnapshot {
    /// The same reading, saying nothing about the sign-in it was made with.
    func withoutConnection() -> UsageSnapshot {
        UsageSnapshot(
            accountID: accountID, fetchedAt: fetchedAt, status: status, windows: windows,
            resetCredits: resetCredits, resetCreditCount: resetCreditCount,
            applicableResetCreditCount: applicableResetCreditCount, errorMessage: nil,
            connectionStatus: .unknown, lastAttemptAt: lastAttemptAt)
    }

    /// The same reading after the CLIProxyAPI server signed the account in again. Another failure it
    /// tells of stays.
    func withoutNeededSignIn() -> UsageSnapshot {
        guard connectionStatus == .reconnectRequired else { return self }
        return UsageSnapshot(
            accountID: accountID, fetchedAt: fetchedAt, status: status, windows: windows,
            resetCredits: resetCredits, resetCreditCount: resetCreditCount,
            applicableResetCreditCount: applicableResetCreditCount,
            errorMessage: errorMessage == CliProxyMessage.signInRequired.text ? nil : errorMessage,
            connectionStatus: .unknown, lastAttemptAt: lastAttemptAt)
    }
}

private extension ProviderAccount {
    func withSync(plan: String?, lastSuccessfulSync: Date) -> ProviderAccount {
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
