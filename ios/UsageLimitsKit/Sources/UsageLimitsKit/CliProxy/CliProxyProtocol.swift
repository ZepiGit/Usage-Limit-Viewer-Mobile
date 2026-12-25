import Foundation

// How answers of a CLIProxyAPI server are read and what may be asked of it. The rules are the
// ones in `shared/test-vectors/cliproxy-responses.json` and `cliproxy-requests.json`; nothing
// here touches the network, the clock or the management key.

// MARK: - Outcomes and sentences

/// What came of one request to the server. The raw values are the names the vector file uses.
public enum CliProxyOutcome: String, Codable, Sendable, CaseIterable {
    /// Of a list request only.
    case complete, incomplete
    /// Of an api-call only: the provider answered, whatever its status.
    case delivered
    case keyRejected, banned, remoteDisabled, blocked, notFound, redirected, serverError, unreachable
    case invalidResponse
    /// Of an api-call only.
    case credentialUnavailable, relayFailed

    /// The sentence for this outcome; nil when there is nothing to report.
    public var message: CliProxyMessage? { CliProxyMessage(rawValue: rawValue) }

    /// Whether an api-call that ended like this says something about the server rather than
    /// about the account, so that no further request may follow in this pass.
    var stopsPass: Bool {
        switch self {
        case .keyRejected, .banned, .remoteDisabled, .blocked, .notFound, .redirected, .serverError, .unreachable:
            return true
        case .complete, .incomplete, .delivered, .invalidResponse, .credentialUnavailable, .relayFailed:
            return false
        }
    }

    /// The outcome the server's own HTTP status decides, or nil for a 200, whose body decides.
    /// A nil status is a transport failure.
    fileprivate static func ofStatus(_ status: Int?, body: Data) -> CliProxyOutcome? {
        guard let status else { return .unreachable }
        switch status {
        case 200: return nil
        case 401: return .keyRejected
        case 403:
            let reason = CliProxyJSON.object(body).flatMap { CliProxyJSON.text($0, "error") }?.lowercased() ?? ""
            if reason.contains("ip banned") { return .banned }
            if reason.contains("remote management disabled") || reason.contains("remote management key not set") {
                return .remoteDisabled
            }
            return .blocked
        case 404: return .notFound
        case 300..<400: return .redirected
        default: return .serverError
        }
    }
}

/// The English sentences the app stores or shows for a CLIProxyAPI server.
///
/// Stored text is never translated; a surface recognises the sentence and translates that. None
/// contains "expired", which the alert code reads as a lost sign-in.
public enum CliProxyMessage: String, Sendable, CaseIterable {
    case keyRejected, banned, remoteDisabled, blocked, notFound, redirected, serverError, unreachable
    case invalidResponse, credentialUnavailable, relayFailed, providerRefused, signInRequired, incomplete

    public var text: String {
        switch self {
        case .keyRejected: return "CLIProxyAPI rejected the management key. Check it in Settings."
        case .banned: return "CLIProxyAPI has blocked this device's address for a while after failed sign-ins."
        case .remoteDisabled:
            return "Remote management is not available in CLIProxyAPI. Check that it is turned on and has a key."
        case .blocked: return "Access to the CLIProxyAPI server was blocked."
        case .notFound: return "No CLIProxyAPI management API was found at this address."
        case .redirected: return "The CLIProxyAPI address redirects elsewhere. Enter the final address in Settings."
        case .serverError: return "The CLIProxyAPI server reported an error."
        case .unreachable: return "The CLIProxyAPI server could not be reached."
        case .invalidResponse: return "The CLIProxyAPI server sent an unexpected answer."
        case .credentialUnavailable: return "CLIProxyAPI could not use its sign-in for this account."
        case .relayFailed: return "CLIProxyAPI could not reach the provider."
        case .providerRefused: return "The provider refused CLIProxyAPI's sign-in for this account."
        case .signInRequired: return "Sign in to this account again in CLIProxyAPI."
        case .incomplete: return "Part of the CLIProxyAPI account list could not be read, so no accounts were hidden."
        }
    }
}

// MARK: - Strict JSON

/// Reads a value only as the type the server wrote. `JSONSupport` accepts a number for a string
/// and the reverse, which suits usage payloads and not answers that decide which account is which.
enum CliProxyJSON {
    static func object(_ body: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }

