import Foundation

/// Keeps the accounts in the app in step with one CLIProxyAPI server.
///
/// Two locks. `passes` lets one pass or test at a time talk to the server, so there is never more
/// than one list request under way. `changes` makes every change to the stored server and its
/// accounts one step; whoever holds it compares the generation first.
actor CliProxySync: CliProxyService {
    nonisolated let store: CliProxyStateStore
    nonisolated let changes = CliProxyChanges()
    /// Set by the container, which publishes the widgets.
    nonisolated let owner = CliProxyOwner()

    private let repository: AccountRepository
    private let credentials: any CredentialStore
    private let settingsStore: SettingsStore
    private let ledger: NotificationLedger
    private let engine: SyncEngine
    /// For the one read a direct Claude account may need. It never reaches the server.
    private let directHTTP: UsageHTTPClient
    private let transport: @Sendable () -> any HTTPTransport
    private let now: @Sendable () -> Date

    private let passes = CliProxySlots(1)
    private var cancelRunning: (@Sendable () -> Void)?
    private var hasCheckedForOrphanedKey = false

    init(
        store: CliProxyStateStore, repository: AccountRepository, credentials: any CredentialStore,
        settingsStore: SettingsStore, ledger: NotificationLedger, engine: SyncEngine,
        directHTTP: UsageHTTPClient, transport: @Sendable @escaping () -> any HTTPTransport,
        now: @Sendable @escaping () -> Date
    ) {
        self.store = store
        self.repository = repository
        self.credentials = credentials
        self.settingsStore = settingsStore
        self.ledger = ledger
        self.engine = engine
        self.directHTTP = directHTTP
        self.transport = transport
        self.now = now
    }

    // MARK: - What Settings shows

    func state() async -> CliProxyState {
        await dropOrphanedKey()
        // Between the two writes of a new server, its key would look like a lost one.
        await changes.acquire()
        defer { changes.release() }
        guard let server = try? await store.document() else { return CliProxyState() }
        let accounts = (try? await self.accounts()) ?? []
        let direct = Set(server.directRowIDs)
        let needsSignIn = Set(server.needsSignInRowIDs)

        var rows: [(entry: CliProxyAccountEntry, identity: CliProxyIdentity)] = accounts.compactMap { account in
            let status: CliProxyAccountEntry.Status
            if account.isCliProxy {
                status = account.isCliProxyHidden ? .hidden : needsSignIn.contains(account.id) ? .needsSignIn : .synced
            } else if direct.contains(account.id) {
                status = .direct
            } else {
                return nil
            }
            return (
                entry: CliProxyAccountEntry(
                    id: account.id, provider: account.provider, maskedEmail: account.maskedEmail, status: status),
                identity: CliProxyRow(account, hasSignIn: true).identity)
        }
        rows += server.removed.map {
            (entry: CliProxyAccountEntry(
                id: $0.id, provider: $0.identity.provider, maskedEmail: ProviderAccount.masked($0.identity.email),
                status: .removed), identity: $0.identity)
        }
        let held = !(await store.maySend(generation: server.generation, trigger: .automatic))
        return CliProxyState(
            address: server.address, outcome: server.outcome, checkedAt: server.checkedAt, held: held,
            keyUnavailable: await isKeyLost(address: server.address),
            accounts: CliProxyAccountEntry.distinguished(rows),
            unsupported: server.unsupported.map { CliProxyUnsupportedType(type: $0.type, count: $0.count) })
    }

    private func accounts() async throws -> [ProviderAccount] {
        try await repository.allUsage().map(\.account)
    }

    /// The stored key, or nil when there is none for `address`.
    private static func storedKey(_ credentials: any CredentialStore, address: String) async throws -> String? {
        guard let stored = try await credentials.load(reference: CliProxyReference.key),
              stored.providerData[keyAddress] == address else { return nil }
        return stored.accessToken
    }

    /// Only for a key that is absent or cannot be decoded. A keychain that is locked now can be
    /// read later, so its error is no loss.
    private func isKeyLost(address: String) async -> Bool {
        do {
            return try await Self.storedKey(credentials, address: address) == nil
        } catch CredentialStoreError.decodingFailed {
            return true
        } catch {
            return false
        }
    }

    /// Deletes a key without a server, once per process. The app can be killed between storing the
    /// two, and then nothing on the page could delete the key. Does nothing while the state cannot
    /// be read.
    private func dropOrphanedKey() async {
        guard !hasCheckedForOrphanedKey else { return }
        await changes.acquire()
        defer { changes.release() }
        do {
            if try await store.document() == nil { try await credentials.delete(reference: CliProxyReference.key) }
            hasCheckedForOrphanedKey = true
        } catch {
            // The next call tries again.
        }
    }

    // MARK: - Changes to the server

    func connect(address input: String, key: String) async throws -> CliProxyConnectResult {
        let address: CliProxyAddress
        switch CliProxyAddress.parse(input) {
        case .failure(let error): return .invalidAddress(error)
        case .success(let parsed): address = parsed
        }
        let key = CliProxyText.trimmed(key)
        guard key.isEmpty || CliProxyClient.canSend(key: key) else { return .keyInvalid }
        let isUnchanged = (try? await store.document())?.address == address.base
        // The stored key typed again is a test of it, so that a rejection is stored and holds.
        let stored = isUnchanged ? (try? await Self.storedKey(credentials, address: address.base)) : nil
        if key.isEmpty || key == stored {
            guard isUnchanged, let outcome = try await test() else { return .keyMissing }
            return .answered(outcome)
        }

        // Before the key is stored: the check of a new installation empties the credential store.
        try? await owner.container?.prepareForUse()
        do {
            let result = try await exclusively { try await self.connect(address, newKey: key) }
            await owner.publish()
            return result
        } catch {
            await owner.publish()
            throw error
        }
    }

    private func connect(_ address: CliProxyAddress, newKey key: String) async throws -> CliProxyConnectResult {
        let gate = CliProxyPassGate(store: store)
        let client = self.client(address, gate: gate, key: { key })
        let listing: CliProxyListing
        do {
            listing = try await client.listAccounts()
        } catch is CliProxyRefusal {
            return .keyMissing
        }
        guard listing.entries != nil else { return .answered(listing.outcome) }
        guard let generation = try await save(address, key: key, outcome: listing.outcome) else { return .storageFailed }
        await gate.proceed(with: generation)
        // Until it is reconciled, the accounts of the old server would show as those of the new one.
        let isStored = try await apply(
            listing, client: client, generation: generation, automatic: false, mustReconcile: true)
        if !isStored, await storageFailure(generation: generation) != nil { throw CliProxyAccountsNotStored() }
        return .answered(listing.outcome)
    }

    /// The new generation, or nil when the device could not store the server; then the old one stays.
    private func save(_ address: CliProxyAddress, key: String, outcome: CliProxyOutcome) async throws -> String? {
        await changes.acquire()
        defer { changes.release() }
        // `removeServer` cancels a running connect; the removal counts.
        try Task.checkCancellation()

        let previous: CliProxyServerState?
        do {
            previous = try await store.document()
        } catch AccountStoreError.corrupt {
            previous = nil
        } catch {
            return nil
        }
        var server = CliProxyServerState(
            address: address.base, generation: UUID().uuidString, outcome: outcome, checkedAt: now())
        server.removed = previous?.removed ?? []
        let isSameServer = previous?.address == address.base
        if let previous, isSameServer {
            server.identities = previous.identities
            server.directRowIDs = previous.directRowIDs
            server.needsSignInRowIDs = previous.needsSignInRowIDs
        } else {
            // Another server can use the same file names for other accounts.
            server.removed = server.removed.map {
                CliProxyRemoval(id: $0.id, identity: $0.identity, credentialIDs: [])
            }
        }

        let previousKey: OAuthCredentials?
        do {
            previousKey = try await credentials.load(reference: CliProxyReference.key)
        } catch CredentialStoreError.decodingFailed {
            previousKey = nil
        } catch {
            // It is there but cannot be read now, so the rollback below could not put it back.
            return nil
        }
        do {
            try await credentials.save(
                OAuthCredentials(accessToken: key, providerData: [Self.keyAddress: address.base]),
                reference: CliProxyReference.key)
        } catch {
            return nil
        }
        var synced: [ProviderAccount] = []
        do {
            if !isSameServer {
                // Before the new address is stored, so that a crash in between cannot leave it
                // with the file names of the old server.
                synced = try await accounts().filter(\.isCliProxy)
                try await repository.merge(synced.map { $0.withoutCliProxyCredentials() })
            }
            try await store.replace(with: server)
        } catch {
            try? await repository.merge(synced)
            if let previousKey {
                try? await credentials.save(previousKey, reference: CliProxyReference.key)
            } else {
                try? await credentials.delete(reference: CliProxyReference.key)
            }
            return nil
        }
        return server.generation
    }

    func test() async throws -> CliProxyOutcome? {
        try? await owner.container?.recoverInterruptedBackup()
        do {
            let result = try await run(trigger: .test)
            if result.failure?.accountsNotStored == true { throw CliProxyAccountsNotStored() }
            await owner.publish()
            return result.outcome
        } catch {
            await owner.publish()
            throw error
        }
    }

    func removeServer() async throws {
        try? await owner.container?.recoverInterruptedBackup()
        // Its answers would be dropped anyway, and a hanging server must not hold up the next one.
        cancelRunning?()
        do {
            try await forgetServer()
        } catch {
            await owner.publish()
            throw error
        }
        await owner.publish()
    }

    private func forgetServer() async throws {
        await changes.acquire()
        defer { changes.release() }
        try await credentials.delete(reference: CliProxyReference.key)

        // The rows last: after a failure the next attempt still finds the ids to clean up for.
        let synced = try await accounts().filter(\.isCliProxy)
        try await settingsStore.update { settings in
            for account in synced {
                settings = UsageLimitsContainer.forgetting(account.id, pinKey: account.pinKey, in: settings)
            }
        }
        // Best-effort: a synced account never comes back under the same id.
        for account in synced { try? await ledger.forget(accountID: account.id) }
        let ids = synced.map(\.id)
        await ledger.withdrawLater(ids)
        try await repository.merge([], removing: ids)
        try await store.replace(with: nil)
        // A pass that waited behind the first one can have started before this was stored.
        cancelRunning?()
    }

    func restoreAccount(id: String) async throws {
        try? await owner.container?.recoverInterruptedBackup()
        do {
            await changes.acquire()
            defer { changes.release() }
            guard let server = try await store.document() else { return }
            try await store.update(generation: server.generation) { $0.removed.removeAll { $0.id == id } }
        }
        do {
            let result = try await run(trigger: .manual)
            if result.failure?.accountsNotStored == true { throw CliProxyAccountsNotStored() }
        } catch {
            await owner.publish()
            throw error
        }
        await owner.publish()
    }

    // MARK: - Removing one account

    /// Keeps a synced account away before its row is deleted. Returns the id of the record, or nil
    /// without a server, when nothing could bring the account back. The caller holds `changes`.
    func keepAway(_ account: ProviderAccount) async throws -> String? {
        guard let server = try await store.document() else { return nil }
        let row = CliProxyRow(account, hasSignIn: false)
        let record = CliProxyRemoval(id: UUID().uuidString, identity: row.identity, credentialIDs: row.credentialIDs)
        try await store.update(generation: server.generation) { $0.removed.append(record) }
        return record.id
    }

    /// Takes back `keepAway` when the row could not be deleted. The caller holds `changes`.
    func dropRecord(_ id: String) async {
        guard let server = try? await store.document() else { return }
        _ = try? await store.update(generation: server.generation) { $0.removed.removeAll { $0.id == id } }
    }

    // MARK: - A pass

    /// The server's part of a refresh. Returns what went wrong with the server or with storing its
    /// accounts. Throws only `CancellationError`; a failure about one account is stored with it.
    func pass(automatic: Bool) async throws -> CliProxyPassFailure? {
        do {
            return try await run(trigger: automatic ? .automatic : .manual).failure
        } catch is CancellationError where !Task.isCancelled {
            // The server was removed meanwhile. The refresh this belongs to goes on.
            return nil
        }
    }

    private struct PassResult: Sendable {
        /// Of the list request; nil when nothing was sent.
        var outcome: CliProxyOutcome?
        /// Why the server's accounts were not all read or not stored, as far as that is not about
        /// one of them.
        var failure: CliProxyPassFailure?
    }

    /// An incomplete list is no failure: its accounts were read.
    private static func sentence(_ outcome: CliProxyOutcome?) -> String? {
        outcome == .incomplete ? nil : outcome?.message?.text
    }

    /// `sentence` for the server a pass began with, or nil when that is no longer the configured
    /// one. Waits for a change under way, because a removal deletes the key before the server.
    private func failure(
        generation: String, _ sentence: @Sendable (CliProxyServerState) -> String?
    ) async -> CliProxyPassFailure? {
        await changes.acquire()
        defer { changes.release() }
        guard let server = try? await store.document(), server.generation == generation else { return nil }
        return sentence(server).map { CliProxyPassFailure(sentence: $0) }
    }

    /// Nil when the server was removed or replaced meanwhile: then there was nothing to store.
    private func storageFailure(generation: String) async -> CliProxyPassFailure? {
        await failure(generation: generation) { _ in StoredMessage.cliProxyAccountsNotStoredMessage }
            .map { CliProxyPassFailure(sentence: $0.sentence, accountsNotStored: true) }
    }

    private func run(trigger: CliProxyGate.Trigger) async throws -> PassResult {
        await dropOrphanedKey()
        guard (try? await store.document()) != nil else { return PassResult() }
        return try await exclusively { try await self.runAlone(trigger: trigger) }
    }

    private func runAlone(trigger: CliProxyGate.Trigger) async throws -> PassResult {
        guard let server = try? await store.document(),
              case .success(let address) = CliProxyAddress.parse(server.address)
        else { return PassResult() }
        // Asked again before the request; here it only saves reading the key.
        guard await store.maySend(generation: server.generation, trigger: trigger) else {
            return PassResult(failure: await failure(generation: server.generation) { Self.sentence($0.outcome) })
        }
        let gate = CliProxyPassGate(store: store, generation: server.generation, trigger: trigger)
        let credentials = self.credentials
        let client = self.client(
            address, gate: gate, key: { try await Self.storedKey(credentials, address: address.base) })
        let listing: CliProxyListing
        do {
            listing = try await client.listAccounts()
        } catch CliProxyRefusal.keyUnavailable {
            return PassResult(failure: await failure(generation: server.generation) { _ in
                StoredMessage.cliProxyKeyUnreadableMessage
            })
        } catch is CliProxyRefusal {
            return PassResult(failure: await failure(generation: server.generation) { Self.sentence($0.outcome) })
        }
        // Only the list request itself is a test.
        if trigger == .test { await gate.proceed(with: server.generation) }
        let isStored = try await apply(
            listing, client: client, generation: server.generation, automatic: trigger == .automatic,
            mustReconcile: false)
        // First, because Settings shows an outcome of the server anyway and this nowhere.
        guard isStored else {
            return PassResult(
                outcome: listing.outcome, failure: await storageFailure(generation: server.generation))
        }
        let ended = await gate.stoppedBy ?? listing.outcome
        return PassResult(
            outcome: listing.outcome,
            failure: await failure(generation: server.generation) { _ in Self.sentence(ended) })
    }

    /// The key is stored together with the address it was entered for. Key and state are two
    /// writes, and a crash between them must not pair a key with another host.
    private static let keyAddress = "address"

    private func client(
        _ address: CliProxyAddress, gate: CliProxyPassGate, key: @Sendable @escaping () async throws -> String?
    ) -> CliProxyClient {
        CliProxyClient(
            address: address, key: key, gate: { await gate.maySend() },
            didReceive: { await gate.received($0) }, transport: transport())
    }

    /// Runs `work` alone, in a task that `removeServer` can cancel.
    private func exclusively<Value: Sendable>(
        _ work: @Sendable @escaping () async throws -> Value
    ) async throws -> Value {
        try await passes.acquire()
        defer { passes.release() }
        let task = Task { try await work() }
        cancelRunning = { task.cancel() }
        defer { cancelRunning = nil }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Everything after the list request. False when the device could not store the accounts or what
    /// it keeps about them. A single reading that cannot be stored does not count, as for an
    /// account signed in directly.
    ///
    /// - Parameter mustReconcile: whether a cancellation only cuts requests short, and the accounts
    ///   are still brought in line with the list. An identity request it ends counts as failed.
    private func apply(
        _ listing: CliProxyListing, client: CliProxyClient, generation: String, automatic: Bool, mustReconcile: Bool
    ) async throws -> Bool {
        guard listing.entries != nil else { return true }
        do {
            guard let found = try await identify(
                listing.credentials, client: client, generation: generation, mustReconcile: mustReconcile)
            else { return true }
            let organizations = try await readMissingOrganizations(found.accounts, mustReconcile: mustReconcile)
            let reads = try await reconcile(
                listing, found, organizations: organizations, client: client, generation: generation,
                mustReconcile: mustReconcile)
            let sink = CliProxySink(repository: repository, store: store, changes: changes, generation: generation)
            // The engine returns only once every read has ended, also when it throws, so what is
            // waiting then is the rest. It is stored after a cancellation too.
            do {
                try await engine.sync(reads, automatic: automatic, sink: sink)
            } catch {
                await sink.storeWaiting()
                throw error
            }
            await sink.storeWaiting()
            return true
        } catch let error as CancellationError {
            throw error
        } catch {
            // The device could not read or write a file. The accounts stay as they are.
            try Task.checkCancellation()
            return false
        }
    }

    private struct Identified: Sendable {
        var accounts: [CliProxyServerAccount]
        /// The plan an identity request returned, by credential.
        var plans: [CliProxyText: String]
        /// Why an identity request gave no good answer, by credential.
        var failures: [CliProxyText: any Error]
    }

    /// Asks who the credentials belong to. Nil when the pass has to end.
    private func identify(
        _ credentials: [CliProxyCredential], client: CliProxyClient, generation: String, mustReconcile: Bool
    ) async throws -> Identified? {
        guard let server = try await store.document(), server.generation == generation else { return nil }
        var remembered = Dictionary(
            server.identities.map { (CliProxyText($0.credentialID), $0.identity) }, uniquingKeysWith: { _, later in later })
        var plans: [CliProxyText: String] = [:]
        var failures: [CliProxyText: any Error] = [:]
        var learned = false
        var stopped = false
        let time = now()

        await withTaskGroup(of: (CliProxyCredential, Result<CliProxyProfile, any Error>).self) { group in
            for credential in credentials {
                guard let authIndex = credential.authIndex, CliProxyAccounts.shouldAskIdentity(
                    CliProxyServerAccount(credential), remembered: remembered[CliProxyText(credential.id)], now: time)
                else { continue }
                group.addTask {
                    do {
                        let attributes = credential.workspace.map { [CliProxyAttribute.codexWorkspace: $0] } ?? [:]
                        return (credential, .success(try await client.profile(
                            authIndex: authIndex, provider: credential.provider, attributes: attributes)))
                    } catch {
                        return (credential, .failure(error))
                    }
                }
            }
            for await (credential, answer) in group {
                let id = CliProxyText(credential.id)
                switch answer {
                case .success(let profile):
                    plans[id] = profile.plan
                    let identity = CliProxyIdentity(
                        provider: credential.provider, email: profile.email, stableID: profile.stableID,
                        workspace: profile.workspace)
                    guard let known = CliProxyAccounts.remembering(
                        identity, for: CliProxyServerAccount(credential), previous: remembered[id], now: now())
                    else {
                        // A widget shows this detail as it is, so it must be no English text.
                        failures[id] = ProviderError.malformedPayload(credential.provider.displayName)
                        continue
                    }
                    remembered[id] = known
                    learned = true
                case .failure(let error):
                    failures[id] = error
                    if (error as? any SettledTransportError)?.stopsFurtherRequests == true { stopped = true }
                }
            }
        }

        if learned {
            // Also when the pass ends here, so that the next one asks for less.
            let identities = remembered.map { CliProxyServerState.Identity(credentialID: $0.key.text, identity: $0.value) }
                .sorted { CliProxyText.precedes($0.credentialID, $1.credentialID) }
            await changes.acquire()
            defer { changes.release() }
            guard try await store.update(generation: generation, { $0.identities = identities }) else { return nil }
        }
        if !mustReconcile { try Task.checkCancellation() }
        guard !stopped else { return nil }

        let accounts = credentials.map { credential in
            let listed = CliProxyServerAccount(credential)
            let known = remembered[CliProxyText(listed.id)]
            return CliProxyServerAccount(
                id: listed.id, identity: CliProxyAccounts.identity(of: listed, remembered: known),
                enabled: listed.enabled, needsSignIn: listed.needsSignIn,
                unresolved: CliProxyAccounts.isUnresolved(listed, remembered: known),
                unconfirmed: CliProxyAccounts.isUnconfirmed(listed, remembered: known),
                revision: listed.revision, project: listed.project)
        }
        return Identified(accounts: accounts, plans: plans, failures: failures)
    }

    /// The organization a direct Claude account turned out to belong to.
    private struct LearnedOrganization: Sendable {
        /// The account that was asked with.
        let account: ProviderAccount
        let workspace: String
    }

    /// Asks Anthropic, with the account's own sign-in, which organization a direct Claude account
    /// belongs to when the server names one for it. After a failure the next pass asks again. Nothing
    /// is stored here: that has to happen together with the server's accounts or not at all.
    private func readMissingOrganizations(
        _ accounts: [CliProxyServerAccount], mustReconcile: Bool
    ) async throws -> [LearnedOrganization] {
        var learned: [LearnedOrganization] = []
        let stored = try await self.accounts().filter { $0.provider == .claude }
        let unread = CliProxyAccounts.claudeRowsToRead(
            accounts: accounts, rows: await CliProxyAccounts.rows(stored, credentials: credentials))
        for account in stored where unread.contains(account.id) {
            do {
                let usable = try await engine.usableCredentials(
                    reference: account.credentialReference, provider: account.provider.rawValue)
                let profile = try await LoopbackLogin(provider: .claude, httpClient: directHTTP, now: now).profile(usable)
                guard let workspace = profile.attributes[CliProxyAttribute.workspace],
                      Self.isProfile(profile, of: CliProxySubject(row: CliProxyRow(account, hasSignIn: true)))
                else { continue }
                learned.append(LearnedOrganization(account: account, workspace: workspace))
            } catch {
                if !mustReconcile { try Task.checkCancellation() }
            }
        }
        return learned
    }

    /// Whether a profile is that of a direct row. One without an account id has its address as the
    /// external id, and then only the address can say so.
    private static func isProfile(_ profile: ProviderProfile, of row: CliProxySubject) -> Bool {
        let named = CliProxyIdentity(provider: .claude, externalID: profile.externalAccountID)
        if let stableID = named.stableID { return CliProxyText(stableID) == row.stableID }
        let address = CliProxyText.email(profile.email) ?? CliProxyText.email(named.email)
        return address != nil && address == row.email
    }

    /// Writes every row change in one file replacement and returns what to read afterwards. Throws,
    /// with the accounts as they were, when the device cannot store them or the state beside them.
    private func reconcile(
        _ listing: CliProxyListing, _ found: Identified, organizations: [LearnedOrganization],
        client: CliProxyClient, generation: String, mustReconcile: Bool
    ) async throws -> [CliProxyRead] {
        await changes.acquire()
        defer { changes.release() }
        if !mustReconcile { try Task.checkCancellation() }
        // Read here and not earlier: an account signed in, removed or restored meanwhile counts.
        guard let server = try await store.document(), server.generation == generation else { return [] }
        var stored = Dictionary(uniqueKeysWithValues: try await accounts().map { ($0.id, $0) })
        var changed: [ProviderAccount] = []
        for learned in organizations {
            // Unless the row was replaced or learned one meanwhile.
            guard let account = stored[learned.account.id], !account.isCliProxy,
                  account.instanceID == learned.account.instanceID, account.createdAt == learned.account.createdAt,
                  account.attributes[CliProxyAttribute.workspace] == nil else { continue }
            var attributes = account.attributes
            attributes[CliProxyAttribute.workspace] = learned.workspace
            let named = account.with(attributes: attributes)
            stored[account.id] = named
            changed.append(named)
        }
        let complete = listing.outcome == .complete
        let plan = CliProxyAccounts.reconcile(
            accounts: found.accounts, complete: complete,
            rows: await CliProxyAccounts.rows(Array(stored.values), credentials: credentials),
            removals: server.removed)

        let entries = Dictionary(listing.credentials.map { (CliProxyText($0.id), $0) }, uniquingKeysWith: { first, _ in first })
        changed += plan.hiddenRowIDs.compactMap { stored[$0]?.hiddenByCliProxy() }
        var shown: [(id: String, use: CliProxyCredential, group: CliProxyGroupPlan, known: (any Error)?)] = []
        for group in plan.groups where group.result == .added || group.result == .synced {
            let useID = CliProxyText(group.useCredentialID)
            guard let use = entries[useID] else { continue }
            let account = try ProviderAccount.synced(
                group, use: use, identityPlan: found.plans[useID],
                existing: group.matchedID.flatMap { stored[$0] }, now: now())
            changed.append(account)
            // Why no usage may be asked for. It is stored as if that request had failed with it.
            var known: (any Error)?
            if group.unconfirmed {
                known = found.failures[useID] ?? CliProxyAccountError(message: .invalidResponse)
            } else if use.provider == .antigravity, group.project == nil {
                known = CliProxyAccountError(message: .projectMissing)
            }
            shown.append((account.id, use, group, known))
        }

        let direct = plan.groups.filter { $0.result == .direct }.compactMap(\.matchedID)
        let seen = Set(shown.map { $0.id })
        let needsSignIn = shown.filter { $0.group.needsSignIn }.map { $0.id }
        // Another account can be behind these files by now, so they say nothing about the sign-in yet.
        let unconfirmed = Set(shown.filter { $0.group.unconfirmed && !$0.group.needsSignIn }.map { $0.id })
        // Nothing else ends an old hint while a rate-limit pause holds back the usage.
        let signedIn = seen.subtracting(needsSignIn).subtracting(unconfirmed)
        // Visible accounts this list says nothing certain about keep what was known.
        let hidden = Set(plan.hiddenRowIDs)
        let unsettled = Set(stored.values.filter(\.isCliProxy).map(\.id)).subtracting(seen).subtracting(hidden)
        let unsupported = Dictionary(grouping: listing.unsupported.filter(\.enabled), by: { CliProxyText($0.type) })
            .map { CliProxyServerState.Unsupported(type: $0.key.text, count: $0.value.count) }
            .sorted { CliProxyText.precedes($0.type, $1.type) }
        let listed = Set(listing.credentials.map { CliProxyText($0.id) })
        // The state first: when it cannot be written, no account has changed and none has to be put
        // back. After a crash in between it is only one pass ahead of the accounts.
        let isCurrent = try await store.update(generation: generation) { state in
            state.removed = plan.removals
            state.unsupported = unsupported
            state.needsSignInRowIDs = state.needsSignInRowIDs.filter {
                unsettled.contains($0) || unconfirmed.contains($0)
            } + needsSignIn
            if complete {
                state.directRowIDs = direct
                state.identities.removeAll { !listed.contains(CliProxyText($0.credentialID)) }
            } else {
                state.directRowIDs = Array(Set(state.directRowIDs).union(direct)).sorted()
            }
        }
        guard isCurrent else { return [] }
        do {
            try await repository.merge(changed, signedIn: signedIn)
        } catch {
            _ = try? await store.update(generation: generation) { state in
                state.removed = server.removed
                state.unsupported = server.unsupported
                state.needsSignInRowIDs = server.needsSignInRowIDs
                state.directRowIDs = server.directRowIDs
                state.identities = server.identities
            }
            throw error
        }

        let written = Dictionary(uniqueKeysWithValues: try await repository.allUsage().map { ($0.account.id, $0) })
        // iOS can end a pass before every account is read, so the one that has waited longest is
        // first. By attempt and not by success: one that keeps failing would stay in front.
        func lastAttempt(_ id: String) -> Date { written[id]?.snapshot?.lastAttemptAt ?? .distantPast }
        let ordered = shown.enumerated().sorted {
            (lastAttempt($0.element.id), $0.offset) < (lastAttempt($1.element.id), $1.offset)
        }
        return ordered.compactMap { _, row in
            guard let account = written[row.id]?.account else { return nil }
            guard !row.group.needsSignIn else { return CliProxyRead(account: account, usage: .signInRequired) }
            if let known = row.known { return CliProxyRead(account: account, usage: .failed(known)) }
            // Index and provider come from one entry of this list: with another provider the
            // server would hand one provider's token to another.
            guard let authIndex = row.use.authIndex, let provider = Self.provider(
                row.use.provider, client.httpClient(authIndex: authIndex, provider: row.use.provider, now: now), now)
            else { return nil }
            return CliProxyRead(account: account, usage: .request {
                try await provider.fetchUsage(
                    credentials: CliProxyClient.placeholderCredentials, attributes: account.attributes)
            })
        }
    }

    private static func provider(
        _ id: ProviderID, _ http: UsageHTTPClient, _ now: @Sendable @escaping () -> Date
    ) -> (any SyncProvider)? {
        switch id {
        case .claude: return ClaudeClient(httpClient: http, now: now)
        case .codex: return CodexClient(httpClient: http, now: now)
        case .xai: return XaiClient(httpClient: http, now: now)
        case .antigravity: return AntigravityClient(httpClient: http, now: now)
        case .kimi, .devin, .meta, .zai, .opencode, .ollama, .minimax, .ccode: return nil
        }
    }
}

/// Why a pass over the server's accounts failed.
struct CliProxyPassFailure: Sendable {
    /// Stored English text, translated where it is shown.
    let sentence: String
    var accountsNotStored = false
}

/// What one synced account stores in this pass.
struct CliProxyRead: Sendable {
    enum Usage: Sendable {
        case request(@Sendable () async throws -> UsageResult)
        /// The server needs a new sign-in for it. Nothing is sent, and the account says so.
        case signInRequired
        /// Nothing may be sent for it. It stores this as if a usage request had failed with it.
        case failed(any Error)
    }

    let account: ProviderAccount
    let usage: Usage
}

/// Whether a request of one pass may leave, from the stored outcome and from the pass itself.
actor CliProxyPassGate {
    private let store: CliProxyStateStore
    /// Nil while a new key is tested. Its outcomes belong to no stored server.
    private var generation: String?
    private var trigger: CliProxyGate.Trigger
    /// The first outcome that ended this pass. An outage holds back nothing later.
    private(set) var stoppedBy: CliProxyOutcome?

    init(store: CliProxyStateStore, generation: String? = nil, trigger: CliProxyGate.Trigger = .test) {
        self.store = store
        self.generation = generation
        self.trigger = trigger
    }

    func maySend() async -> Bool {
        guard stoppedBy == nil else { return false }
        guard let generation else { return true }
        let isOpen = await store.maySend(generation: generation, trigger: trigger)
        return isOpen && stoppedBy == nil
    }

    func received(_ outcome: CliProxyOutcome) async {
        if outcome.stopsPass, stoppedBy == nil { stoppedBy = outcome }
        if let generation { await store.record(outcome, generation: generation) }
    }

    /// The test is over; what follows is an ordinary pass of `generation`.
    func proceed(with generation: String) {
        self.generation = generation
        trigger = .manual
    }
}

/// Stores the readings of one pass, as long as its server is still the configured one and the
/// account still comes from it.
///
/// In groups, because every write replaces the file with the history of all accounts. Not only at
/// the end: iOS can kill the app during a pass, and the next one would start with the same accounts.
///
/// No account has a second reading while one waits here: a pass reads each account once, and the
/// next pass starts after `storeWaiting`.
actor CliProxySink: SyncSink {
    static let groupSize = 10

    private let repository: AccountRepository
    private let store: CliProxyStateStore
    private let changes: CliProxyChanges
    private let generation: String
    private var waiting: [SyncReading] = []

    init(repository: AccountRepository, store: CliProxyStateStore, changes: CliProxyChanges, generation: String) {
        self.repository = repository
        self.store = store
        self.changes = changes
        self.generation = generation
    }

    func record(_ outcome: SyncOutcome, at time: Date, accountCreatedAt: Date, accountInstanceID: String?) async {
        waiting.append(SyncReading(
            outcome: outcome, time: time, accountCreatedAt: accountCreatedAt, accountInstanceID: accountInstanceID))
        if waiting.count >= Self.groupSize { await storeWaiting() }
    }

    /// Writes what is waiting. The caller of the pass does this once more at its end.
    func storeWaiting() async {
        guard !waiting.isEmpty else { return }
        let group = waiting
        waiting = []
        await changes.acquire()
        defer { changes.release() }
        guard let server = try? await store.document(), server.generation == generation else { return }
        try? await repository.record(group, synced: true)
    }

    func automaticSyncNotBefore(accountID: String) async -> TimeInterval? {
        await repository.automaticSyncNotBefore(accountID: accountID)
    }
}

/// The way back to the container, which owns the service. The unchecked conformance is sound
/// because `value` is only touched under the lock.
final class CliProxyOwner: @unchecked Sendable {
    private let lock = NSLock()
    private weak var value: UsageLimitsContainer?

    var container: UsageLimitsContainer? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }

    func publish() async {
        guard let container else { return }
        await container.publishCurrent(await container.repository.usage())
    }
}
