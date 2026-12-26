import Foundation

/// What Settings shows about the CLIProxyAPI server. It never holds the management key or the name
/// of a credential file.
public struct CliProxyState: Sendable, Equatable {
    /// The normalized address, or nil when no server is configured.
    public var address: String?
    /// The last outcome that is stored with the server; nil before the first one.
    public var outcome: CliProxyOutcome?
    public var checkedAt: Date?
    /// Whether requests are held back after a rejected key or during a ban.
    public var held: Bool
    /// Whether the stored key is lost, so that nothing can be sent until it is entered again.
    /// False while the device only cannot open it right now.
    public var keyUnavailable: Bool
    public var accounts: [CliProxyAccountEntry]
    public var unsupported: [CliProxyUnsupportedType]

    public init(
        address: String? = nil, outcome: CliProxyOutcome? = nil, checkedAt: Date? = nil, held: Bool = false,
        keyUnavailable: Bool = false, accounts: [CliProxyAccountEntry] = [], unsupported: [CliProxyUnsupportedType] = []
    ) {
        self.address = address
        self.outcome = outcome
        self.checkedAt = checkedAt
        self.held = held
        self.keyUnavailable = keyUnavailable
        self.accounts = accounts
        self.unsupported = unsupported
    }
}

public struct CliProxyAccountEntry: Sendable, Equatable, Identifiable {
    public enum Status: String, Sendable, CaseIterable {
        case synced
        /// Enabled, but the server needs a new sign-in for it.
        case needsSignIn
        /// Signed in directly in the app, so that sign-in is used.
        case direct
        /// Disabled on the server or no longer listed there; hidden in the app.
        case hidden
        /// Removed in the app; `id` is what `restoreAccount` takes.
        case removed
    }

    public let id: String
    public let provider: ProviderID
    public let maskedEmail: String?
    public let status: Status
    /// The end of an id, only where another entry has the same provider and masked address.
    public let distinction: String?

    public init(id: String, provider: ProviderID, maskedEmail: String?, status: Status, distinction: String? = nil) {
        self.id = id
        self.provider = provider
        self.maskedEmail = maskedEmail
        self.status = status
        self.distinction = distinction
    }

    public var name: String {
        [provider.displayName, maskedEmail, distinction].compactMap { $0 }.joined(separator: " · ")
    }
}

/// Enabled credentials of one type the app cannot read, for example an API key.
public struct CliProxyUnsupportedType: Sendable, Equatable {
    public let type: String
    public let count: Int

    public init(type: String, count: Int) {
        self.type = type
        self.count = count
    }
}

public enum CliProxyConnectResult: Sendable, Equatable {
    /// The address cannot be used; nothing was sent.
    case invalidAddress(CliProxyAddressError)
    /// No key was entered, or the address changed without a new key; nothing was sent.
    case keyMissing
    /// The entered key has a character no request header can carry; nothing was sent.
    case keyInvalid
    /// What the server answered. Address and key are stored only for `complete` and `incomplete`.
    case answered(CliProxyOutcome)
    /// The server accepted the key, but the device could not store it. Nothing changed.
    case storageFailed
}

/// The server answered and stays connected, but this device could not store its accounts. They are
/// as they were, and the next pass tries again.
public struct CliProxyAccountsNotStored: LocalizedError, Equatable {
    public init() {}
    /// Stored text, translated where it is shown.
    public var errorDescription: String? { StoredMessage.cliProxyAccountsNotStoredMessage }
}

/// The only way the app's screens reach the CLIProxyAPI server.
///
/// `connect`, `test` and `restoreAccount` throw `CliProxyAccountsNotStored`.
public protocol CliProxyService: Sendable {
    func state() async -> CliProxyState
    /// With an unchanged address, an empty key or the stored one typed again tests the stored key.
    func connect(address: String, key: String) async throws -> CliProxyConnectResult
    /// Nil when no server is configured.
    func test() async throws -> CliProxyOutcome?
    /// Changes nothing on the server.
    func removeServer() async throws
    func restoreAccount(id: String) async throws
}

extension ProviderAccount {
    /// Whether this account is read through the CLIProxyAPI server instead of its own sign-in.
    public var isCliProxy: Bool { attributes["source"] == "cliproxy" }
}
