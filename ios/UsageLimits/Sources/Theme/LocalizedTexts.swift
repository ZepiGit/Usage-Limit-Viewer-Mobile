import Foundation
import UsageLimitsKit

// Lives in Theme because the widget target compiles that folder too, and a widget says the same
// words as the app. Both targets therefore carry `Localizable.xcstrings`; see project.yml.
//
// Keys are the English text. A built sentence is looked up whole, with its pieces as
// placeholders, so a language can move them: `"\(name) · \(label): ..."` is one key, not a
// concatenation of words.

/// `Countdown`'s words from the catalog. The kit supplies the arithmetic; see `CountdownTexts`.
struct LocalizedCountdownTexts: CountdownTexts {

    func now() -> String { String(localized: "now") }
    func daysHours(days: Int, hours: Int) -> String { String(localized: "\(days)d \(hours)h") }
    func days(_ days: Int) -> String { String(localized: "\(days)d") }
    func hoursMinutes(hours: Int, minutes: Int) -> String { String(localized: "\(hours)h \(minutes)m") }
    func hours(_ hours: Int) -> String { String(localized: "\(hours)h") }
    func minutes(_ minutes: Int) -> String { String(localized: "\(minutes)m") }
    func underOneMinute() -> String { String(localized: "<1m") }
    func resetsIn(duration: String) -> String { String(localized: "Resets in \(duration)") }
    func resetPending() -> String { String(localized: "Reset · refresh pending") }
    func resetsAt(stamp: String) -> String { String(localized: "Resets \(stamp)") }
    func asOf(stamp: String) -> String { String(localized: "As of \(stamp)") }
    func latestUpdate(stamp: String) -> String { String(localized: "Latest update \(stamp)") }
    func updatedJustNow() -> String { String(localized: "Updated just now") }
    func updatedAgo(duration: String) -> String { String(localized: "Updated \(duration) ago") }
}

/// The notification sentences from the catalog. The evaluator decides what is true; see
/// `NotificationTexts`.
///
/// The thresholds in the wording ("20%") are the evaluator's constants and are part of the
/// sentence, as on Android.
struct LocalizedNotificationTexts: NotificationTexts {

    var countdown: any CountdownTexts { LocalizedCountdownTexts() }

    func windowLabel(_ label: String, category: WindowCategory, scope: UsageScope) -> String {
        DisplayText.windowLabel(label, category: category, scope: scope)
    }

    func warning(name: String, label: String, mode: PercentDisplay) -> String {
        switch mode {
        case .left: return String(localized: "\(name) · \(label): less than 20% remaining")
        case .used: return String(localized: "\(name) · \(label): more than 80% used")
        }
    }

    func critical(name: String, label: String, mode: PercentDisplay) -> String {
        switch mode {
        case .left: return String(localized: "\(name) · \(label): less than 10% remaining")
        case .used: return String(localized: "\(name) · \(label): more than 90% used")
        }
    }

    func exhausted(name: String, label: String) -> String {
        String(localized: "\(name) · \(label) exhausted")
    }

    func resetApproaching(name: String, label: String, minutes: Int) -> String {
        // The plural lives in its own key and the sentence takes it as a piece, because a key
        // with two kinds of argument cannot vary by the count alone without substitutions.
        let amount = String(localized: "about \(minutes) minutes")
        return String(localized: "\(name) · \(label) resets in \(amount)")
    }

    func creditExpiring(name: String, duration: String) -> String {
        String(localized: "\(name) · a reset credit expires in \(duration)")
    }

    func creditsAvailable(name: String, count: Int) -> String {
        let amount = String(localized: "\(count) reset credits available")
        return String(localized: "\(name) · \(amount)")
    }

    func lowCredit(name: String) -> String {
        String(localized: "\(name) · prepaid balance is low")
    }

    func needsReconnect(name: String) -> String {
        String(localized: "\(name) needs to be reconnected")
    }

    func needsServerSignIn(name: String) -> String {
        String(localized: "\(name) needs a new sign-in in CLIProxyAPI")
    }
}