    /// Trimmed; empty counts as missing.
    static func text(_ source: [String: Any]?, _ name: String) -> String? {
        guard let raw = source?[name] as? String else { return nil }
        let trimmed = CliProxyText.trimmed(raw)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func bool(_ value: Any?) -> Bool? {
        guard let value, JSONSupport.isBooleanLiteral(value) else { return nil }
        return value as? Bool
    }

    static func number(_ value: Any?) -> NSNumber? {
        guard let value, !JSONSupport.isBooleanLiteral(value) else { return nil }
        return value as? NSNumber
    }

    /// A number written without a fraction or an exponent: `200`, not `200.0`.
    static func integer(_ value: Any?) -> Int64? {
        guard let number = Self.number(value) else { return nil }
        let type = String(cString: number.objCType)
        return type == "d" || type == "f" ? nil : number.int64Value
    }
}

// MARK: - The list

/// One credential file of a provider this app can read.
public struct CliProxyCredential: Sendable, Equatable {
    public let id: String
    /// Always known for an enabled credential.
    public let authIndex: String?
    public let provider: ProviderID
    public let email: String?
    /// The `chatgpt_account_id` of a Codex credential.
    public let workspace: String?
    /// The Google project of an Antigravity credential.
    public let project: String?
    /// As the server reports it; the plan formatters turn it into a label.
    public let plan: String?
    public let enabled: Bool
    public let needsSignIn: Bool
}

/// One credential file the app only names in Settings.
public struct CliProxyUnsupportedCredential: Sendable, Equatable {
    public let id: String
    public let type: String
    public let enabled: Bool
}

public enum CliProxyListEntry: Sendable, Equatable {
    case supported(CliProxyCredential)
    case unsupported(CliProxyUnsupportedCredential)
}

/// What a list request came to.
public struct CliProxyListing: Sendable, Equatable {
    public let outcome: CliProxyOutcome
    /// The readable entries in the server's order; nil unless `outcome` is complete or incomplete.
    public let entries: [CliProxyListEntry]?

    public var credentials: [CliProxyCredential] {
        (entries ?? []).compactMap { if case .supported(let credential) = $0 { return credential } else { return nil } }
    }

    public var unsupported: [CliProxyUnsupportedCredential] {
        (entries ?? []).compactMap { if case .unsupported(let credential) = $0 { return credential } else { return nil } }
    }

    /// - Parameter status: the server's HTTP status, nil for a transport failure.
    init(status: Int?, body: Data) {
        if let failure = CliProxyOutcome.ofStatus(status, body: body) {
            outcome = failure
            entries = nil
            return
        }
        guard let object = CliProxyJSON.object(body), let files = object["files"] as? [Any] else {
            outcome = .invalidResponse
            entries = nil
            return
        }

        var complete = true
        if let more = object["has_more"], CliProxyJSON.bool(more) != false { complete = false }
        if let total = object["total"] {
            if let count = CliProxyJSON.number(total)?.doubleValue {
                if count > Double(files.count) { complete = false }
            } else {
                complete = false
            }
        }

        // By bytes: String equality is canonical equivalence, which would join two different ids.
        var seen: Set<[UInt8]> = []
        var readable: [CliProxyListEntry] = []
        for file in files {
            guard let entry = file as? [String: Any],
                  let id = CliProxyJSON.text(entry, "id") ?? CliProxyJSON.text(entry, "name"),
                  seen.insert(Array(id.utf8)).inserted,
                  let parsed = Self.entry(entry, id: id)
            else {
                complete = false
                continue
            }
            readable.append(parsed)
        }
        outcome = complete ? .complete : .incomplete
        entries = readable
    }

    private static func entry(_ entry: [String: Any], id: String) -> CliProxyListEntry? {
        guard let type = (CliProxyJSON.text(entry, "type") ?? CliProxyJSON.text(entry, "provider"))?.lowercased(),
              let disabled = CliProxyJSON.bool(entry["disabled"])
        else { return nil }

        let enabled = !disabled && CliProxyJSON.text(entry, "status")?.lowercased() != "disabled"
        let isAPIKey = CliProxyJSON.text(entry, "account_type")?.lowercased() == "api_key"
        guard !isAPIKey, let provider = supportedProvider(type) else {
            return .unsupported(CliProxyUnsupportedCredential(
                id: id, type: isAPIKey ? type + " (API key)" : type, enabled: enabled))
        }

        let authIndex = CliProxyJSON.text(entry, "auth_index")
        guard authIndex != nil || !enabled else { return nil }

        let claims = provider == .codex ? entry["id_token"] as? [String: Any] : nil
        let plan: String?
        switch provider {
        case .codex: plan = CliProxyJSON.text(claims, "plan_type")
        case .claude:
            plan = CliProxyJSON.text(entry, "rate_limit_tier") ?? CliProxyJSON.text(entry, "organization_type")
        default: plan = nil
        }
        return .supported(CliProxyCredential(
            id: id,
            authIndex: authIndex,
            provider: provider,
            email: CliProxyJSON.text(entry, "email"),
            workspace: CliProxyJSON.text(claims, "chatgpt_account_id"),
            project: provider == .antigravity ? CliProxyJSON.text(entry, "project_id") : nil,
            plan: plan,
            enabled: enabled,
            needsSignIn: CliProxyJSON.bool(entry["requires_sign_in"]) == true))
    }

