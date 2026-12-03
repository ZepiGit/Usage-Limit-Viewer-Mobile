import Foundation

/// Every provider URL, client identifier and request header the app sends, in one place.
///
/// Ported from the Android `ProviderEndpoints.kt`, value for value. These are reverse-engineered
/// from the first-party CLI and desktop clients by way of CLIProxyAPI and its Management Center
/// (see the provider guides under `docs/providers/` and `docs/security.md`). They are
/// **not** a documented third-party API and can change without notice, which is why they are
/// centralised: an upstream change should be a one-file edit on each platform, never a hunt
/// through parsers.
///
/// Nothing here is a secret. The OAuth client IDs are the public identifiers the official
/// clients ship; see `Antigravity.clientSecret` for the one value that needs a caveat.
public enum ProviderEndpoints {

    /// OpenAI Codex / ChatGPT subscription.
    public enum Codex {
        public static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"

        /// Authorization code + PKCE with a loopback redirect — the flow the Codex CLI itself
        /// runs, and the default on both platforms. The client registration pins this exact
        /// redirect, so the app listens on this port just as it does for Claude and
        /// Antigravity. The extra parameters are the ones the first-party client sends; the
        /// authorize page shapes what it shows by them.
        public static let authorizeURL = "https://auth.openai.com/oauth/authorize"
        public static let redirectURI = "http://localhost:1455/auth/callback"
        public static let authorizeScope = "openid profile email offline_access"
        public static let authorizeExtraParameters = [
            "id_token_add_organizations": "true",
            "codex_cli_simplified_flow": "true",
            "originator": "codex_cli_rs",
        ]

        // Device authorization — the fallback when the redirect port is taken. No redirect URI
        // has to be registered and no loopback listener has to run. The provider generates the
        // PKCE pair and returns it with the code, which means PKCE here is not the
        // client-binding guarantee it normally is; that caveat is recorded in the research doc.
        public static let deviceUserCodeURL = "https://auth.openai.com/api/accounts/deviceauth/usercode"
        public static let deviceTokenURL = "https://auth.openai.com/api/accounts/deviceauth/token"
        public static let deviceVerificationURL = "https://auth.openai.com/codex/device"

        /// Redirect the device-issued code must be exchanged against. Never navigated to.
        public static let deviceExchangeRedirectURI = "https://auth.openai.com/deviceauth/callback"

        public static let tokenURL = "https://auth.openai.com/oauth/token"

        public static let usageURL = "https://chatgpt.com/backend-api/wham/usage"
        public static let resetCreditsURL = "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits"
        public static let resetCreditsConsumeURL = "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume"

        /// Identifies the app as a Codex client. The backend varies its response by client, so
        /// this is a compatibility marker rather than an attempt to look like something else.
        public static let userAgent = "codex-tui/0.149.1 (iOS; arm64) UsageLimits"

        /// Sent on the refresh grant only. Neither the device flow nor the code exchange uses it.
        public static let refreshScope = "openid profile email"

        /// Selects the account on the usage and reset-credit calls. Omitted entirely when the
        /// real `chatgpt_account_id` is unknown — a JWT `sub` is a user id, not an account id,
        /// and sending it scopes the response to the wrong account.
        public static let accountIDHeader = "Chatgpt-Account-Id"

        /// Only the reset-credit endpoints take these; the usage endpoint does not.
        public static let resetCreditHeaders = [
            "OpenAI-Beta": "codex-1",
            "Originator": "Codex Desktop",
        ]
    }

    /// Claude / Anthropic subscription.
    public enum Claude {
        public static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
        public static let authorizeURL = "https://claude.ai/oauth/authorize"

        /// Both the code exchange and the refresh go here — `platform.claude.com`, not `api.`.
        public static let tokenURL = "https://platform.claude.com/v1/oauth/token"

        public static let profileURL = "https://api.anthropic.com/api/oauth/profile"
        public static let usageURL = "https://api.anthropic.com/api/oauth/usage"

