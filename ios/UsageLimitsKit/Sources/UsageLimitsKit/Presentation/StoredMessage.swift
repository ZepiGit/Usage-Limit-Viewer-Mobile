import Foundation

/// The failure and status sentences the kit writes in English and stores with a snapshot.
///
/// They are data: `UsageSnapshot.errorMessage` and `GlanceAccount.statusMessage` carry them, the
/// notification evaluator matches one of them by equality, and a cached file outlives a language
/// change. So the stored text is never translated or rewritten. A surface instead asks what a
/// stored sentence IS here and renders that case in the current language, which reads an old
/// row in the new language and leaves the data untouched.
///
/// Only whole sentences the kit itself produces are recognised, and anything else — a
/// provider's own error text, a sentence from a later build, most joined status lines — is
/// `nil`: the caller shows it exactly as stored. `display` reads a joined status line part by
/// part. Associated values carry what the sentence interpolates (a window list, a diagnostic
/// detail), which is data as well.
///
/// The Android twin is `storedMessageText`, which matches the same sentences by regular
/// expression. A test feeds every producer's real output through `classify`, so rewording a
/// producer without this list fails there instead of silently showing English.
public enum StoredMessage: Sendable, Equatable {
    case signInExpired
    case accessDenied
    case someUsageUnreadable
    case someBillingNotUpdated
    case billingRejectedAuthentication
    case providerBlockDespiteQuota
    /// `labels` is the comma-joined list of window labels as stored.
    case restricted(labels: String)
    case malformedResponse(detail: String)
    case noUsage(detail: String)
    case rateLimited(trailingStatus: String?)
    case rateLimitRequest
    case rateLimitRequestWithStatus(trailingStatus: String)
    case noCredentials

    static let rateLimitedPauseMessage = "Rate limited. Automatic refresh is paused. Refresh manually to try now."
    static let rateLimitedRequestMessage = "Rate limited. Try again later."
    /// A usage read refused with HTTP 403. Android stores the same sentence.
    static let accessDeniedMessage = "Access denied for this account"
    /// `UsageSnapshot.statusMessage` puts this last when a window reports a block it has quota for.
    static let providerBlockMessage = "Provider reports a block despite remaining quota"

    // Sign-in. These are thrown rather than stored, but they reach the same `NoticeLine`s and
    // alerts as a stored status, so the display reads them the same way.

    /// `reason` is the provider's own error code or wording.
    case signInRefused(reason: String)
    case signInWithoutCode
    case signInUnreadable
    case signInCodeExpired
    case signInTimedOut
    case portInUse(port: Int)
    /// Antigravity's project lookup came back empty. Carried by a `malformedResponse` sentence
    /// whose detail is advice the user can act on, so the detail gets a case of its own.
    case antigravityProjectMissing
    /// The account fits several rows, so the sign-in was not stored.
    case signInAmbiguous

    // Credits.
    case noKeyEntered
    case keyRejected(status: Int)
    case noBalance(detail: String)
    case xaiNoPrepaidBalance
    case xaiTeamRequired
    case vercelTeamRequired
    case keyLacksAccountScope
    case providerUnreachable
    case keyUnreadable

    // Spending a reset credit.
    case resetCreditsUnavailable
    case noResetCreditApplicable
    case resetAlreadyRequested

    // Faults the sync engine raises for one account.
    case accountNamesNoProvider
    case providerNotRegistered(id: String)

    /// Any sentence about a CLIProxyAPI server or an account that is read through one.
    case cliProxy(CliProxyMessage)
    /// The management key is lost or the device cannot open it, so nothing was sent.
    case cliProxyKeyUnreadable
    /// The server's list was read, but the device could not store its accounts.
    case cliProxyAccountsNotStored

    static let cliProxyKeyUnreadableMessage = "The stored key could not be read. Enter it again."
    static let cliProxyAccountsNotStoredMessage =
        "The CLIProxyAPI server answered, but this device could not store its accounts. Refresh to try again."