    private static func supportedProvider(_ type: String) -> ProviderID? {
        switch type {
        case "claude": return .claude
        case "codex": return .codex
        case "xai": return .xai
        case "antigravity": return .antigravity
        default: return nil
        }
    }
}

// MARK: - The call

/// A provider's own answer, as the server passed it on. Prints its status only.
struct CliProxyDelivery: Sendable, Equatable, CustomStringConvertible {
    let status: Int
    /// The first value of each header, untouched, under its lowercased name.
    let headers: [String: String]
    let body: String

    var retryAfter: String? { headers["retry-after"] }
    var description: String { "CliProxyDelivery(status: \(status))" }
}

/// What an api-call came to.
enum CliProxyCallResult: Sendable, Equatable {
    case delivered(CliProxyDelivery)
    /// Any outcome but `delivered`.
    case failed(CliProxyOutcome)

    var outcome: CliProxyOutcome {
        switch self {
        case .delivered: return .delivered
        case .failed(let outcome): return outcome
        }
    }

    /// - Parameter status: the server's own HTTP status, nil for a transport failure.
    init(status: Int?, body: Data) {
        switch status {
        case 400?:
            self = .failed(.credentialUnavailable)
            return
        case .some(500..<600):
            self = .failed(.relayFailed)
            return
        default: break
        }
        if let failure = CliProxyOutcome.ofStatus(status, body: body) {
            self = .failed(failure)
            return
        }
        guard let object = CliProxyJSON.object(body),
              let inner = CliProxyJSON.integer(object["status_code"]), (100...599).contains(inner),
              let text = object["body"] as? String
        else {
            self = .failed(.invalidResponse)
            return
        }
        var headers: [String: String] = [:]
        // Of several spellings of one name the first by bytes that has a value counts.
        for (name, values) in (object["header"] as? [String: Any] ?? [:]).sorted(by: { CliProxyText.precedes($0.key, $1.key) }) {
            guard let first = (values as? [Any])?.first as? String, headers[name.lowercased()] == nil else { continue }
            headers[name.lowercased()] = first
        }
        self = .delivered(CliProxyDelivery(status: Int(inner), headers: headers, body: text))
    }
}

// MARK: - What an account stores

/// What a synced account stores after its part of a pass.
struct CliProxyReading: Sendable, Equatable {
    enum Connection: String, Sendable {
        case reconnectRequired, unchanged, asDirect
    }

    /// Whether anything is written to the account at all.
    let stored: Bool
    /// Nil also when the account is handled like one signed in directly.
    let message: CliProxyMessage?
    let connection: Connection

    /// What is stored without sending anything, or nil if the account's usage is to be asked for.
    static func withoutRequest(needsSignIn: Bool) -> CliProxyReading? {
        needsSignIn
            ? CliProxyReading(stored: true, message: .signInRequired, connection: .reconnectRequired) : nil
    }

    /// - Parameter innerStatus: the provider's status, for a delivered answer.
    static func after(_ outcome: CliProxyOutcome, innerStatus: Int?) -> CliProxyReading {
        switch outcome {
        case .delivered where innerStatus == 401:
            return CliProxyReading(stored: true, message: .providerRefused, connection: .unchanged)
        case .delivered:
            return CliProxyReading(stored: true, message: nil, connection: .asDirect)
        case .credentialUnavailable, .relayFailed, .invalidResponse:
            return CliProxyReading(stored: true, message: outcome.message, connection: .unchanged)
        default:
            return CliProxyReading(stored: false, message: nil, connection: .unchanged)
        }
    }
}

// MARK: - The gate

/// Whether a request may leave the device, given how the last one ended.
enum CliProxyGate {
    enum Trigger: String, Sendable {
        case automatic, manual
        /// The user tests the connection or saves a key.
        case test
    }

    private static let banMinutes = 30

    static func maySend(last: CliProxyOutcome?, minutesSince: Int, trigger: Trigger) -> Bool {
        if trigger == .test { return true }
        switch last {
        case .keyRejected?: return false
        // Negative after the clock was set back; the ban must not last until it catches up.
        case .banned?: return !(0..<banMinutes).contains(minutesSince)
        default: return true
        }
    }

    static func maySend(last: CliProxyOutcome?, at time: Date, now: Date, trigger: Trigger) -> Bool {
        maySend(last: last, minutesSince: minutes(from: time, to: now), trigger: trigger)
    }