        /// On iOS this is a custom scheme rather than the loopback URI Android must use:
        /// `ASWebAuthenticationSession` handles the callback in-process, which removes the
        /// pinned-port design and every failure that came with it.
        ///
        /// It must still be registered with the provider to be accepted; until it is, the
        /// loopback URI remains the only value that works, and that is a real open question
        /// for the iOS port rather than a settled detail.
        public static let redirectURI = "http://localhost:54545/callback"
        public static let callbackScheme = "usagelimits"

        public static let scope =
            "user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload"

        public static let betaHeader = "oauth-2025-04-20"

        /// Usage window keys, in display order.
        ///
        /// `iguana_necktie` is upstream's current key for the Fable weekly window — a codename,
        /// not a typo.
        public static let usageWindowKeys: [(key: String, label: String)] = [
            ("five_hour", "5h limit"),
            ("seven_day", "Weekly"),
            ("seven_day_oauth_apps", "Weekly (OAuth apps)"),
            ("seven_day_opus", "Weekly (Opus)"),
            ("seven_day_sonnet", "Weekly (Sonnet)"),
            ("seven_day_cowork", "Weekly (Cowork)"),
            ("iguana_necktie", "Weekly (Fable)"),
        ]
    }

    /// Google Antigravity.
    public enum Antigravity {
        public static let clientID =
            "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"

        /// Google "installed application" client secret.
        ///
        /// Not a confidential credential: RFC 8252 §8.5 and Google's own installed-app
        /// documentation treat it as public, and it ships in the desktop client already. It is
        /// required because Google's token endpoint rejects the exchange without it for this
        /// client type, and the Antigravity quota scopes are bound to this specific client — a
        /// self-registered client cannot reach them. PKCE is what actually protects the flow.
        /// See `docs/security.md` for the full argument and the rejected alternatives.
        public static let clientSecret = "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"

        public static let authEndpoint = "https://accounts.google.com/o/oauth2/v2/auth"
        public static let tokenEndpoint = "https://oauth2.googleapis.com/token"
        public static let userInfoEndpoint = "https://www.googleapis.com/oauth2/v2/userinfo?alt=json"

        public static let redirectURI = "http://localhost:51121/oauth-callback"
        public static let callbackScheme = "usagelimits"

        public static let scopes = [
            "https://www.googleapis.com/auth/cloud-platform",
            "https://www.googleapis.com/auth/userinfo.email",
            "https://www.googleapis.com/auth/userinfo.profile",
            "https://www.googleapis.com/auth/cclog",
            "https://www.googleapis.com/auth/experimentsandconfigs",
        ]

        /// Tried in order. The stable host is first because this call gates account creation.
        public static let loadCodeAssistURLs = [
            "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist",
            "https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist",
        ]

        /// Tried in order until one answers with data. The daily and sandbox hosts are rolled
        /// out ahead of the stable one, and which host serves a given account varies.
        public static let quotaURLs = [
            "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
            "https://daily-cloudcode-pa.sandbox.googleapis.com/v1internal:retrieveUserQuotaSummary",
            "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
        ]

        // Cloud Code gates newer models on the Hub version reported by the public updater manifest.
        public static let hubVersion = "2.25.0"
        public static let userAgent = "antigravity/hub/\(hubVersion) (aidev_client; os_type=darwin; arch=arm64)"

        /// `ideType` selects which product's onboarding record Cloud Code returns.
        /// `IDE_UNSPECIFIED` is the *Gemini Code Assist* value and yields a project carrying
        /// none of the Antigravity quota groups.
        public static let loadCodeAssistMetadata: [String: String] = [
            "ideType": "ANTIGRAVITY",
            "platform": "PLATFORM_UNSPECIFIED",
            "pluginType": "GEMINI",
        ]
    }

    /// xAI / Grok.
    public enum Xai {
        public static let clientID = "b1a00492-073a-47ea-816f-4c329264a828"
        public static let issuer = "https://auth.x.ai"