/// The kit's spoken ring wording uses the app's catalog-backed `PercentText`.
struct LocalizedPercentTexts: PercentTexts {

    func withSign(_ token: String) -> String { PercentText.figure(token: token) }
    func spoken(_ figure: String, _ mode: PercentDisplay) -> String { PercentText.spoken(figure, mode) }
}

struct LocalizedPinnedAccountTexts: PinnedAccountTexts {
    var error: String { String(localized: "Error") }
    var signInExpired: String { String(localized: "Sign-in expired") }
    var signInNeeded: String { String(localized: "Sign-in needed") }
    var exhausted: String { String(localized: "Exhausted") }
    var unknown: String { String(localized: "Unknown") }
    var outdated: String { String(localized: "Stale") }

    func sideWord(_ mode: PercentDisplay) -> String { PercentText.sideWord(mode) }
    func account(number: Int) -> String { String(localized: "Account \(number)") }

    func withSign(_ token: String) -> String { PercentText.figure(token: token) }
    func spoken(_ figure: String, _ mode: PercentDisplay) -> String { PercentText.spoken(figure, mode) }
}

/// The page the sign-in leaves in the browser, from the catalog. The kit's `LoopbackListener`
/// serves it and has no bundle of its own; see `LoopbackPageTexts`.
///
/// The three refusal sentences share their keys with the same sentences `DisplayText.stored`
/// shows in the app, so the browser and the sheet say the same thing.
struct LocalizedLoopbackPageTexts: LoopbackPageTexts {

    func signedIn() -> String { String(localized: "Signed in") }
    func signInFailed() -> String { String(localized: "Sign-in failed") }
    func closeThisPage() -> String { String(localized: "You can close this page and return to Usage Limits.") }
    func nothingToSee() -> String { String(localized: "Nothing to see here.") }

    func providerRefused(reason: String) -> String {
        String(localized: "The provider refused the sign-in (\(reason)).")
    }

    func noAuthorisationCode() -> String {
        String(localized: "The sign-in came back without an authorisation code.")
    }

    func signInUnreadable() -> String { String(localized: "The sign-in could not be read.") }
}

/// Words for what the kit stores or names in English, read at the display.
///
/// Every function matches the English text exactly and returns anything it does not recognise
/// untouched, so a provider's own wording, a label from a later build and text that is already
/// translated all pass through. The stored text itself is never rewritten.
enum DisplayText {

    /// A failure or status line the kit wrote, in the current language, part by part.
    static func stored(_ message: String) -> String {
        StoredMessage.display(message) { known in word(for: known) }
    }

    /// What a failed credit add, edit or removal says. Foundation has no sentence for an
    /// unreadable credit register and would show the Swift type name instead.
    static func creditFailure(_ error: Error) -> String {
        error is AccountStoreError
            ? String(localized: "The balances stored on this device could not be read. Try again.")
            : error.localizedDescription
    }