    /// Whether `received` takes the place of the stored outcome, with its own time. Several calls
    /// are under way at once, and one that fails later must not lift the hold of a rejected key or
    /// a ban. A newly saved key starts without a stored outcome.
    static func replaces(_ stored: CliProxyOutcome?, minutesSince: Int, with received: CliProxyOutcome) -> Bool {
        // A list that was read proves that the server accepted the key.
        if received == .complete || received == .incomplete { return true }
        guard !maySend(last: stored, minutesSince: minutesSince, trigger: .automatic) else { return true }
        // A repeated rejection is a new check, so it takes the new time.
        return received == .keyRejected || (stored == .banned && received == .banned)
    }

    static func replaces(
        _ stored: CliProxyOutcome?, at time: Date, now: Date, with received: CliProxyOutcome
    ) -> Bool {
        replaces(stored, minutesSince: minutes(from: time, to: now), with: received)
    }

    /// Whole minutes, clamped, because converting a stored time that makes no sense would trap.
    private static func minutes(from time: Date, to now: Date) -> Int {
        Int(min(max((now.timeIntervalSince(time) / 60).rounded(.down), -1), Double(banMinutes)))
    }
}

// MARK: - The allowlist

/// The only requests that may leave the app. Compared by bytes, because String equality is
/// canonical equivalence and the contract says character for character.
enum CliProxyAllowlist {
    /// Stands for the account's token; the server replaces it.
    static let tokenPlaceholder = "$TOKEN$"
    static let authorization = "Bearer " + tokenPlaceholder

    static let management: [(method: String, route: String)] = [
        ("GET", "/credentials"),
        ("POST", "/requests/api-call"),
    ]

    /// Written out instead of taken from `ProviderEndpoints`: a changed endpoint must be refused
    /// until somebody has allowed it here and in the vector file.
    static let upstream: [(provider: ProviderID, method: String, url: String)] = [
        (.claude, "GET", "https://api.anthropic.com/api/oauth/usage"),
        (.claude, "GET", "https://api.anthropic.com/api/oauth/profile"),
        (.codex, "GET", "https://chatgpt.com/backend-api/wham/usage"),
        (.codex, "GET", "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits"),
        (.xai, "GET", "https://cli-chat-proxy.grok.com/v1/billing?format=credits"),
        (.xai, "GET", "https://cli-chat-proxy.grok.com/v1/billing"),
        (.xai, "GET", "https://api.x.ai/v1/me"),
        (.antigravity, "POST", "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary"),
        (.antigravity, "POST", "https://daily-cloudcode-pa.sandbox.googleapis.com/v1internal:retrieveUserQuotaSummary"),
        (.antigravity, "POST", "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary"),
        (.antigravity, "GET", "https://www.googleapis.com/oauth2/v2/userinfo?alt=json"),
    ]

    static func allowsManagement(method: String, route: String) -> Bool {
        management.contains { same($0.method, method) && same($0.route, route) }
    }

    /// Whether `body` is an api-call the app may make for a credential of `provider`.
    static func allowsCall(_ body: [String: Any], provider: ProviderID) -> Bool {
        guard Set(body.keys).isSubset(of: ["auth_index", "method", "url", "header", "data"]),
              let authIndex = body["auth_index"] as? String, !authIndex.isEmpty,
              let method = body["method"] as? String,
              let url = body["url"] as? String,
              let header = body["header"] as? [String: String],
              body["data"] == nil || body["data"] is String,
              !header.keys.contains(where: { $0.lowercased() == "host" })
        else { return false }
        let authorizations = header.filter { $0.key.lowercased() == "authorization" }.values
        guard authorizations.count == 1, authorizations.allSatisfy({ same($0, authorization) }) else { return false }
        // The server puts the token wherever it finds the placeholder, not only in Authorization.
        let others = header.filter { $0.key.lowercased() != "authorization" }
        guard !others.contains(where: { holdsPlaceholder($0.key) || holdsPlaceholder($0.value) }) else { return false }
        if let data = body["data"] as? String {
            guard !same(method, "GET"), !holdsPlaceholder(data) else { return false }
        }
        return upstream.contains { $0.provider == provider && same($0.method, method) && same($0.url, url) }
    }

    /// By bytes, as the server looks for it: a combining mark after the last `$` would hide the
    /// placeholder from a search by Character.
    private static func holdsPlaceholder(_ text: String) -> Bool {
        text.utf8.contains(tokenPlaceholder.utf8)
    }

    private static func same(_ first: String, _ second: String) -> Bool {
        first.utf8.elementsEqual(second.utf8)
    }
}