        /// Endpoints are discovered rather than hardcoded, then validated: HTTPS only, and the
        /// host must be exactly `x.ai` or a dot-anchored `.x.ai` subdomain. The anchor is what
        /// stops `notx.ai` and `x.ai.example.com` passing.
        public static let discoveryURL = "\(issuer)/.well-known/openid-configuration"
        public static let issuerHost = "x.ai"

        public static let scope = "openid profile email offline_access grok-cli:access api:access"
        public static let deviceCodeGrantType = "urn:ietf:params:oauth:grant-type:device_code"

        public static let billingCreditsURL = "https://cli-chat-proxy.grok.com/v1/billing?format=credits"
        public static let billingURL = "https://cli-chat-proxy.grok.com/v1/billing"
        public static let meURL = "https://api.x.ai/v1/me"

        public static let clientVersion = "0.2.91"
        public static let userAgent = "grok-pager/\(clientVersion) grok-shell/\(clientVersion) (ios; aarch64)"

        public static let identityHeaders = [
            "x-xai-token-auth": "xai-grok-cli",
            "x-grok-client-version": clientVersion,
        ]
    }

    /// Kimi Code.
    ///
    /// OAuth, under this app's OWN name. Kimi's device flow uses one public client id for every
    /// program that drives it, and what `api.kimi.com/coding` gates on is the `X-Msh-Platform`
    /// header naming the calling program. Moonshot allowlists third-party programs on request
    /// and forbids exactly one thing: presenting another program's identity. So this app says
    /// who it is, never `kimi_cli`. Until its name is allowlisted the coding API may answer
    /// `403 access_terminated`, and a key from the user's own console stays the other way in.
    /// See docs/providers/kimi.md.
    public enum Kimi {
        /// The public client id every Kimi Code device-flow client presents, on both hosts.
        public static let clientID = "17e5f671-d194-4dfb-9706-5516cb48c098"
        public static let deviceCodeGrantType = "urn:ietf:params:oauth:grant-type:device_code"

        /// One region's hosts. A token or key only works on the host that issued it.
        public struct URLs: Sendable, Equatable {
            public let deviceCodeURL: String
            public let tokenURL: String
            public let usageEndpoint: String
            public let consoleURL: String
        }

        public static let china = URLs(
            deviceCodeURL: "https://auth.kimi.com/api/oauth/device_authorization",
            tokenURL: "https://auth.kimi.com/api/oauth/token",
            usageEndpoint: "https://api.kimi.com/coding/v1/usages",
            consoleURL: "https://www.kimi.com/code/console")
        public static let international = URLs(
            deviceCodeURL: "https://auth.kimi.ai/api/oauth/device_authorization",
            tokenURL: "https://auth.kimi.ai/api/oauth/token",
            usageEndpoint: "https://api.kimi.ai/coding/v1/usages",
            consoleURL: "https://www.kimi.ai/code/console")

        public static func urls(_ region: ProviderRegion) -> URLs {
            region == .intl ? international : china
        }

        /// This app's own name, sent wherever Kimi asks which program is calling.
        public static let platform = "UsageLimits"

        /// Who is calling, truthfully. The version is the app's own, read from its bundle.
        public static var identityHeaders: [String: String] {
            let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
                .flatMap { $0.isEmpty ? nil : $0 } ?? "0"
            return [
                "User-Agent": "\(platform)/\(version) (iOS)",
                "X-Msh-Platform": platform,
                "X-Msh-Version": version,
            ]
        }
    }

    /// Z.ai GLM Coding Plan. Undocumented quota route, API key only. The China service
    /// (open.bigmodel.cn) serves the same path with its own keys. See docs/providers/zai.md.
    public enum Zai {
        public static func usageEndpoint(_ region: ProviderRegion) -> String {
            (region == .cn ? "https://open.bigmodel.cn" : "https://api.z.ai") + "/api/monitor/usage/quota/limit"
        }
        public static func consoleURL(_ region: ProviderRegion) -> String {
            region == .cn
                ? "https://open.bigmodel.cn/usercenter/proj-mgmt/apikeys"
                : "https://z.ai/manage-apikey/apikey-list"
        }
    }

