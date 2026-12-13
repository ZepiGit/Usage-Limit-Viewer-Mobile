import Foundation

/// Recovery actions, never server text. A rejected regional credential is not proof of a wrong region.
public enum SignInGuidance: String, Sendable {
    case session, regionalSession, key, regionalKey, accessDenied, regionalDenied, paidPlan
    case approvalDenied, scope, deviceExpired, browserTimeout, creditKey, creditDenied
    case accountScope, billingScope, missingKey, project

    public static func login(_ provider: ProviderID, error: any Error, pastedKey: Bool) -> Self? {
        switch error {
        case ProviderError.unauthorised, HTTPError.status(401, _): return rejected(provider, pastedKey: pastedKey)
        case ProviderError.forbidden, HTTPError.status(403, _): return denied(provider)
        case DeviceLoginError.expired: return .deviceExpired
        case DeviceLoginError.declined(let code), OAuthCallbackError.providerError(let code, _):
            return refused(code)
        case DeviceLoginError.malformedResponse(let detail) where provider == .antigravity &&
            detail.hasPrefix("loadCodeAssist returned no GCP project id."):
            return .project
        default: break
        }
        #if canImport(Network)
        if let listener = error as? LoopbackListener.ListenError {
            switch listener {
            case .timedOut: return .browserTimeout
            case .refused(let message): return stored(provider, message: message)
            case .portUnavailable: return nil
            }
        }
        #endif
        return nil
    }

    public static func stored(_ provider: ProviderID, message: String) -> Self? {
        switch StoredMessage.classify(message) {
        case .signInExpired?, .noCredentials?: return rejected(provider, pastedKey: false)
        case .accessDenied?: return denied(provider)
        case .signInCodeExpired?: return .deviceExpired
        case .signInTimedOut?: return .browserTimeout
        case .signInRefused(let code)?: return refused(code)
        case .antigravityProjectMissing?: return .project
        default: return nil
        }
    }

    private static func refused(_ code: String) -> Self? {
        switch code {
        case "invalid_scope", "insufficient_scope": return .scope
        case "access_denied", "the sign-in was declined": return .approvalDenied
        default: return nil
        }
    }

    private static func rejected(_ provider: ProviderID, pastedKey: Bool) -> Self {
        // Stored Kimi accounts may have used either a device code or a key.
        if provider == .kimi, !pastedKey { return .regionalSession }
        if !ProviderRegion.options(for: provider).isEmpty { return .regionalKey }
        return pastedKey || DeviceLoginSupport.style(for: provider) == .pastedKey ? .key : .session
    }

    private static func denied(_ provider: ProviderID) -> Self {
        if provider == .ccode { return .paidPlan }
        return ProviderRegion.options(for: provider).isEmpty ? .accessDenied : .regionalDenied
    }

    public static func credit(_ provider: CreditProviderID, error: CreditError) -> Self? {
        switch error {
        case .rejected(let status): return rejectedCredit(provider, status: status)
        case .missingScope: return .accountScope
        case .unavailable("no key is stored for this account"): return .missingKey
        default: return nil
        }
    }

    public static func stored(_ provider: CreditProviderID, message: String) -> Self? {
        switch StoredMessage.classify(message) {
        case .keyRejected(let status)?: return rejectedCredit(provider, status: status)
        case .keyLacksAccountScope?: return .accountScope
        case .noBalance("no key is stored for this account")?: return .missingKey
        default: return nil
        }
    }

    private static func rejectedCredit(_ provider: CreditProviderID, status: Int) -> Self? {
        switch status {
        case 401: return provider.hasRegion ? .regionalKey : .creditKey
        case 403:
            switch provider {
            case .deepinfra: return .accountScope
            case .fal: return .billingScope
            case .moonshot: return .regionalDenied
            default: return .creditDenied
            }
        default: return nil
        }
    }
}