    /// One of the kit's own sentences in the current language.
    private static func word(for known: StoredMessage) -> String {
        switch known {
        case .signInExpired:
            return String(localized: "Sign-in expired — reconnect this account")
        case .accessDenied:
            return String(localized: "Access denied for this account")
        case .someUsageUnreadable:
            return String(localized: "Some usage data could not be read")
        case .someBillingNotUpdated:
            return String(localized: "Some billing data could not be updated")
        case .billingRejectedAuthentication:
            return String(localized: "One billing view rejected authentication; some usage could not be refreshed.")
        case .providerBlockDespiteQuota:
            return String(localized: "Provider reports a block despite remaining quota")
        case .restricted(let labels):
            return String(localized: "Restricted: \(labels)")
        case .malformedResponse(let detail):
            return String(localized: "The provider answered in a shape this app does not understand (\(detail)).")
        case .noUsage(let detail):
            return String(localized: "No usage could be read (\(detail)).")
        case .rateLimited(let trailingStatus):
            let pause = String(localized: "Rate limited. Automatic refresh is paused. Refresh manually to try now.")
            return trailingStatus.map { pause + " · " + stored($0) } ?? pause
        case .rateLimitRequest, .rateLimitRequestWithStatus:
            let request = String(localized: "Rate limited. Try again later.")
            if case .rateLimitRequestWithStatus(let trailingStatus) = known {
                return request + " · " + stored(trailingStatus)
            }
            return request
        case .noCredentials:
            return String(localized: "No credentials are stored for the account.")
        case .signInRefused(let reason):
            return String(localized: "The provider refused the sign-in (\(reason)).")
        case .signInWithoutCode:
            return String(localized: "The sign-in came back without an authorisation code.")
        case .signInUnreadable:
            return String(localized: "The sign-in could not be read.")
        case .signInCodeExpired:
            return String(localized: "The sign-in code expired before it was approved.")
        case .signInTimedOut:
            return String(localized: "The sign-in was not completed in time.")
        case .portInUse(let port):
            return String(localized: "Port \(port) is in use, so the sign-in cannot be received. Close whatever is using it and try again.")
        case .antigravityProjectMissing:
            // The advice is the detail of the malformed-response sentence, so it keeps that frame.
            let advice = String(localized: "loadCodeAssist returned no GCP project id. If this account has never used Antigravity, sign in to the desktop client once to provision it, then add it here.")
            return String(localized: "The provider answered in a shape this app does not understand (\(advice)).")
        case .signInAmbiguous:
            return String(localized: "This account cannot be told apart from another one that is already here. Nothing was changed.")
        case .noKeyEntered:
            return String(localized: "No key was entered.")
        case .keyRejected(let status):
            return String(localized: "The key was rejected (HTTP \(status)). Check that it is the right kind of key.")
        case .noBalance(let detail):
            return String(localized: "No balance could be read (\(detail)).")
        case .xaiNoPrepaidBalance:
            return String(localized: "xAI has no prepaid balance for this team (HTTP 404). Check the team id, and that the team prepays.")
        case .xaiTeamRequired:
            return String(localized: "This xAI key is not tied to one team. Enter the team id from console.x.ai.")
        case .vercelTeamRequired:
            return String(localized: "Vercel refused this key (HTTP 403). Enter the team id the key belongs to.")
        case .keyLacksAccountScope:
            return String(localized: "This key lacks the account:read scope.")
        case .providerUnreachable:
            return String(localized: "The provider could not be reached.")
        case .keyUnreadable:
            return String(localized: "The key could not be read from the keychain.")
        case .resetCreditsUnavailable:
            return String(localized: "This account cannot use reset credits.")
        case .noResetCreditApplicable:
            return String(localized: "No reset credit can be applied to this limit right now.")
        case .resetAlreadyRequested:
            return String(localized: "A reset is already being requested for this account.")
        case .accountNamesNoProvider:
            return String(localized: "The account does not name a provider.")
        case .providerNotRegistered(let id):
            return String(localized: "No provider is registered for provider id \"\(id)\".")
        case .cliProxy(let message):
            return cliProxy(message)
        case .cliProxyKeyUnreadable:
            return String(localized: "The stored key could not be read. Enter it again.")
        case .cliProxyAccountsNotStored:
            return String(localized: "The CLIProxyAPI server answered, but this device could not store its accounts. Refresh to try again.")
        }
    }