    /// OpenCode Go. Undocumented usage route, API key only. See docs/providers/opencode.md.
    public enum OpenCode {
        public static let usageEndpoint = "https://opencode.ai/zen/go/v1/usage"
        public static let consoleURL = "https://opencode.ai/auth"
    }

    /// Ollama Cloud. Documented at docs.ollama.com/api/balance, API key only. One call serves both
    /// the included-allowance usage windows and the purchased balance. The endpoint allows ten
    /// requests a minute per user, shared across keys and devices, and answers 429 with Retry-After.
    public enum Ollama {
        public static let balanceEndpoint = "https://ollama.com/api/balance"
        public static let consoleURL = "https://ollama.com/settings/keys"
    }

    /// MiniMax Token Plan. The route MiniMax's own CLI reads — `GET {host}/v1/token_plan/remains`
    /// with `Authorization: Bearer <plan key>` and nothing else (MiniMax-AI/cli, commit
    /// ae29aae57b05c2140c7ea6aba0a852763ffe7859: `src/config/schema.ts`, `src/client/endpoints.ts`,
    /// `src/utils/quota.ts`). MiniMax publishes no API-reference page for it.
    ///
    /// The CLI's hosts, from `REGIONS`, are https://api.minimax.io (global) and
    /// https://api.minimax.cn (cn). An unauthenticated research probe on 2026-11-25, sending no
    /// key, got 404 from api.minimax.io for this path while www.minimax.io, www.minimaxi.com and
    /// api.minimaxi.com answered HTTP 200 with `base_resp` 1004, so the hosts below are the ones
    /// the route answers on. No live account was checked. A plan key is region-bound, like Kimi's
    /// and Z.ai's.
    public enum MiniMax {
        public static func usageEndpoint(_ region: ProviderRegion) -> String {
            (region == .cn ? "https://www.minimaxi.com" : "https://www.minimax.io") + "/v1/token_plan/remains"
        }

        /// The platform host; the research evidence named no key page beneath it.
        public static func consoleURL(_ region: ProviderRegion) -> String {
            region == .cn ? "https://platform.minimaxi.com" : "https://platform.minimax.io"
        }
    }

    /// CCode. Documented at https://ccode.si/docs/api: GET /v1/limits and GET /v1/key with the
    /// key as a Bearer token; keys are created at app.ccode.si/keys. The GET routes share 120
    /// requests a minute.
    public enum CCode {
        public static let limitsEndpoint = "https://api.ccode.si/v1/limits"
        public static let keyEndpoint = "https://api.ccode.si/v1/key"
        public static let consoleURL = "https://app.ccode.si/keys"
    }

    /// Devin / Cognition.
    ///
    /// Devin's CLI uses a PKCE authorization-code flow with a loopback callback. The callback
    /// port is part of the URL the browser signs, so the iOS adapter uses a dedicated local port
    /// and includes it in every authorization request. The quota endpoint is a Connect-RPC
    /// method on the Codeium server; the client accepts both its protobuf and JSON encodings.
    public enum Devin {
        public static let appBaseURL = "https://app.devin.ai"
        public static let apiBaseURL = "https://api.devin.ai"
        public static let serverBaseURL = "https://server.codeium.com"
        public static let authorizationURL = "\(appBaseURL)/auth/cli/continue"
        public static let tokenURL = "\(apiBaseURL)/auth/cli/token"
        public static let profileURL = "\(apiBaseURL)/v3/self"
        public static let userStatusURL =
            "\(serverBaseURL)/exa.seat_management_pb.SeatManagementService/GetUserStatus"

        /// Devin accepts a caller-selected loopback port. A fixed port keeps the existing iOS
        /// listener API synchronous while remaining local-only; callers can override it when a
        /// conflict is detected by passing a custom endpoint in tests or a future UI flow.
        public static let callbackPort: UInt16 = 19876
        public static let redirectURI = "http://127.0.0.1:\(callbackPort)/callback"