    private static let cliProxyMessages = Dictionary(
        uniqueKeysWithValues: CliProxyMessage.allCases.map { ($0.text, $0) })

    /// What `message` is, or `nil` when it is not one of the kit's own sentences.
    public static func classify(_ message: String) -> StoredMessage? {
        // `meansSignInExpired` is deliberately not used: it also accepts any text containing
        // "expired", which is right for deciding to notify and wrong for deciding to translate.
        if message == NotificationEvaluator.signInExpiredMessage
            || message == legacySignInMessage
        {
            return .signInExpired
        }

        if let throttle = classifyRateLimit(message) { return throttle }
        if let known = cliProxyMessages[message] { return .cliProxy(known) }

        switch message {
        case rateLimitedRequestMessage: return .rateLimitRequest
        case accessDeniedMessage: return .accessDenied
        case "Some usage data could not be read": return .someUsageUnreadable
        case "Some billing data could not be updated": return .someBillingNotUpdated
        case "One billing view rejected authentication; some usage could not be refreshed.":
            return .billingRejectedAuthentication
        case providerBlockMessage: return .providerBlockDespiteQuota
        case "No credentials are stored for the account.": return .noCredentials
        case "The sign-in came back without an authorisation code.": return .signInWithoutCode
        case "The sign-in could not be read.": return .signInUnreadable
        case "The sign-in code expired before it was approved.": return .signInCodeExpired
        case "The sign-in was not completed in time.": return .signInTimedOut
        // Before the general malformed-response match below, which would also take it.
        case antigravityProjectMissingMessage: return .antigravityProjectMissing
        case UsageLimitsContainer.ambiguousSignInMessage: return .signInAmbiguous
        case cliProxyKeyUnreadableMessage: return .cliProxyKeyUnreadable
        case cliProxyAccountsNotStoredMessage: return .cliProxyAccountsNotStored
        case "No key was entered.": return .noKeyEntered
        case "xAI has no prepaid balance for this team (HTTP 404). Check the team id, and that the team prepays.":
            return .xaiNoPrepaidBalance
        case "This xAI key is not tied to one team. Enter the team id from console.x.ai.":
            return .xaiTeamRequired
        case "Vercel refused this key (HTTP 403). Enter the team id the key belongs to.":
            return .vercelTeamRequired
        case "This key lacks the account:read scope.":
            return .keyLacksAccountScope
        case "The provider could not be reached.": return .providerUnreachable
        case "The key could not be read from the keychain.": return .keyUnreadable
        case "This account cannot use reset credits.": return .resetCreditsUnavailable
        case "No reset credit can be applied to this limit right now.": return .noResetCreditApplicable
        case "A reset is already being requested for this account.": return .resetAlreadyRequested
        case "The account does not name a provider.": return .accountNamesNoProvider
        default: break
        }

        if let reason = between(
            message, prefix: "The provider refused the sign-in (", suffix: ").")
        {
            return .signInRefused(reason: reason)
        }
        if let text = between(
            message,
            prefix: "Port ",
            suffix: " is in use, so the sign-in cannot be received. Close whatever is using it and try again."),
           let port = integer(text)
        {
            return .portInUse(port: port)
        }
        if let text = between(
            message,
            prefix: "The key was rejected (HTTP ",
            suffix: "). Check that it is the right kind of key."),
           let status = integer(text)
        {
            return .keyRejected(status: status)
        }
        if let detail = between(message, prefix: "No balance could be read (", suffix: ").") {
            return .noBalance(detail: detail)
        }
        if let id = between(
            message, prefix: "No provider is registered for provider id \"", suffix: "\".")
        {
            return .providerNotRegistered(id: id)
        }
        if let detail = between(
            message,
            prefix: "The provider answered in a shape this app does not understand (",
            suffix: ").")
        {
            return .malformedResponse(detail: detail)
        }
        if let detail = between(message, prefix: "No usage could be read (", suffix: ").") {
            return .noUsage(detail: detail)
        }
        // A restricted list followed by the block sentence is a joined status line; `display`
        // takes the sentence off its end. A window label may itself contain " · ".
        let restrictedPrefix = "Restricted: "
        if message.hasPrefix(restrictedPrefix) {
            let labels = String(message.dropFirst(restrictedPrefix.count))
            if !labels.contains(" · " + providerBlockMessage) {
                return .restricted(labels: labels)
            }
        }
        return nil
    }

