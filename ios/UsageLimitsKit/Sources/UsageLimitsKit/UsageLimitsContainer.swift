import Foundation

#if canImport(WidgetKit)
import WidgetKit
#endif

/// Builds the object graph, and owns the one refresh path.
///
/// In the kit rather than in the app for the same reason as everything else here: it can be
/// exercised on Linux with a fake transport and an in-memory credential store, which is where
/// the wiring mistakes actually live. The app supplies a directory and gets a working system.
///
/// Deliberately hand-wired rather than a dependency-injection framework. The graph is small,
/// entirely singleton-scoped, and constructed exactly once — a framework would add a build step
/// and a class of runtime failure without removing any code worth removing.
public actor UsageLimitsContainer {

    public let repository: AccountRepository
    public let creditRepository: CreditRepository
    private let creditEngine: CreditSyncEngine
    private let creditProviders: [CreditProviderID: any CreditProvider]
    let credentials: any CredentialStore
    private let engine: SyncEngine
    private let http: UsageHTTPClient
    private let logins: [ProviderID: any DeviceLoginProvider]
    /// Kept rather than handed only to the engine: the pasted-key sign-in proves a key by
    /// calling the provider's own usage endpoint before any account exists.
    private let providers: [String: any SyncProvider]
    /// The CLIProxyAPI server and the accounts that come from it.
    public nonisolated let cliProxy: any CliProxyService
    nonisolated let cliProxySync: CliProxySync
    private let presets: WidgetPresetStore
    private let settingsStore: SettingsStore
    private let ledger: NotificationLedger
    let containerDirectory: URL
    private let now: @Sendable () -> Date

    /// The one-time install check, kept so concurrent callers join it rather than repeat it.
    private var preparation: Task<Void, any Error>?

    /// - Parameters:
    ///   - directory: the shared container. Both the account cache and the widget snapshot are
    ///     written here, so the widget process reads what the app last knew.
    ///   - credentials: the keychain on a device; an in-memory store in a test.
    ///   - privateDirectory: a folder of its own for what only the app may read, the state of the
    ///     CLIProxyAPI server. The app passes `appPrivateDirectory`, because a widget can read
    ///     everything in `directory`.
    ///   - transport: injected so a test can answer without a network, for the providers and for
    ///     the CLIProxyAPI server. Without one each uses its own session.
    ///   - presets: the saved widget layouts, which follow an account that is merged into another.
    public init(
        directory: URL,
        credentials: any CredentialStore,
        privateDirectory: URL? = nil,
        transport: (any HTTPTransport)? = nil,
        presets: WidgetPresetStore = .shared,
        now: @Sendable @escaping () -> Date = { Date() }
    ) {
        let repository = AccountRepository(directory: directory, now: now)
        let http = UsageHTTPClient(transport: transport ?? URLSessionTransport(), now: now)
        let settingsStore = SettingsStore(directory: directory)
        let ledger = NotificationLedger(directory: directory, now: now)

        self.containerDirectory = directory
        self.http = http
        self.repository = repository
        self.credentials = credentials
        self.presets = presets
        self.settingsStore = settingsStore
        self.ledger = ledger
        self.now = now
        let providers: [String: any SyncProvider] = [
            ProviderID.codex.rawValue: CodexClient(httpClient: http),
            ProviderID.claude.rawValue: ClaudeClient(httpClient: http),
            ProviderID.antigravity.rawValue: AntigravityClient(httpClient: http),
            ProviderID.xai.rawValue: XaiClient(httpClient: http),
            ProviderID.kimi.rawValue: KimiClient(httpClient: http),
            ProviderID.devin.rawValue: DevinClient(httpClient: http, now: now),
            ProviderID.meta.rawValue: MetaClient(httpClient: http, now: now),
            ProviderID.zai.rawValue: ZaiClient(httpClient: http),
            ProviderID.opencode.rawValue: OpenCodeClient(httpClient: http),
            ProviderID.ollama.rawValue: OllamaClient(httpClient: http),
            ProviderID.minimax.rawValue: MiniMaxClient(httpClient: http),
            ProviderID.ccode.rawValue: CCodeClient(httpClient: http),
        ]
        self.providers = providers

        self.logins = [
            .codex: CodexDeviceLogin(httpClient: http, now: now),
            .xai: XaiDeviceLogin(httpClient: http, now: now),
            .kimi: KimiDeviceLogin(httpClient: http, now: now),
            .meta: MetaDeviceLogin(httpClient: http, now: now),
        ]

        let engine = SyncEngine(
            providers: providers,
            credentials: credentials,
            sink: RepositorySink(repository: repository),
            now: now)
        self.engine = engine
        let cliProxySync = CliProxySync(
            store: CliProxyStateStore(
                directory: privateDirectory ?? directory.appendingPathComponent("private"), now: now),
            repository: repository, credentials: credentials, settingsStore: settingsStore, ledger: ledger,
            engine: engine, directHTTP: http, transport: { transport ?? CliProxyTransport() }, now: now)
        self.cliProxySync = cliProxySync
        self.cliProxy = cliProxySync

        let creditRepository = CreditRepository(directory: directory)
        let creditProviders: [CreditProviderID: any CreditProvider] = [
            .openrouter: OpenRouterCreditClient(httpClient: http),
            .deepseek: DeepSeekCreditClient(httpClient: http),
            .moonshot: MoonshotCreditClient(httpClient: http),
            .xai: XaiCreditClient(httpClient: http),
            .fal: FalCreditClient(httpClient: http),
            .novita: NovitaCreditClient(httpClient: http),
            .vercelAiGateway: VercelCreditClient(httpClient: http),
            .deepinfra: DeepInfraCreditClient(httpClient: http),
            .tokenrouter: TokenRouterCreditClient(httpClient: http),
            .ollama: OllamaCreditClient(httpClient: http),
        ]
        self.creditRepository = creditRepository
        self.creditProviders = creditProviders
        self.creditEngine = CreditSyncEngine(
            providers: creditProviders, credentials: credentials,
            repository: creditRepository, now: now)
        cliProxySync.owner.container = self
    }

    /// The app's own folder for `privateDirectory`, outside the container a widget shares.
    public static var appPrivateDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("CLIProxyAPI")
    }

    /// What a refresh came to.
    public struct RefreshReport: Sendable {
        /// The usage as it stands afterwards.
        public let usage: [AccountUsage]
        /// The stored English sentence about a CLIProxyAPI server that failed, which no account
        /// shows. Only after a refresh the user asked for.
        public let serverFailure: String?
        /// Whether the device could not store the accounts of a server that answered, after any
        /// refresh.
        public let accountsNotStored: Bool
    }

    /// `refreshWithReport` for a caller that shows nothing about the server.
    @discardableResult
    public func refresh(
        automatic: Bool = false, beforeServer: (@Sendable ([AccountUsage]) async -> Void)? = nil
    ) async throws -> [AccountUsage] {
        try await refreshWithReport(for: automatic ? .automatic : .user, beforeServer: beforeServer).usage
    }

    /// Refreshes connected accounts and republishes what the widget reads. Automatic passes
    /// leave rate-limited accounts untouched until their cooldown expires.
    ///
    /// Returns the usage as it stands afterwards, so a caller renders the result of this sync
    /// rather than re-reading and racing it.
    ///
    /// A CLIProxyAPI server is asked alongside, so it delays or fails no account signed in here.
    /// What went wrong with it is in the report and in `cliProxy.state()` and is not thrown.
    ///
    /// - Parameter beforeServer: called with the usage as it stands, already published, when
    ///   everything else is done and the server is still being asked. One that does not answer
    ///   would otherwise hold back the other readings for over a minute.
    public func refreshWithReport(
        for origin: RefreshOrigin = .user, beforeServer: (@Sendable ([AccountUsage]) async -> Void)? = nil
    ) async throws -> RefreshReport {
        let automatic = origin == .automatic
        try await recoverInterruptedBackup()
        let accounts = await repository.accounts()
        let hasServer = await hasCliProxyServer()

        // An empty account list is not an error and not a reason to skip the publish: the
        // widget must be told the list is empty, or it goes on showing accounts that were
        // removed. Only a register that could not be read is kept from the widget; see
        // `publishCurrent`.
        // Credit balances ride the same refresh, so a background run updates them too. Isolated
        // per account inside the engine; only cancellation escapes.
        enum Part: Sendable {
            case own((any Error)?)
            case server((any Error)?, CliProxyPassFailure?)
        }
        let ended: (error: (any Error)?, server: CliProxyPassFailure?) = await withTaskGroup(of: Part.self) { group in
            group.addTask { [engine, creditEngine] in
                do {
                    if !accounts.isEmpty { _ = try await engine.sync(accounts: accounts, automatic: automatic) }
                    try await creditEngine.sync(automatic: automatic)
                    return .own(nil)
                } catch {
                    return .own(error)
                }
            }
            group.addTask { [cliProxySync] in
                do {
                    return .server(nil, try await cliProxySync.pass(automatic: automatic))
                } catch {
                    return .server(error, nil)
                }
            }
            var ownFailure: (any Error)?
            var serverError: (any Error)?
            var serverFailure: CliProxyPassFailure?
            var isServerRunning = hasServer
            for await part in group {
                switch part {
                case .server(let error, let failure):
                    serverError = error
                    serverFailure = failure
                    isServerRunning = false
                case .own(let error):
                    ownFailure = error
                    guard isServerRunning else { continue }
                    await publishCurrent()
                    // Read again: an account signed in meanwhile would otherwise be missing on the
                    // screen until the server has answered.
                    await beforeServer?(await repository.usage())
                }
            }
            return (ownFailure ?? serverError, serverFailure)
        }

        // Cancellation still leaves the accounts that finished recorded; the widget must get
        // them too, or it stays a generation behind the app's own cache.
        await publishCurrent()
        if let error = ended.error { throw error }
        return RefreshReport(
            usage: await repository.usage(), serverFailure: origin == .user ? ended.server?.sentence : nil,
            accountsNotStored: ended.server?.accountsNotStored == true)
    }

    private func hasCliProxyServer() async -> Bool {
        (try? await cliProxySync.store.document()) != nil
    }

    /// Hands the stored accounts to `show`, starts `refresh` after a sign-in and returns when the
    /// caller may close its page. The accounts first, because a pass that is already waiting for a
    /// server would keep the new one off the screen until that server has answered.
    ///
    /// Without a CLIProxyAPI server that is when the figures are there. With one the refresh
    /// includes a request that can take over a minute, so it goes on alone.
    public func refreshAfterSignIn(
        show: @Sendable ([AccountUsage]) async -> Void, refresh: @escaping @Sendable () async -> Void
    ) async {
        if let usage = try? await repository.checkedUsage() { await show(usage) }
        let hasServer = await hasCliProxyServer()
        let pass = Task { await refresh() }
        if !hasServer { await pass.value }
    }

    public func usage() async -> [AccountUsage] {
        await repository.usage()
    }

    /// The pins to store when `pinKey` is added to `stored`, or nil when it is refused
    /// (`PinnedAccounts.storing`). Decided from what is stored, not from what a screen shows.
    public func pins(adding pinKey: String, to stored: [String]) async throws -> [String]? {
        let keys = try await pinKeys()
        return PinnedAccounts.storing(pin: pinKey, in: stored, visible: keys.visible, hidden: keys.hidden)
    }

    /// The pin keys of the accounts that are shown, and of those a CLIProxyAPI server disabled or
    /// dropped. From one read, because an account the server enables between two would be in
    /// neither list and lose its pin.
    func pinKeys() async throws -> (visible: [String], hidden: [String]) {
        let all = try await repository.allUsage().map(\.account)
        return (
            all.filter { !$0.isCliProxyHidden }.map(\.pinKey), all.filter(\.isCliProxyHidden).map(\.pinKey))
    }

    /// The ids of every stored account, with those a CLIProxyAPI server disabled or dropped.
    public func storedAccountIDs() async throws -> Set<String> {
        Set(try await repository.allUsage().map(\.account.id))
    }

    /// The usage, or the reason the account register could not be read.
    public func checkedUsage() async throws -> [AccountUsage] {
        try await repository.checkedUsage()
    }

    /// The app completes this transaction before starting the opening’s refresh.
    public func claimPendingResetConfirmations() async throws -> Set<String> {
        try await repository.claimPendingResetConfirmations()
    }

    // MARK: - Signing in

    /// Asks a provider for a code to show the user.
    ///
    /// Throws `unsupportedOnThisPlatform` only when a provider has no registered flow, carrying
    /// the reason so a caller renders an explanation rather than a control that cannot finish.
    public func beginLogin(
        provider: ProviderID, region: ProviderRegion? = nil
    ) async throws -> DeviceLoginChallenge {
        // Kimi's host depends on the region the user picked; the challenge carries it on.
        if provider == .kimi, let region {
            return try await KimiDeviceLogin(httpClient: http, now: now, region: region).begin()
        }
        guard let login = logins[provider] else {
            throw DeviceLoginError.unsupportedOnThisPlatform(
                DeviceLoginSupport.unsupportedReason(for: provider)
                    ?? "This provider cannot be signed into here.")
        }
        return try await login.begin()
    }

    /// Waits for the user to approve, then stores the account and its credentials.
    ///
    /// The order is credentials first, account second. An account whose credentials failed to
    /// save is a row that can never sync and offers no way to repair itself; a credential with
    /// no account is invisible but harmless, and the next sign-in overwrites it.
    ///
    /// The account id is derived from the provider and the provider's own account identifier,
    /// so signing in again UPDATES the existing account rather than adding a second copy of it —
    /// and the repository keeps the previous usage across that, because re-authenticating
    /// changes the tokens, not the quota.
    @discardableResult
    public func completeLogin(
        provider: ProviderID,
        challenge: DeviceLoginChallenge
    ) async throws -> ProviderAccount {
        guard let login = logins[provider] else {
            throw DeviceLoginError.unsupportedOnThisPlatform(
                DeviceLoginSupport.unsupportedReason(for: provider)
                    ?? "This provider cannot be signed into here.")
        }

        let credentials = try await login.complete(challenge)
        let profile = try await login.profile(credentials)
        return try await store(profile: profile, credentials: credentials, provider: provider)
    }

    /// Completes the sign-in that has no flow: a key the user pasted.
    ///
    /// Kimi Code beside its device flow, and the only way in for Z.ai and OpenCode Go. For a
    /// regional provider `region` (default: the provider's) is stored with the key and decides
    /// which host proves it. The key is proved against the usage endpoint BEFORE an account row
    /// exists — a key that cannot read usage is not a connected account, and storing it would
    /// leave a permanently failing row the user then has to work out how to remove.
    ///
    /// Identity is whatever the response names, and otherwise a truncated digest of the key:
    /// one way, never the key itself, and stable, so pasting the same key again updates that
    /// account instead of adding a second one beside it.
    public func completePastedKeyLogin(
        provider: ProviderID,
        key: String,
        region: ProviderRegion? = nil
    ) async throws -> ProviderAccount {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DeviceLoginError.unsupportedOnThisPlatform("No key was entered.")
        }
        guard let client = providers[provider.rawValue] else {
            throw DeviceLoginError.unsupportedOnThisPlatform(
                "This provider cannot be signed into here.")
        }

        // Stored with the key, where a refresh can read it. Only regional providers have one.
        let regional: [String: String] = ProviderRegion.options(for: provider).isEmpty ? [:]
            : [ProviderRegion.key: (region ?? ProviderRegion.defaultRegion(for: provider)).rawValue]
        let credentials = OAuthCredentials(
            accessToken: trimmed,
            refreshToken: nil,
            idToken: nil,
            expiresAt: nil,
            providerData: regional)

        // Throws if the key is not usable, which is the whole point of doing it here.
        let usage = try await client.fetchUsage(credentials: credentials, attributes: regional)

        let profile = ProviderProfile(
            // The provider's own id where the response states one, and a digest of the key only
            // where it does not.
            //
            // The digest alone was wrong in a way that only shows up later: a user who rotates
            // their key in the provider's console comes back with a different digest, so the
            // app files a SECOND account for the same subscription and leaves the first behind
            // holding a key that no longer works. The provider's id survives a rotation. Same
            // preference order as the Android provider, so one payload names one account on
            // both platforms.
            externalAccountID: ProviderRegion.stored(provider: provider, credentials: credentials).scopedID(
                usage.accountIdentity?.trimmingCharacters(in: .whitespaces)
                    .nilIfEmpty ?? Self.pastedKeyIdentity(trimmed),
                for: provider),
            email: nil,
            displayName: nil,
            plan: usage.plan,
            attributes: regional)
        return try await store(profile: profile, credentials: credentials, provider: provider, initialUsage: usage)
    }

    /// A stable, one-way identity for a pasted key.
    ///
    /// Not the key, and not reversible into it. It only has to be stable and unique so that the
    /// same key re-entered lands on the same account. Credit accounts no longer use it for new
    /// ids (`CreditAccount.accountID`); `addCreditAccount` still computes it to find a credit
    /// account filed under it before.
    static func pastedKeyIdentity(_ key: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return "key-" + String(hash, radix: 16)
    }

    /// Saves the credentials and the account they belong to.
    ///
    /// Shared by both sign-in styles, because the part that can go wrong — the ORDER, and the
    /// identity the account is filed under — is the same either way and must not be written
    /// twice.
    private func store(
        profile: ProviderProfile,
        credentials: OAuthCredentials,
        provider: ProviderID,
        initialUsage: UsageResult? = nil
    ) async throws -> ProviderAccount {
        if CliProxyAccounts.providers.contains(provider) {
            return try await place(profile: profile, credentials: credentials, provider: provider)
        }
        let identifier = "\(provider.rawValue):\(profile.externalAccountID)"
        try await self.credentials.save(credentials, reference: identifier)

        let existing = await repository.accounts().first { $0.id == identifier }
        let account = ProviderAccount(
            id: identifier,
            provider: provider,
            externalAccountID: profile.externalAccountID,
            email: profile.email,
            displayName: profile.displayName,
            plan: profile.plan,
            credentialReference: identifier,
            // Kept from the original sign-in, so re-authenticating does not move the account to
            // the bottom of a list ordered by when it was added.
            createdAt: existing?.createdAt ?? now(),
            lastSuccessfulSync: existing?.lastSuccessfulSync,
            attributes: profile.attributes)

        if let initialUsage {
            try await repository.upsert(account, initialUsage: initialUsage, at: now())
            await publishCurrent()
        } else {
            try await add(account)
        }
        return account
    }

    /// Stores a sign-in of a provider a CLIProxyAPI server can also list: in the row that is this
    /// account already, whatever kind it is, or in a new one.
    private func place(
        profile: ProviderProfile, credentials: OAuthCredentials, provider: ProviderID
    ) async throws -> ProviderAccount {
        await cliProxySync.changes.acquire()
        defer { cliProxySync.changes.release() }

        let stored = try await repository.allUsage().map(\.account)
        let named = CliProxyIdentity(provider: provider, externalID: profile.externalAccountID)
        let workspaceKey = provider == .codex ? CliProxyAttribute.codexWorkspace : CliProxyAttribute.workspace
        let signIn = CliProxyIdentity(
            provider: provider, email: CliProxyText.knownEmail(profile.email) ?? named.email,
            stableID: named.stableID, workspace: profile.attributes[workspaceKey])
        let rows = await CliProxyAccounts.rows(stored.filter { $0.provider == provider }, credentials: self.credentials)
        guard let placement = CliProxySignIn.place(signIn, externalID: profile.externalAccountID, rows: rows) else {
            throw DeviceLoginError.unsupportedOnThisPlatform(Self.ambiguousSignInMessage)
        }

        let existing = placement.rowID.flatMap { id in stored.first { $0.id == id } }
        let isDirect = rows.contains { $0.id == placement.rowID && $0.kind == .direct }
        let id = existing?.id ?? ProviderAccount.localID(
            provider: provider, externalID: placement.externalID, taken: Set(stored.map(\.id)))
        let reference = isDirect ? existing?.credentialReference ?? id : id
        var attributes = profile.attributes
        // From the row's own attributes: the external id of a Codex row can be a user id, which
        // must not be sent as a workspace.
        // For Claude the placement decides, which takes no organization from a synced row.
        attributes[workspaceKey] = provider == .claude
            ? placement.identity.workspace : profile.attributes[workspaceKey] ?? existing?.attributes[workspaceKey]
        // An address does not say which account it is, so an id that is known must not be forgotten.
        if CliProxyExternalID(placement.externalID).plain.unicodeScalars.contains("@") {
            attributes[CliProxyAttribute.stableID] = placement.identity.stableID
        }
        let account = ProviderAccount(
            id: id,
            provider: provider,
            externalAccountID: placement.externalID,
            email: placement.identity.email,
            displayName: profile.displayName,
            plan: profile.plan,
            credentialReference: reference,
            // Kept, so re-authenticating does not move the account to the bottom of the list.
            createdAt: existing?.createdAt ?? now(),
            lastSuccessfulSync: existing?.lastSuccessfulSync,
            attributes: attributes)

        try await self.credentials.save(credentials, reference: reference)
        do {
            try await repository.merge([account], removing: placement.deletedRowIDs)
        } catch {
            // The row still is what it was, so nothing names this credential.
            if !isDirect { try? await self.credentials.delete(reference: reference) }
            throw error
        }
        let merged = stored.filter { placement.deletedRowIDs.contains($0.id) }
        if !merged.isEmpty, let kept = existing { await moveChoices(from: merged, to: kept) }
        await publishCurrent()
        return account
    }

    /// Two accounts would need one external id, and nothing tells them apart.
    static let ambiguousSignInMessage =
        "This account cannot be told apart from another one that is already here. Nothing was changed."

    /// Points the pins, mutes, alert rules and widget layouts of deleted rows to the row that is
    /// the same account. Best-effort: the account itself is already stored.
    private func moveChoices(from merged: [ProviderAccount], to kept: ProviderAccount) async {
        try? await settingsStore.update { settings in
            for account in merged {
                if let index = settings.pinnedAccountKeys.firstIndex(of: account.pinKey),
                   !settings.pinnedAccountKeys.contains(kept.pinKey) {
                    settings.pinnedAccountKeys[index] = kept.pinKey
                }
                let wasMuted = settings.notifications.mutedAccountIDs.contains(account.id)
                let rule = settings.notifications.alertPolicy.accountOverrides[account.id]
                settings = Self.forgetting(account.id, pinKey: account.pinKey, in: settings)
                if wasMuted { settings.notifications.mutedAccountIDs.insert(kept.id) }
                if settings.notifications.alertPolicy.accountOverrides[kept.id] == nil {
                    settings.notifications.alertPolicy.accountOverrides[kept.id] = rule
                }
            }
        }
        let ids = Set(merged.map(\.id))
        if let layouts = try? await presets.load(), layouts.contains(where: { !ids.isDisjoint(with: $0.accountIDs) }) {
            try? await presets.save(layouts.map { layout in
                var seen = Set<String>()
                return WidgetPreset(
                    id: layout.id, name: layout.name,
                    accountIDs: layout.accountIDs.map { ids.contains($0) ? kept.id : $0 }
                        .filter { seen.insert($0).inserted })
            })
        }
        for id in ids { try? await ledger.forget(accountID: id) }
    }

    /// Starts a loopback sign-in and returns what the app needs to present it.
    ///
    /// The caller opens `challenge.url` in `ASWebAuthenticationSession` — which presents in
    /// process, so the app stays foregrounded and the listener stays alive — and then calls
    /// `completeLoopbackLogin`.
    public func beginLoopbackLogin(provider: ProviderID) throws -> LoopbackChallenge {
        try LoopbackLogin(provider: provider, httpClient: http, now: now).begin()
    }

    /// Finishes a loopback sign-in from the code the listener received.
    ///
    /// Deliberately takes the code rather than waiting for it: the socket exists only where
    /// `Network` does, so keeping it out of here is what lets everything either side of it be
    /// exercised on Linux.
    @discardableResult
    public func completeLoopbackLogin(
        code: String,
        challenge: LoopbackChallenge
    ) async throws -> ProviderAccount {
        let login = LoopbackLogin(
            provider: challenge.provider, httpClient: http, now: now)
        let credentials = try await login.exchange(code: code, challenge: challenge)
        let profile = try await login.profile(credentials)
        return try await store(profile: profile, credentials: credentials,
                               provider: challenge.provider)
    }

    // MARK: - Spending a reset credit

    /// Spends one Codex reset credit for an account, then refreshes so the screen shows what it
    /// bought.
    ///
    /// The only thing this app does that changes state at a provider. It is therefore never part
    /// of a sync, never retried, and gated here as well as in the UI: the caller's own check can
    /// be stale by the time the tap lands, and a spend the provider refuses still looks to the
    /// user like a credit gone.
    ///
    /// The gate is the APPLICABLE count, not the held one. An account can hold three credits and
    /// be able to apply none of them.
    /// Accounts with a credit spend in flight. See `redeemResetCredit`.
    private var redeeming: Set<String> = []

    @discardableResult
    public func redeemResetCredit(
        accountID: String, beforeServer: (@Sendable ([AccountUsage]) async -> Void)? = nil
    ) async throws -> [AccountUsage] {
        // One spend in flight per account. A redemption is a network round-trip that consumes
        // a real credit, and a button can be tapped twice before the first answer lands; two
        // requests in flight are two credits spent for one reset. The guard lives here, in
        // the actor, rather than only in the button, because the widget and a shortcut can
        // reach this too.
        guard !redeeming.contains(accountID) else { throw ResetCreditError.alreadyRedeeming }
        redeeming.insert(accountID)
        defer { redeeming.remove(accountID) }

        guard let usage = await repository.usage().first(where: { $0.account.id == accountID }),
              // The credential of a synced account is on its server, where nothing may be spent.
              usage.account.provider == .codex, !usage.account.isCliProxy
        else {
            throw ResetCreditError.notAvailable
        }
        guard (usage.snapshot?.spendableResetCredits ?? 0) > 0 else {
            throw ResetCreditError.noneApplicable
        }
        // Renewed if need be, through the same coordinator a sync uses, rather than sent as
        // stored. Loading and sending straight away meant that leaving the app open past the
        // access token's expiry made a perfectly legitimate redemption fail with 401 — with a
        // usable refresh token in the store the whole time. The user was told their credit
        // could not be spent for a reason entirely inside this app, and a spend is exactly the
        // action where that is least acceptable.
        let usable = try await engine.usableCredentials(
            reference: usage.account.credentialReference,
            provider: usage.account.provider.rawValue)

        try await CodexClient(httpClient: http, now: now)
            .redeemResetCredit(credentials: usable, attributes: usage.account.attributes)

        // Refreshed straight away, because the whole point of the spend is the new limit — and
        // because the credit count the screen is showing is now certainly wrong.
        return try await refresh(beforeServer: beforeServer)
    }

    /// Why a redemption did not happen. Deliberately not `ProviderError`: none of these is a
    /// provider fault, and all three are things the user can be told plainly.
    public enum ResetCreditError: Error, LocalizedError, Equatable {
        case notAvailable
        case noneApplicable
        /// A spend for this account is already in flight; the second request is refused.
        case alreadyRedeeming

        public var errorDescription: String? {
            switch self {
            case .notAvailable:
                return "This account cannot use reset credits."
            case .noneApplicable:
                return "No reset credit can be applied to this limit right now."
            case .alreadyRedeeming:
                return "A reset is already being requested for this account."
            }
        }
    }

    // MARK: - Credits

    public func credits() async -> [CreditEntry] {
        await creditRepository.entries()
    }

    /// The credits, or the reason the credit register could not be read.
    public func checkedCredits() async throws -> [CreditEntry] {
        try await creditRepository.checkedEntries()
    }

    /// Proves a pasted key against the provider, then stores the key and the account.
    ///
    /// Nothing is saved when the provider refuses the key, so a wrong key leaves no row and no
    /// keychain item. The key lives only in the keychain; the account file names it by
    /// reference. Pasting the same key again for the same region and team updates the same
    /// account; for another team it is another account.
    @discardableResult
    public func addCreditAccount(
        provider: CreditProviderID,
        key: String,
        label: String? = nil,
        region: ProviderRegion? = nil,
        teamID: String? = nil,
        lowThreshold: Decimal? = nil
    ) async throws -> CreditAccount {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let client = creditProviders[provider] else { throw CreditError.noKey }

        var attributes: [String: String] = [:]
        if provider.hasRegion {
            attributes[CreditAccount.regionKey] = (region ?? .intl).rawValue
        }
        if provider.acceptsTeamID {
            let typed = teamID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            if let typed {
                attributes[CreditAccount.teamIDKey] = typed
            } else if provider == .xai {
                // A team-scoped xAI key names its team; asking the user for it would be a needless
                // step. Resolving also proves the key, so a rejected one stops here. Vercel's team
                // id stays the user's choice — its key already names its team, and no Vercel key is
                // sent to x.ai's management API.
                guard let xai = client as? XaiCreditClient else { throw CreditError.teamIDRequired }
                let resolved = try await xai.resolveTeamID(key: trimmed)
                guard let resolved else { throw CreditError.teamIDRequired }
                attributes[CreditAccount.teamIDKey] = resolved
            }
        }
        if let lowThreshold, lowThreshold > 0 {
            attributes[CreditAccount.lowThresholdKey] = "\(lowThreshold)"
        }

        // Throws if the key is unusable, which is the point of doing it first.
        let balances = try await client.fetchBalances(key: trimmed, attributes: attributes)

        // Keep the network check outside the queue, but decide whether this is a reconnect
        // inside it: a deletion can complete while the provider is answering.
        await acquireDelivery()
        defer { releaseDelivery() }
        try Task.checkCancellation()
        let computed = CreditAccount.accountID(
            provider: provider, key: trimmed, region: provider.hasRegion ? (region ?? .intl) : .intl,
            teamID: attributes[CreditAccount.teamIDKey])
        // An account added before the region and the team counted is filed under the key's FNV-1a
        // digest alone. When its own region and team give this id it is this account: it keeps
        // its id, so its keychain item, widget selections and place in the list stay where they
        // are. One that reads another team stays apart.
        let legacyID = "credit-\(provider.rawValue)-\(Self.pastedKeyIdentity(trimmed))"
        let stored = try await checkedCredits()
        let existing = (stored.first { $0.id == computed } ?? stored.first {
            let account = $0.account
            return account.id == legacyID
                && CreditAccount.accountID(provider: provider, key: trimmed, region: account.region, teamID: account.teamID) == computed
        })?.account
        let id = existing?.id ?? computed
        let reference = existing?.credentialReference ?? "credit:\(id)"
        if lowThreshold == nil, let storedThreshold = existing?.attributes[CreditAccount.lowThresholdKey] {
            attributes[CreditAccount.lowThresholdKey] = storedThreshold
        }
        // A crash after deleting the row may have left an id-based override. Do not make a
        // new account visible until that override is gone. Reconnects keep their settings.
        if existing == nil { try await settingsStore.forgetCredit(id) }
        try Task.checkCancellation()
        try await credentials.save(
            OAuthCredentials(accessToken: trimmed, refreshToken: nil, idToken: nil, expiresAt: nil, providerData: [:]),
            reference: reference)
        let account = CreditAccount(
            id: id, provider: provider,
            label: label?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? existing?.label ?? provider.displayName,
            credentialReference: reference, attributes: attributes, createdAt: existing?.createdAt ?? now())
        let placed: CreditAccount
        do {
            placed = try await creditRepository.upsert(
                account, snapshot: CreditSnapshot(accountID: id, balances: balances, fetchedAt: now()))
        } catch {
            if existing == nil { try? await credentials.delete(reference: reference) }
            throw error
        }
        await publishCurrent()
        return placed
    }

    /// Renames an account and sets its own low-balance figure (nil restores the default).
    public func updateCreditAccount(id: String, label: String, lowThreshold: Decimal?) async throws {
        await acquireDelivery()
        defer { releaseDelivery() }
        guard let account = try await checkedCredits().first(where: { $0.id == id })?.account else { return }
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? account.provider.displayName
        try await creditRepository.upsert(account.with(label: name, lowThreshold: lowThreshold.flatMap { $0 > 0 ? $0 : nil }))
        await publishCurrent()
    }

    /// Forgets a credit account. The key goes first: a failure leaves the row visible and
    /// retryable, where the other order could strand a key nothing references.
    public func removeCreditAccount(id: String) async throws {
        await acquireDelivery()
        defer { releaseDelivery() }
        if let account = try await checkedCredits().first(where: { $0.id == id })?.account {
            try await credentials.delete(reference: account.credentialReference)
        }
        try await creditRepository.remove(id: id)
        try? await settingsStore.forgetCredit(id)
        try? await ledger.forget(accountID: "credit:\(id)")
        await publishCurrent()
    }

    /// The app also applies this to pending edits, so a later save cannot reinstate the pin or rule.
    public static func forgettingCredit(_ accountID: String, in settings: AppSettings) -> AppSettings {
        var kept = settings
        if PinnedAccounts.creditKey(kept.lockScreenCreditKey, belongsTo: accountID) {
            kept.lockScreenCreditKey = nil
        }
        kept.notifications.alertPolicy.accountOverrides["credit:\(accountID)"] = nil
        return kept
    }

    // MARK: - Settings

    public func settings() async -> AppSettings {
        await settingsStore.settings()
    }

    /// The settings, or the reason the file could not be read.
    public func checkedSettings() async throws -> AppSettings {
        try await settingsStore.checkedSettings()
    }

    /// The register and the flag live in separate files. Write the order first, so that a
    /// failure cannot enable manual order with a list the user never chose.
    public func saveOverviewOrder(_ order: OverviewOrder) async throws {
        await cliProxySync.changes.acquire()
        defer { cliProxySync.changes.release() }
        let previous: [String]?
        switch order {
        case .manual(let ids): previous = try await repository.reorder(ids: ids)
        case .automatic: previous = nil
        }
        do {
            try await settingsStore.setManualOrder(order.isManual)
        } catch {
            if let previous { try await repository.reorder(ids: previous) }
            throw error
        }
        await publishCurrent()
    }

    /// Stores the user's choices and reports what was actually stored, since the sync interval
    /// is floored at what the platform will honour.
    @discardableResult
    public func save(settings: AppSettings) async throws -> AppSettings {
        let stored = try await settingsStore.save(settings)
        await publishCurrent()
        return stored
    }

    // MARK: - Notifications

    /// Decides what to say about the current usage, and claims it before anybody says it.
    ///
    /// Returns only the edges not previously delivered, then the standing findings (an expired
    /// sign-in, available reset credits) that are new or reworded since the last call, so the
    /// caller can post every event it receives without deduplicating anything itself. Each
    /// event's key is the notification identifier: a reworded standing finding replaces the one
    /// posted before under the same key. The claim happens here, before the
    /// caller posts: a file write cannot commit atomically with a notification being scheduled,
    /// and losing one alert in that window beats repeating an alert on every sync — which is
    /// what makes people switch notifications off.
    ///
    /// Deliberately separate from `refresh`, because a background refresh and a user pulling to
    /// refresh want the same sync and different notification behaviour, and because a failure to
    /// persist the ledger must not fail the refresh the user is watching.
    ///
    /// `texts` is how the lines are worded: the app passes its catalog-backed implementation, and
    /// the default keeps every context-free caller on the English the kit shipped with. The
    /// claim does not depend on the wording, so a language change never re-announces an edge.
    public func pendingNotifications(
        texts: any NotificationTexts = EnglishNotificationTexts()
    ) async throws -> [NotificationEvaluator.Event] {
        await acquireDelivery()
        defer { releaseDelivery() }
        return try await claimNotifications(texts: texts, withdraw: nil)
    }

    private func claimNotifications(
        texts: any NotificationTexts, withdraw: (@Sendable (Set<String>) async -> Void)?
    ) async throws -> [NotificationEvaluator.Event] {
        // One ledger step, not evaluate-then-save-then-claim from here. Split across three
        // calls, a failed first write left the ledger's cache advanced and its file not, and
        // the retry read the snapshot as a replay: the transition was consumed and its alert
        // lost. See `NotificationLedger.evaluateAndClaim` for the ordering that closes it.
        //
        // EVERY edge is claimed in there, including the ones carrying no text. A blank line
        // means the evaluator reached a threshold the user has switched off, or a weaker tier
        // consumed by a stronger one — and the claim is what stops it arriving later as a
        // stale alert the moment that setting is switched back on.
        //
        // The deleted ones before the accounts are read: one that is missing there by then is in no
        // later read, so nothing is posted about it again. One that is there as a synced account is
        // about to be deleted or could not be, and stays remembered. One with its own sign-in has
        // come back since.
        let remembered = await ledger.withdrawals
        let register = try? await repository.allUsage()
        let all = register ?? []
        let deleted = register == nil ? [] : remembered.subtracting(all.map(\.account.id))
        let returned = remembered.intersection(all.map(\.account).filter { !$0.isCliProxy }.map(\.id))
        let accounts = all.filter { !$0.account.isCliProxyHidden }.map(AccountSummary.init)
        let hidden = Set(all.map(\.account).filter(\.isCliProxyHidden).map(\.id))
        // Before the claim, which can fail, and also in quiet hours, because it says nothing new.
        if let withdraw, !hidden.isEmpty || !deleted.isEmpty {
            await withdraw(hidden.union(deleted))
        }
        if withdraw != nil { await ledger.didWithdraw(deleted.union(returned)) }
        // An unreadable credit register must neither re-arm low balances nor block usage alerts.
        let credits = try? await checkedCredits()
        let settings = await settingsStore.settings()
        return try await ledger.evaluateAndClaim(
            accounts: accounts, settings: settings.notifications,
            percentDisplay: settings.percentDisplay, texts: texts,
            credits: credits, staleAfter: settings.staleAfter, hidden: hidden)
    }

    // A credit mutation must wait through the post, not just the claim. As in SyncEngine,
    // pass ownership straight to the next waiter across actor suspension points.
    private var deliveryBusy = false
    private var deliveryWaiters: [CheckedContinuation<Void, Never>] = []

    private func acquireDelivery() async {
        if deliveryBusy {
            await withCheckedContinuation { deliveryWaiters.append($0) }
        } else {
            deliveryBusy = true
        }
    }

    private func releaseDelivery() {
        if deliveryWaiters.isEmpty {
            deliveryBusy = false
        } else {
            deliveryWaiters.removeFirst().resume()
        }
    }

    func withNotificationDelivery<T: Sendable>(
        _ operation: @escaping @Sendable (isolated UsageLimitsContainer) async throws -> T
    ) async throws -> T {
        await acquireDelivery()
        defer { releaseDelivery() }
        return try await operation(self)
    }

    /// Claims what is pending and hands it to `post`, one delivery at a time.
    ///
    /// The one path for the foreground and the background pass, from the claim through the post.
    /// Interleaved, the older delivery could post last: a pass holding "1 reset credit
    /// available" suspended while posting, a newer pass claimed and posted "2", and the older
    /// post then replaced it under the same identifier, while the ledger remembered "2" and so
    /// never corrected it.
    ///
    /// `post` returns the events the system refused. Only the standing findings it accepted are
    /// recorded as shown, so a refused one (notifications off) is offered again once they are
    /// back on. A refused edge stays claimed, as every claimed edge does.
    ///
    /// Cancelling the caller cancels its delivery: a background refresh the system has told to
    /// stop claims nothing and reports the cancellation. A batch already claimed is still posted,
    /// since dropping it between the claim and the post would lose it for good, and the
    /// cancellation is reported once it has been.
    ///
    /// `withdraw` gets the ids of the accounts a CLIProxyAPI server disabled or dropped and of its
    /// accounts deleted in the app since the last delivery, if there are any, to take back what is
    /// still shown about them.
    public func deliverNotifications(
        texts: any NotificationTexts = EnglishNotificationTexts(),
        post: @escaping @Sendable ([NotificationEvaluator.Event]) async -> [NotificationEvaluator.Event],
        withdraw: @escaping @Sendable (Set<String>) async -> Void = { _ in }
    ) async throws {
        await acquireDelivery()
        defer { releaseDelivery() }
        let pending = try await claimNotifications(texts: texts, withdraw: withdraw)
        // A ledger write can straddle the start of quiet hours. Edges remain spent;
        // unposted standing findings are not confirmed.
        let policy = await settingsStore.settings().notifications.alertPolicy
        let refused = policy.isQuiet(at: now()) ? pending : await post(pending)
        try? await ledger.confirm(pending.filter { !refused.contains($0) })
        try Task.checkCancellation()
    }

    /// Adds an account or reconnects one. Whether it is new is decided inside the repository's
    /// upsert, which gives a new account a new instance; a pin left for an earlier instance of
    /// the same account (removed while the settings file could not be written) does not name it.
    public func add(_ account: ProviderAccount) async throws {
        try await repository.upsert(account)
        await publishCurrent()
    }

    /// Forgets an account and the credentials behind it.
    ///
    /// The credential is deleted first. If that fails the account stays visible, which is
    /// recoverable; the other order can leave a keychain entry nothing references — invisible,
    /// unreachable, and still granting access to a paid account.
    ///
    /// A synced account has no credential. A record of it is stored first, which keeps the next
    /// pass from adding it again.
    public func remove(id: String) async throws {
        let removed = try await forgetRow(id)

        // Best-effort: a pin left on disk names this instance only, so it never selects the
        // same account added again.
        try? await settingsStore.update { $0 = Self.forgetting(id, pinKey: removed?.pinKey, in: $0) }

        // The ledger is cleared too. Its keys embed the account id, so an account removed and
        // added back under the same id would inherit records saying every one of its edges had
        // already been announced — and go silent while genuinely low. Best-effort: a ledger that
        // will not write must not leave the account half-removed.
        try? await ledger.forget(accountID: id)

        await publishCurrent()
    }

    private func forgetRow(_ id: String) async throws -> ProviderAccount? {
        await cliProxySync.changes.acquire()
        defer { cliProxySync.changes.release() }
        // Also a hidden one: a pass can hide the account between the tap and this lock, and without
        // a record it would return as soon as the server enables it again.
        guard let account = try await repository.allUsage().map(\.account).first(where: { $0.id == id }) else {
            try await repository.remove(id: id)
            return nil
        }
        guard account.isCliProxy else {
            try await credentials.delete(reference: account.credentialReference)
            try await repository.remove(id: id)
            return account
        }
        let record = try await cliProxySync.keepAway(account)
        // Before the row, so that no end of the app can lose it. The next delivery takes back what is
        // shown, after one that is under way has posted.
        await ledger.withdrawLater([id])
        do {
            try await repository.remove(id: id)
        } catch {
            if let record { await cliProxySync.dropRecord(record) }
            throw error
        }
        return account
    }

    /// `settings` without what a removed account left in them: its pin and its mute. Every
    /// other choice stays.
    ///
    /// The mute has to go because ids are `provider:externalAccountID`: the same account signed
    /// in again comes back under this id, and a mute left behind kept it silent although the user
    /// never muted it. `remove(id:)` applies this to the stored settings; the app applies it to
    /// the settings it holds, which may carry edits not saved yet and are saved whole on the next
    /// change, so a copy there still holding the mute would write it back.
    public static func forgetting(
        _ accountID: String, pinKey: String?, in settings: AppSettings
    ) -> AppSettings {
        var kept = settings
        kept.pinnedAccountKeys.removeAll { $0 == pinKey }
        kept.notifications.mutedAccountIDs.remove(accountID)
        kept.notifications.alertPolicy.accountOverrides[accountID] = nil
        return kept
    }

    /// Called once per install, when the app finds no marker of its own in its container.
    ///
    /// Keychain items outlive the app being deleted while everything in the container does not,
    /// so a user who deletes the app to revoke its access and later reinstalls would otherwise
    /// find every paid account still connected, with no sign-in.
    public func purgeCredentialsFromPreviousInstall() async throws {
        try await credentials.removeAll()
    }

    /// Runs the install check, at most once, and waits for any run already under way.
    ///
    /// `purgeCredentialsFromPreviousInstall` existed for a while with no caller at all, which
    /// meant the guarantee above was written down and not implemented: deleting the app and
    /// reinstalling left every account connected. Everything that reads or writes an account
    /// now waits on this, so a purge can never run underneath a login that is already storing
    /// a credential.
    ///
    /// The marker cannot simply mean "purge whenever absent". Every installation that predates
    /// it also lacks one, and treating those as fresh would sign out every existing user on the
    /// upgrade that introduced the marker. An existing `accounts.json` is what tells the two
    /// apart: a container carrying accounts belongs to an install that is already running, so it
    /// adopts the marker without purging. Only a container with neither is genuinely new, and
    /// that is exactly the reinstall case.
    ///
    /// The marker is written after the purge succeeds, never before, so a cleanup interrupted
    /// half way is retried on the next launch rather than recorded as done.
    public func prepareForUse() async throws {
        try await recoverInterruptedBackup()
        if let preparation { return try await preparation.value }
        let serverFile = cliProxySync.store.fileURL
        let task = Task<Void, any Error> { [containerDirectory, credentials, repository] in
            let marker = containerDirectory.appendingPathComponent(Self.installMarkerName)
            let fileManager = FileManager.default

            // `fileExists` and not a read that could throw: an unreadable marker is present,
            // and treating a read failure as absence would purge a working install.
            if fileManager.fileExists(atPath: marker.path) { return }

            let accountsFile = containerDirectory
                .appendingPathComponent(AccountRepository.fileName)
            // The file first, because it answers without decoding; the loaded accounts as a
            // fallback in case a caller pointed the repository at a different name.
            // A server without accounts yet leaves only its own file.
            var isExistingInstall = fileManager.fileExists(atPath: accountsFile.path)
                || fileManager.fileExists(atPath: serverFile.path)
            if !isExistingInstall {
                isExistingInstall = await !repository.accounts().isEmpty
            }

            if !isExistingInstall {
                try await credentials.removeAll()
            }

            try Data().write(to: marker, options: ContainerFile.writingOptions)
        }
        preparation = task
        do {
            try await task.value
        } catch {
            // A failed preparation is not remembered as done: the next launch tries again.
            preparation = nil
            throw error
        }
    }

    /// The empty file whose presence means "this install has already been checked".
    static let installMarkerName = "install-marker"

    private var publicationGeneration = 0

    /// Publishes with the threshold the user's own sync interval implies.
    ///
    /// Read here rather than defaulted, because a fixed hour is wrong at the three-hour interval
    /// the settings screen offers: every snapshot would be older than the threshold before the
    /// next arrived, so every account would read stale permanently and the tile would lead with
    /// whichever healthy account happened to sort first.
    ///
    /// Take the checked read here. An unreadable register must not blank the widget, nor may
    /// an older refresh publish its account order after a drop has already published a new one.
    func publishCurrent() async {
        publicationGeneration += 1
        let generation = publicationGeneration
        let entries = try? await checkedCredits()
        let settings = await settingsStore.settings()
        guard let current = try? await repository.checkedUsage(), generation == publicationGeneration else { return }
        let time = now()
        let credits: [GlanceCredit]
        if let entries {
            credits = GlanceModel.buildCredits(entries, now: time, staleAfter: settings.staleAfter)
        } else {
            switch GlanceSnapshotCodec.loadCredits(fromDirectory: containerDirectory) {
            case .loaded(let previous): credits = previous.credits
            // A corrupt file has no balances to keep, and only this write can replace it.
            case .empty, .missing, .corrupt: credits = []
            case .unreadable: return
            }
        }
        // Cached balances can survive an unreadable register. An unverified account instance
        // must not be put on the Lock Screen.
        let lockScreenCreditID = entries.flatMap {
            PinnedAccounts.resolveCredit(key: settings.lockScreenCreditKey, credits: $0)
        }
        publish(current, credits: credits, lockScreenCreditID: lockScreenCreditID, settings: settings, at: time)
    }

    /// Publishes the register order; widget scopes select from it at their entry date.
    /// Best-effort: failing to update a tile must never fail the refresh the user is watching.
    private func publish(
        _ usage: [AccountUsage], credits: [GlanceCredit], lockScreenCreditID: String?,
        settings: AppSettings, at time: Date
    ) {
        try? GlanceSnapshotCodec.write(
            GlanceModel.build(
                usage, now: time, scope: .allAccounts, staleAfter: settings.staleAfter,
                providerIcons: settings.providerIcons, percentDisplay: settings.percentDisplay,
                accountsManuallyOrdered: settings.accountsManuallyOrdered, statusIconsEnabled: settings.statusIconsEnabled,
                pinnedAccountIDs: PinnedAccounts.resolve(keys: settings.pinnedAccountKeys, accounts: usage.map(\.account)),
                lockScreenCreditID: lockScreenCreditID,
                lockScreenCreditUnavailable: settings.lockScreenCreditKey != nil && lockScreenCreditID == nil)
                .with(credits: credits),
            toDirectory: containerDirectory)

        // Writing the file is only half of it. A widget extension does not watch the container,
        // and WidgetKit reloads a timeline on its own budget — hours apart when nothing asks it
        // otherwise. Without this the tile goes on showing whatever it last rendered however
        // often the app syncs, which is the failure the whole snapshot mechanism exists to
        // avoid. The reload is a request, not a command: WidgetKit still decides when, and
        // throttles an app that asks too often — which is why it is asked exactly once per
        // publish rather than per account.
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }
}

private extension SettingsStore {
    func setManualOrder(_ enabled: Bool) throws {
        var value = try checkedSettings()
        guard value.accountsManuallyOrdered != enabled else { return }
        value.accountsManuallyOrdered = enabled
        try save(value)
    }

    func forgetCredit(_ id: String) throws {
        let current = try checkedSettings()
        let kept = UsageLimitsContainer.forgettingCredit(id, in: current)
        if kept != current { try save(kept) }
    }
}

private extension String {
    /// Nil for a string with nothing in it, so an empty field in a payload is treated as an
    /// absent one rather than as an account named "".
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