    static func cliProxy(_ message: CliProxyMessage) -> String {
        switch message {
        case .keyRejected:
            return String(localized: "CLIProxyAPI rejected the management key. Check it in Settings.")
        case .banned:
            return String(localized: "CLIProxyAPI has blocked this device's address for a while after failed sign-ins.")
        case .remoteDisabled:
            return String(localized: "Remote management is not available in CLIProxyAPI. Check that it is turned on and has a key.")
        case .blocked:
            return String(localized: "Access to the CLIProxyAPI server was blocked.")
        case .notFound:
            return String(localized: "No CLIProxyAPI management API was found at this address.")
        case .redirected:
            return String(localized: "The CLIProxyAPI address redirects elsewhere. Enter the final address in Settings.")
        case .serverError:
            return String(localized: "The CLIProxyAPI server reported an error.")
        case .unreachable:
            return String(localized: "The CLIProxyAPI server could not be reached.")
        case .invalidResponse:
            return String(localized: "The CLIProxyAPI server sent an unexpected answer.")
        case .credentialUnavailable:
            return String(localized: "CLIProxyAPI could not use its sign-in for this account.")
        case .relayFailed:
            return String(localized: "CLIProxyAPI could not reach the provider.")
        case .providerRefused:
            return String(localized: "The provider refused CLIProxyAPI's sign-in for this account.")
        case .signInRequired:
            return String(localized: "Sign in to this account again in CLIProxyAPI.")
        case .incomplete:
            return String(localized: "Part of the CLIProxyAPI account list could not be read, so no accounts were hidden.")
        case .projectMissing:
            return String(localized: "CLIProxyAPI has no Google project for this account yet. Use the account there once, then refresh.")
        }
    }

    /// The short mark of an account whose sign-in no longer works. One that is read through
    /// CLIProxyAPI cannot be reconnected in the app.
    static func reconnect(signInOnServer: Bool) -> String {
        signInOnServer ? String(localized: "Sign-in needed") : String(localized: "Reconnect")
    }

    /// The state of a choice, for VoiceOver.
    static func selection(_ selected: Bool) -> String {
        selected ? String(localized: "Selected") : String(localized: "Not selected")
    }

    /// The horizons the app itself names. A model-scoped window ("Weekly (Opus)") and any
    /// other label is the provider's and stays as it is, as on Android. Ollama adds two labels of
    /// its own whose duration the vendor does not state — "Session" (a legacy limit) and
    /// "Included allowance" (the plan's own reset period) — and those are translated for the same
    /// reason.
    static func windowLabel(_ label: String, category: WindowCategory, scope: UsageScope = .global) -> String {
        guard scope == .global else { return label }
        switch (category, label) {
        case (.fiveHour, "5h limit"): return String(localized: "5h limit")
        case (.weekly, "Weekly"): return String(localized: "Weekly")
        case (.monthly, "Monthly"): return String(localized: "Monthly")
        case (.other, "Session"): return String(localized: "Session")
        case (.other, "Included allowance"): return String(localized: "Included allowance")
        default: return label
        }
    }

    /// The balance labels the credit parsers write.
    static func creditBalanceLabel(_ label: String) -> String {
        switch label {
        case "Key limit": return String(localized: "Key limit")
        case "Daily key limit": return String(localized: "Daily key limit")
        case "Weekly key limit": return String(localized: "Weekly key limit")
        case "Monthly key limit": return String(localized: "Monthly key limit")
        case "No limit": return String(localized: "No limit")
        case "Unavailable": return String(localized: "Unavailable")
        case "Token Pass": return String(localized: "Token Pass")
        case "Prepaid balance": return String(localized: "Prepaid balance")
        case "Purchased": return String(localized: "Purchased")
        default: return label
        }
    }