        public static let userAgent = "UsageLimits/1.0 (iOS)"
        public static let ideName = "chisel"
        public static let ideVersion = "3000.10.21"
        public static let locale = "en"
        public static let sessionTokenPrefix = "devin-session-token$"
        public static let fingerprintHexLength = 732
    }

    /// Meta Muse.
    ///
    /// Meta exposes the Muse CLI sign-in as an RFC 8628 device grant. The access token returned
    /// by the device token endpoint is a DCA token; the `muse-code/key` call exchanges it for the
    /// LLM key and returns the subscription/quota metadata used by the app.
    public enum Meta {
        public static let clientID = "1031625952748946"
        public static let authHost = "https://auth.meta.com"
        public static let deviceAuthorizationURL = "\(authHost)/oidc/device/authorization/"
        public static let deviceTokenURL = "\(authHost)/oidc/device/token/"
        public static let deviceVerificationURL = "\(authHost)/device"
        public static let deviceCodeGrantType =
            "urn:ietf:params:oauth:grant-type:device_code"

        public static let keyURL = "https://api.meta.ai/muse-code/key"
        public static let apiBaseURL = "https://api.meta.ai/v1"
        public static let userAgent = "muse-code/1.0.2"
        public static let apiVersion = "1.0.0"
    }

    /// Prepaid balance endpoints (the Credit Viewer). Documented where the provider documents
    /// them; none is reverse-engineered. See docs/credits.md.
    public enum Credits {
        public static let openRouterCredits = "https://openrouter.ai/api/v1/credits"
        public static let openRouterKey = "https://openrouter.ai/api/v1/key"
        public static let deepSeekBalance = "https://api.deepseek.com/user/balance"
        /// A key from one host answers 401 on the other, so the region picks the host.
        public static func moonshotBalance(_ region: ProviderRegion) -> String {
            (region == .cn ? "https://api.moonshot.cn" : "https://api.moonshot.ai") + "/v1/users/me/balance"
        }
        public static let xaiValidation = "https://management-api.x.ai/auth/management-keys/validation"
        public static func xaiBalance(teamID: String) -> String {
            // Typed by the user, so it cannot be trusted to be a path segment.
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-_.")
            let segment = teamID.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            return "https://management-api.x.ai/v1/billing/teams/\(segment)/prepaid/balance"
        }
        public static let falBilling = "https://api.fal.ai/v1/account/billing?expand=credits"
        public static let novitaBalance = "https://api.novita.ai/openapi/v1/billing/balance/detail"
        /// A management key, not an inference key; the wallet is what one account holds.
        public static let tokenRouterWallet = "https://api.tokenrouter.com/api/management/self/wallet"
        public static let vercelCredits = "https://ai-gateway.vercel.sh/v1/credits"

        /// The gateway's credits call names no team in its documentation: the key is the team, and
        /// `teamId` is documented only for the API-key management calls on api.vercel.com. A team id
        /// the account stores is still sent, as the spec asks, and only when one is stored.
        public static func vercelCredits(teamID: String?) -> String {
            let base = "https://ai-gateway.vercel.sh/v1/credits"
            guard let teamID, !teamID.isEmpty else { return base }
            // Typed by the user, so it cannot be trusted to be a query value.
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-_.~")
            let query = teamID.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            return "\(base)?teamId=\(query)"
        }

        /// The billing checklist is opt-in, so the balance is only there when it is asked for.
        public static let deepInfraMe = "https://api.deepinfra.com/v1/me?checklist=true"

        /// The same call the Ollama Cloud usage account reads; `purchased` is the money.
        public static let ollamaBalance = Ollama.balanceEndpoint
    }

    /// Where the user creates the key or signs in for a provider, or nil if it has no console.
    public static func consoleURL(for provider: ProviderID, region: ProviderRegion) -> String? {
        switch provider {
        case .kimi: return Kimi.urls(region).consoleURL
        case .zai: return Zai.consoleURL(region)
        case .opencode: return OpenCode.consoleURL
        case .ollama: return Ollama.consoleURL
        case .minimax: return MiniMax.consoleURL(region)
        case .ccode: return CCode.consoleURL
        default: return nil
        }
    }
}