    /// `message` as a user reads it: each of the kit's own sentences in it in the words `word`
    /// gives, and everything else — a provider's text, a window label — exactly as stored.
    ///
    /// `UsageSnapshot.statusMessage` joins up to three parts with " · ": a failure, the
    /// restriction the kept reading still shows, and the block warning. Each part is read on its
    /// own. Window labels can hold the separator, so a part is split off only where it is one of
    /// the kit's sentences: the block warning from the end, and from the start a sentence that is
    /// not a restricted list, whose labels could hold the separator too.
    public static func display(_ message: String, word: (StoredMessage) -> String) -> String {
        parts(of: message).map { part in classify(part).map(word) ?? part }.joined(separator: " · ")
    }

    /// Whether a snapshot status is one of the sentences about CLIProxyAPI. It says nothing about
    /// the account: a synced one can store any other sentence too (`ProviderAccount.isCliProxy`).
    static func comesFromCliProxy(_ status: String?) -> Bool {
        guard let status, let first = parts(of: status).first, case .cliProxy? = classify(first) else { return false }
        return true
    }

    /// Splits a snapshot status into one or more sentences without splitting a window label.
    public static func parts(of message: String) -> [String] {
        let blockSuffix = " · " + providerBlockMessage
        if message.hasSuffix(blockSuffix) {
            return parts(of: String(message.dropLast(blockSuffix.count))) + [providerBlockMessage]
        }
        if let separator = message.range(of: " · ") {
            let first = String(message[..<separator.lowerBound])
            switch classify(first) {
            case nil, .restricted?: break
            default: return [first] + parts(of: String(message[separator.upperBound...]))
            }
        }
        return [message]
    }

    // The snapshot puts the failure first. Leave the remainder intact: window labels can contain the separator.
    private static func classifyRateLimit(_ message: String) -> StoredMessage? {
        guard message.hasPrefix(rateLimitedPauseMessage) || message.hasPrefix("No usage could be read (")
            || message.hasPrefix("No balance could be read (") else { return nil }
        let separator = message.range(of: " · ")
        let first = message[..<(separator?.lowerBound ?? message.endIndex)]
        if first == rateLimitedPauseMessage {
            return .rateLimited(trailingStatus: separator.map { String(message[$0.upperBound...]) })
        }
        guard (first.hasPrefix("No usage could be read (") && first.hasSuffix(" is rate limiting this account)."))
            || (first.hasPrefix("No balance could be read (") && first.hasSuffix(" is rate limiting this key)."))
        else { return nil }
        if let separator {
            return .rateLimitRequestWithStatus(trailingStatus: String(message[separator.upperBound...]))
        }
        return .rateLimitRequest
    }

    /// The wording an earlier build stored for the same condition as `signInExpired`.
    private static let legacySignInMessage = "This account needs signing in again."

    /// `LoopbackLogin.resolveProject`'s failure, as `DeviceLoginError.malformedResponse` words it.
    private static let antigravityProjectMissingMessage =
        "The provider answered in a shape this app does not understand "
        + "(loadCodeAssist returned no GCP project id. If this account has never used "
        + "Antigravity, sign in to the desktop client once to provision it, then add it here.)."

    /// Digits only, so "+5" and " 5" are not a port or a status.
    private static func integer(_ text: String) -> Int? {
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isWholeNumber }) else { return nil }
        return Int(text)
    }

    private static func between(_ message: String, prefix: String, suffix: String) -> String? {
        guard message.hasPrefix(prefix), message.hasSuffix(suffix),
              message.count >= prefix.count + suffix.count
        else { return nil }
        return String(message.dropFirst(prefix.count).dropLast(suffix.count))
    }
}