    /// The lifetime spend a "Used: 4.50" label carries — the figure the parsers write, as a plain
    /// decimal with no currency symbol, so the row can print it in the reader's own money format.
    /// Nil for every other label, which `creditBalanceLabel` then handles.
    static func creditUsedBalanceLabel(_ label: String, currency: String, locale: Locale) -> String? {
        let prefix = "Used: "
        guard label.hasPrefix(prefix) else { return nil }
        let figure = String(label.dropFirst(prefix.count))
        guard figure.range(of: #"^[+-]?[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil,
              let amount = Decimal(string: figure, locale: Locale(identifier: "en_US_POSIX"))
        else { return nil }
        return String(localized: "Used: \(CreditFormat.string(amount, currency: currency, locale: locale))")
    }

    /// The top-up and voucher spend a "Spent: 80.25 top-up, 10 vouchers" label carries — plain
    /// decimals, so the row prints them in the reader's own money format — or nil for any other
    /// label. Never a share: the wallet documents no cap to measure them against.
    static func creditSpentBalanceLabel(_ label: String, currency: String, locale: Locale) -> String? {
        let prefix = "Spent: "
        let suffix = " vouchers"
        guard label.hasPrefix(prefix), label.hasSuffix(suffix), label.count > prefix.count + suffix.count
        else { return nil }
        let figures = label.dropFirst(prefix.count).dropLast(suffix.count)
            .components(separatedBy: " top-up, ")
        guard figures.count == 2 else { return nil }
        let amounts = figures.map { figure -> Decimal? in
            guard figure.range(of: #"^[+-]?[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil
            else { return nil }
            return Decimal(string: figure, locale: Locale(identifier: "en_US_POSIX"))
        }
        guard let topUp = amounts[0], let vouchers = amounts[1] else { return nil }
        return String(localized:
            "Spent: \(CreditFormat.string(topUp, currency: currency, locale: locale)) top-up, \(CreditFormat.string(vouchers, currency: currency, locale: locale)) vouchers")
    }

    /// "Claude · Color": the brand is data and stays, the style word is translated.
    static func providerIconLabel(_ label: String) -> String {
        guard let separator = label.range(of: " · ", options: .backwards) else { return label }
        let brand = String(label[..<separator.lowerBound])
        let style: String
        switch String(label[separator.upperBound...]) {
        case "Color": style = String(localized: "Color")
        case "Monochrome": style = String(localized: "Monochrome")
        case "Wordmark": style = String(localized: "Wordmark")
        default: return label
        }
        return String(localized: "\(brand) · \(style)")
    }

    /// Kimi's and Z.ai's two services.
    static func regionLabel(_ region: ProviderRegion, for provider: ProviderID) -> String {
        switch (provider, region) {
        case (.kimi, .cn): return String(localized: "China (kimi.com)")
        case (.kimi, .intl): return String(localized: "International (kimi.ai)")
        case (.zai, .cn): return String(localized: "China (bigmodel.cn)")
        case (.zai, .intl): return String(localized: "International (z.ai)")
        case (.minimax, .cn): return String(localized: "China (minimaxi.com)")
        case (.minimax, .intl): return String(localized: "International (minimax.io)")
        default: return region.rawValue
        }
    }

    /// Moonshot's two services, as the credit sheet's picker names them.
    static func creditRegionLabel(_ region: ProviderRegion) -> String {
        region == .cn ? String(localized: "China (moonshot.cn, CNY)") : String(localized: "International (moonshot.ai, USD)")
    }

    /// What to paste for a credit provider. Domains and scope names inside are data.
    static func creditKeyHint(_ provider: CreditProviderID) -> String {
        switch provider {
        case .openrouter:
            return String(localized: "Management key for the account balance, or any API key for that key's own limit.")
        case .deepseek: return String(localized: "DeepSeek API key.")
        case .moonshot: return String(localized: "Moonshot platform API key (not a Kimi Code key).")
        case .xai:
            return String(localized: "xAI management key (console.x.ai, Settings, Management Keys), not an inference key.")
        case .fal:
            return String(localized: "fal key with the billing:usage:read scope (the BILLING preset), not an inference key.")
        case .novita: return String(localized: "Novita API key.")
        case .vercelAiGateway:
            return String(localized: "AI Gateway API key (vck_…) or a Vercel access token.")
        case .deepinfra: return String(localized: "DeepInfra API key.")
        case .tokenrouter: return String(localized: "Management key, not an inference key.")
        case .ollama: return String(localized: "Ollama API key (ollama.com/settings/keys).")
        }
    }

    /// When a provider's team id has to be filled in. xAI needs one for a key that names no
    /// team; Vercel's is optional and only narrows a key or token that covers several teams.
    static func creditTeamIDHint(_ provider: CreditProviderID) -> String {
        provider == .xai
            ? String(localized: "Only needed when the key is not tied to one team.")
            : String(localized: "Optional. Your Vercel team ID, needed when the key or token covers several teams.")
    }

    /// Why a credit provider cannot be added.
    static func creditUnavailableReason(_ reason: String) -> String {
        reason == "No balance endpoint for API keys"
            ? String(localized: "No balance endpoint for API keys") : reason
    }
}
