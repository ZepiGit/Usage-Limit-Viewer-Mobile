import XCTest
@testable import UsageLimitsKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Signing in, which is the step that has to work before anything else in the app means
/// anything.
///
/// Every code and token below is synthetic. The flows are driven through a scripted transport,
/// with a pinned clock so a poll loop does not actually wait.
final class DeviceLoginTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_757_000_000)

    private actor Transport: HTTPTransport {
        private var replies: [(status: Int, body: String)]
        /// Sent with every reply.
        private let headers: [String: String]
        private(set) var requests: [URLRequest] = []

        init(_ replies: [(status: Int, body: String)], headers: [String: String] = [:]) {
            self.replies = replies
            self.headers = headers
        }

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            requests.append(request)
            let reply: (status: Int, body: String)
            switch replies.count {
            case 0: reply = (status: 200, body: "{}")
            case 1: reply = replies[0]
            default: reply = replies.removeFirst()
            }
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://example.invalid")!,
                statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: headers)!
            return (Data(reply.body.utf8), response)
        }
    }

    /// `appRetryBudget` builds the client as the app does, with its default retry budget, so a
    /// test sees requests the app would retry.
    private func client(
        _ replies: [(status: Int, body: String)], headers: [String: String] = [:],
        appRetryBudget: Bool = false
    ) -> (UsageHTTPClient, Transport) {
        let transport = Transport(replies, headers: headers)
        let http = appRetryBudget
            ? UsageHTTPClient(transport: transport, now: { [now] in now })
            : UsageHTTPClient(transport: transport, maxRetries: 0, now: { [now] in now })
        return (http, transport)
    }

    /// A JWT whose payload carries the given claims. Header and signature are placeholders —
    /// nothing here verifies a signature, deliberately and for reasons documented on JWTClaims.
    private func token(_ claims: [String: Any]) throws -> String {
        let payload = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
        let encoded = payload.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "header.\(encoded).signature"
    }

    // MARK: - Which providers can sign in here at all

    func testEveryProviderHasAFlowAndTheRightOne() {
        // All seven can be signed into. Claude and Antigravity redirect to a loopback address,
        // which the app receives itself; the remaining providers use device codes or the Devin
        // loopback flow.
        XCTAssertEqual(DeviceLoginSupport.style(for: .codex), .loopbackRedirect)
        XCTAssertEqual(DeviceLoginSupport.style(for: .xai), .deviceCode)
        XCTAssertEqual(DeviceLoginSupport.style(for: .claude), .loopbackRedirect)
        XCTAssertEqual(DeviceLoginSupport.style(for: .antigravity), .loopbackRedirect)
        XCTAssertEqual(DeviceLoginSupport.style(for: .kimi), .deviceCode)
        XCTAssertEqual(DeviceLoginSupport.style(for: .devin), .loopbackRedirect)
        XCTAssertEqual(DeviceLoginSupport.style(for: .meta), .deviceCode)
        XCTAssertEqual(DeviceLoginSupport.style(for: .zai), .pastedKey)
        XCTAssertEqual(DeviceLoginSupport.style(for: .opencode), .pastedKey)
        XCTAssertEqual(DeviceLoginSupport.style(for: .ollama), .pastedKey)
        XCTAssertEqual(DeviceLoginSupport.style(for: .minimax), .pastedKey)
        XCTAssertEqual(DeviceLoginSupport.style(for: .ccode), .pastedKey)
        XCTAssertTrue(DeviceLoginSupport.acceptsPastedKey(.kimi))
        XCTAssertFalse(DeviceLoginSupport.acceptsPastedKey(.codex))
        XCTAssertEqual(DeviceLoginSupport.supported, ProviderID.allCases)
    }

    func testMetaStartsItsDeviceGrantWithMuseClientID() async throws {
        let (http, transport) = client([(200, #"{"device_code":"dca-device","user_code":"MUSE-1234","verification_uri":"https://auth.meta.com/device","expires_in":900,"interval":5}"#)])
        let challenge = try await MetaDeviceLogin(httpClient: http, now: { [now] in now }).begin()
        XCTAssertEqual(challenge.userCode, "MUSE-1234")
        XCTAssertEqual(challenge.continuation["device_code"], "dca-device")
        XCTAssertEqual(challenge.verificationURI, "https://auth.meta.com/device")
        let sent = await transport.requests
        let request = try XCTUnwrap(sent.first)
        XCTAssertEqual(request.url?.absoluteString, ProviderEndpoints.Meta.deviceAuthorizationURL)
        XCTAssertEqual(
            String(data: request.httpBody ?? Data(), encoding: .utf8),
            "client_id=\(ProviderEndpoints.Meta.clientID)")
    }

    // MARK: - Kimi

    private static let kimiDevice = #"""
    {"device_code":"dev-1","user_code":"KIMI-ABCD","verification_uri":"https://auth.kimi.com/device",
     "verification_uri_complete":"https://auth.kimi.com/device?code=KIMI-ABCD","expires_in":900,"interval":5}
    """#

    func testKimiAsksUnderThisAppsOwnNameNeverTheCLIs() async throws {
        // The identity is the whole point: Moonshot allowlists programs by name and forbids
        // presenting another program's, so every request carries this app's and never kimi_cli.
        let (http, transport) = client([(200, Self.kimiDevice)])

        let challenge = try await KimiDeviceLogin(httpClient: http, now: { [now] in now }).begin()

        XCTAssertEqual(challenge.userCode, "KIMI-ABCD")
        XCTAssertEqual(challenge.verificationURIComplete, "https://auth.kimi.com/device?code=KIMI-ABCD")
        XCTAssertEqual(challenge.pollInterval, 5)
        XCTAssertEqual(challenge.continuation["device_code"], "dev-1")
        let sent = await transport.requests
        let request = try XCTUnwrap(sent.first)
        XCTAssertEqual(request.url?.absoluteString, ProviderEndpoints.Kimi.china.deviceCodeURL)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Msh-Platform"), "UsageLimits")
        XCTAssertTrue(request.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("UsageLimits/") == true)
        XCTAssertFalse(request.value(forHTTPHeaderField: "User-Agent")?.contains("KimiCLI") == true)
        let body = String(data: try XCTUnwrap(request.httpBody), encoding: .utf8) ?? ""
        XCTAssertEqual(body, "client_id=\(ProviderEndpoints.Kimi.clientID)")
    }

    func testKimiKeepsWaitingWhilePendingAndExchangesTheApproval() async throws {
        let (http, transport) = client([
            (200, #"{"error": "authorization_pending"}"#),
            (400, #"{"error": "authorization_pending"}"#),
            (200, #"{"access_token": "acc", "refresh_token": "ref", "expires_in": 3600}"#),
        ])
        let challenge = DeviceLoginChallenge(
            userCode: "KIMI-ABCD", verificationURI: "https://auth.kimi.com/device",
            expiresAt: now.addingTimeInterval(600), pollInterval: 0,
            continuation: ["device_code": "dev-1"])

        let credentials = try await KimiDeviceLogin(httpClient: http, now: { [now] in now })
            .complete(challenge)

        XCTAssertEqual(credentials.accessToken, "acc")
        XCTAssertEqual(credentials.refreshToken, "ref")
        let sent = await transport.requests
        XCTAssertEqual(sent.count, 3)
        let body = String(data: try XCTUnwrap(sent.first?.httpBody), encoding: .utf8) ?? ""
        XCTAssertTrue(body.contains("device_code=dev-1"))
        XCTAssertTrue(body.contains("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code"))
        XCTAssertEqual(sent.first?.value(forHTTPHeaderField: "X-Msh-Platform"), "UsageLimits")
    }

    private actor PollWaits {
        var values: [TimeInterval] = []
        func append(_ seconds: TimeInterval) { values.append(seconds) }
    }

    func testHTTP400SlowDownAppliesToEverySubsequentPoll() async throws {
        for provider in [ProviderID.kimi, .xai] {
            let (http, transport) = client([
                (400, #"{"error":"slow_down"}"#),
                (400, #"{"error":"authorization_pending"}"#),
                (200, #"{"access_token":"synthetic-access"}"#),
            ])
            let waits = PollWaits()
            let challenge = DeviceLoginChallenge(
                userCode: "SYNTHETIC", verificationURI: "https://example.invalid",
                expiresAt: now.addingTimeInterval(60), pollInterval: 5,
                continuation: ["device_code": "synthetic-device", "token_endpoint": "https://auth.x.ai/token"])
            var kimi = KimiDeviceLogin(httpClient: http, now: { [now] in now })
            kimi.waitForPoll = { await waits.append($0) }
            var xai = XaiDeviceLogin(httpClient: http, now: { [now] in now })
            xai.waitForPoll = { await waits.append($0) }
            let login: any DeviceLoginProvider = provider == .kimi ? kimi : xai
            let result = try await login.complete(challenge)
            let delays = await waits.values
            let sent = await transport.requests
            XCTAssertEqual(result.accessToken, "synthetic-access")
            XCTAssertEqual(delays, [10, 10])
            XCTAssertEqual(sent.count, 3)
        }
    }

    func testLongHTTPDeviceErrorsRemainReadableForBothProviders() async throws {
        let description = String(repeating: "synthetic detail ", count: 60)
        for provider in [ProviderID.kimi, .xai] {
            for status in [400, 403] {
                let (http, transport) = client([
                    (status, "{\"error\":\"slow_down\",\"error_description\":\"\(description)\"}"),
                    (status, "{\"error\":\"authorization_pending\",\"error_description\":\"\(description)\"}"),
                    (200, #"{"access_token":"synthetic-access"}"#),
                ])
                let waits = PollWaits()
                let challenge = DeviceLoginChallenge(
                    userCode: "SYNTHETIC", verificationURI: "https://example.invalid",
                    expiresAt: now.addingTimeInterval(60), pollInterval: 5,
                    continuation: ["device_code": "synthetic-device", "token_endpoint": "https://auth.x.ai/token"])
                var kimi = KimiDeviceLogin(httpClient: http, now: { [now] in now })
                kimi.waitForPoll = { await waits.append($0) }
                var xai = XaiDeviceLogin(httpClient: http, now: { [now] in now })
                xai.waitForPoll = { await waits.append($0) }
                let login: any DeviceLoginProvider = provider == .kimi ? kimi : xai
                let result = try await login.complete(challenge)
                let delays = await waits.values
                let sent = await transport.requests
                XCTAssertEqual(result.accessToken, "synthetic-access")
                XCTAssertEqual(delays, [10, 10])
                XCTAssertEqual(sent.count, 3)
            }
        }
    }

    func testRegularHTTPFailuresStillTruncateTheirDiagnosticBody() async throws {
        let body = String(repeating: "synthetic detail ", count: 60)
        let (http, _) = client([(400, body)])
        do {
            _ = try await http.request(url: "https://example.invalid")
            XCTFail("a regular request must not accept an HTTP failure")
        } catch HTTPError.status(let code, let diagnostic) {
            XCTAssertEqual(code, 400)
            XCTAssertEqual(diagnostic, String(body.prefix(512)) + "…")
        }
    }

    func testKimiRefreshesAnOAuthAccountAndLeavesAKeyAlone() async throws {
        let (http, transport) = client([
            (200, #"{"access_token": "acc2", "expires_in": 3600}"#),
        ])
        let subject = KimiClient(httpClient: http)

        let refreshed = try await subject.refresh(credentials: OAuthCredentials(
            accessToken: "old", refreshToken: "ref-1", idToken: nil, expiresAt: now))
        XCTAssertEqual(refreshed.accessToken, "acc2")
        XCTAssertEqual(refreshed.refreshToken, "ref-1", "an omitted refresh token means keep the old one")
        let sent = await transport.requests
        let request = try XCTUnwrap(sent.first)
        XCTAssertEqual(request.url?.absoluteString, ProviderEndpoints.Kimi.china.tokenURL)
        let body = String(data: try XCTUnwrap(request.httpBody), encoding: .utf8) ?? ""
        XCTAssertTrue(body.contains("grant_type=refresh_token"))
        XCTAssertTrue(body.contains("refresh_token=ref-1"))

        let key = OAuthCredentials(accessToken: "sk-synthetic", refreshToken: nil, idToken: nil, expiresAt: nil)
        let unchanged = try await subject.refresh(credentials: key)
        XCTAssertEqual(unchanged.accessToken, "sk-synthetic")
        let afterKey = await transport.requests
        XCTAssertEqual(afterKey.count, 1, "no request for a key")
    }

    func testTerminalDevicePollsStopAndOfferOnlyApplicableGuidance() async throws {
        let cases: [(code: String, guidance: SignInGuidance?)] = [
            ("access_denied", .approvalDenied), ("expired_token", .deviceExpired),
            ("invalid_scope", .scope), ("insufficient_scope", .scope),
            ("invalid_client", nil), ("access_denied secret", nil),
        ]
        for provider in [ProviderID.kimi, .xai, .meta] {
            let fields = provider == .meta ? ["error", "error_code", "errorCode"] : ["error"]
            for field in fields {
                for (code, expected) in cases {
                    let label = "\(provider) \(field): \(code)"
                    let (http, transport) = client([
                        (400, #"{"\#(field)":"\#(code)","error_description":"secret"}"#),
                        (200, #"{"access_token":"synthetic-after-denial"}"#),
                    ])
                    let login = pollingLogin(provider, http, clock: MovableClock(now), waits: PollWaits())
                    do {
                        _ = try await login.complete(pollingChallenge(expiresIn: 60))
                        XCTFail("Accepted a token after \(label)")
                    } catch let failure as DeviceLoginError {
                        if expected == nil { XCTAssertEqual(failure, .grantFailed, label) }
                        XCTAssertEqual(SignInGuidance.login(provider, error: failure, pastedKey: false), expected, label)
                        let message = try XCTUnwrap(failure.errorDescription)
                        XCTAssertFalse(message.contains("secret"), label)
                        XCTAssertEqual(SignInGuidance.stored(provider, message: message), expected, label)
                    }
                    let sent = await transport.requests
                    XCTAssertEqual(sent.count, 1, "No poll after \(label)")
                }
            }
        }
    }

    // MARK: - HTTP 429 while polling

    /// One of the device logins: the three RFC 8628 ones, or Codex's own. Its waits are recorded
    /// and move `clock` instead of sleeping, so a device code can expire without any wall time
    /// passing.
    private func pollingLogin(
        _ provider: ProviderID, _ http: UsageHTTPClient, clock: MovableClock, waits: PollWaits
    ) -> any DeviceLoginProvider {
        let now: @Sendable () -> Date = { clock.now }
        let wait: @Sendable (TimeInterval) async throws -> Void = { seconds in
            await waits.append(seconds)
            clock.advance(by: seconds)
        }
        switch provider {
        case .kimi:
            var login = KimiDeviceLogin(httpClient: http, now: now)
            login.waitForPoll = wait
            return login
        case .meta:
            var login = MetaDeviceLogin(httpClient: http, now: now)
            login.waitForPoll = wait
            return login
        case .codex:
            var login = CodexDeviceLogin(httpClient: http, now: now)
            login.waitForPoll = wait
            return login
        default:
            var login = XaiDeviceLogin(httpClient: http, now: now)
            login.waitForPoll = wait
            return login
        }
    }

    private func pollingChallenge(expiresIn lifetime: TimeInterval) -> DeviceLoginChallenge {
        DeviceLoginChallenge(
            userCode: "SYNTHETIC", verificationURI: "https://example.invalid",
            expiresAt: now.addingTimeInterval(lifetime), pollInterval: 5,
            // Codex reads the last two; the RFC 8628 logins read the first two.
            continuation: ["device_code": "synthetic-device", "token_endpoint": "https://auth.x.ai/token",
                           "device_auth_id": "synthetic-device-auth", "user_code": "SYNTHETIC"])
    }

    private static let approvedAfterThrottle: [(status: Int, body: String)] = [
        (429, ""),
        (400, #"{"error":"authorization_pending"}"#),
        (200, #"{"access_token":"synthetic-access"}"#),
        // Meta exchanges the approved token for its API key; xAI and Kimi never ask.
        (200, #"{"api_key":"synthetic-key"}"#),
    ]

    func testHTTP429SlowsThePollDownAndTheSignInStillCompletes() async throws {
        for provider in [ProviderID.xai, .kimi, .meta] {
            let (http, transport) = client(Self.approvedAfterThrottle)
            let waits = PollWaits()

            let credentials = try await pollingLogin(provider, http, clock: MovableClock(now), waits: waits)
                .complete(pollingChallenge(expiresIn: 60))

            XCTAssertEqual(credentials.accessToken, provider == .meta ? "synthetic-key" : "synthetic-access")
            let delays = await waits.values
            XCTAssertEqual(delays, [10, 10], "\(provider): the 429 lengthens this wait and every later one")
            let sent = await transport.requests
            XCTAssertEqual(sent.count, provider == .meta ? 4 : 3)
        }
    }

    func testRetryAfterOnHTTP429IsHonouredButNeverOutlivesTheCode() async throws {
        for provider in [ProviderID.xai, .kimi, .meta] {
            // A 30-second hint is waited out in full and leaves the interval as it was.
            let (http, _) = client(Self.approvedAfterThrottle, headers: ["Retry-After": "30"])
            let waits = PollWaits()
            _ = try await pollingLogin(provider, http, clock: MovableClock(now), waits: waits)
                .complete(pollingChallenge(expiresIn: 60))
            let delays = await waits.values
            XCTAssertEqual(delays, [30, 5], "\(provider)")

            // An hour-long hint on a code with a minute left waits only that minute.
            let (throttled, transport) = client([(429, "")], headers: ["Retry-After": "3600"])
            let clock = MovableClock(now)
            let expiring = PollWaits()
            do {
                _ = try await pollingLogin(provider, throttled, clock: clock, waits: expiring)
                    .complete(pollingChallenge(expiresIn: 60))
                XCTFail("\(provider) resolved a code that only ever drew 429")
            } catch let error as DeviceLoginError {
                XCTAssertEqual(error, .expired)
            }
            let expiringDelays = await expiring.values
            XCTAssertEqual(expiringDelays, [60], "\(provider)")
            XCTAssertEqual(clock.now, now.addingTimeInterval(60))
            let sent = await transport.requests
            XCTAssertEqual(sent.count, 1)
        }
    }

    func testADatedRetryAfterIsMeasuredFromTheServersClockNotThePhones() async throws {
        // The phone's clock runs a minute fast: it reads 15:33:20 while the server sends its
        // reply at 15:32:20 and asks for 30 seconds. Measured against the phone the hint has
        // already passed, and the poll would hit the throttled endpoint again after 5 seconds.
        let headers = ["Date": "Thu, 04 Sep 2025 15:32:20 GMT", "Retry-After": "Thu, 04 Sep 2025 15:32:50 GMT"]
        for provider in [ProviderID.xai, .kimi, .meta] {
            let (http, _) = client(Self.approvedAfterThrottle, headers: headers)
            let waits = PollWaits()
            _ = try await pollingLogin(provider, http, clock: MovableClock(now), waits: waits)
                .complete(pollingChallenge(expiresIn: 60))
            let delays = await waits.values
            XCTAssertEqual(delays, [30, 5], "\(provider): the server's 30 seconds, then the unchanged interval")
        }
    }

    func testAPollThatKeepsDrawingHTTP429EndsWhenTheCodeExpires() async throws {
        for provider in [ProviderID.xai, .kimi, .meta] {
            let (http, transport) = client([(429, "")])
            let clock = MovableClock(now)
            let waits = PollWaits()
            do {
                _ = try await pollingLogin(provider, http, clock: clock, waits: waits)
                    .complete(pollingChallenge(expiresIn: 60))
                XCTFail("\(provider) resolved a code that only ever drew 429")
            } catch let error as DeviceLoginError {
                XCTAssertEqual(error, .expired)
            }
            // Polls at 0, 10, 25 and 45 seconds. The last wait would be 25 seconds but stops at
            // the code's expiry, so the sheet reports the expired code at 60 seconds, not 70.
            let delays = await waits.values
            XCTAssertEqual(delays, [10, 15, 20, 15], "\(provider)")
            XCTAssertEqual(clock.now, now.addingTimeInterval(60), "\(provider)")
            let sent = await transport.requests
            XCTAssertEqual(sent.count, 4)
        }
    }

    func testNoWaitOfADevicePollRunsPastTheCodesExpiry() async throws {
        // A 58-second code polled every 5 seconds is polled at 0, 5, … 55 seconds, and the last
        // wait stops at 58 instead of running to 60: the sheet reports the expired code then.
        // slow_down, and Codex's 429, poll at 0, 10, 25 and 45 seconds, and the last wait of 25
        // stops at 13. The client has the app's retry budget and every poll is one request: a
        // retry inside the client would sleep past both the capped wait and the expiry.
        let pending: (status: Int, body: String) = (400, #"{"error":"authorization_pending"}"#)
        let slowDown: (status: Int, body: String) = (400, #"{"error":"slow_down"}"#)
        let unavailable: (status: Int, body: String) = (503, "")
        let notYet: (status: Int, body: String) = (403, "not yet")
        let throttled: (status: Int, body: String) = (429, "")
        let steady: [TimeInterval] = Array(repeating: 5, count: 11) + [3]
        let growing: [TimeInterval] = [10, 15, 20, 13]
        let cases: [(provider: ProviderID, reply: (status: Int, body: String), waits: [TimeInterval])] = [
            (.xai, pending, steady), (.kimi, pending, steady), (.meta, pending, steady), (.codex, notYet, steady),
            (.xai, slowDown, growing), (.kimi, slowDown, growing), (.meta, slowDown, growing),
            (.xai, unavailable, steady), (.kimi, unavailable, steady), (.meta, unavailable, steady),
            (.codex, unavailable, steady), (.codex, throttled, growing),
        ]
        for (provider, reply, expected) in cases {
            let label = "\(provider) \(reply.status) \(reply.body)"
            let (http, transport) = client([reply], appRetryBudget: true)
            let clock = MovableClock(now)
            let waits = PollWaits()
            do {
                _ = try await pollingLogin(provider, http, clock: clock, waits: waits)
                    .complete(pollingChallenge(expiresIn: 58))
                XCTFail("\(label) resolved a code nobody approved")
            } catch let error as DeviceLoginError {
                XCTAssertEqual(error, .expired, label)
            }
            let delays = await waits.values
            XCTAssertEqual(delays, expected, label)
            XCTAssertEqual(clock.now, now.addingTimeInterval(58), label)
            // One request per poll, and every poll is followed by one wait.
            let sent = await transport.requests
            XCTAssertEqual(sent.count, expected.count, label)
        }
    }

    // MARK: - JWT claims

    func testAPayloadThatIsNotAMultipleOfFourStillDecodes() throws {
        // base64url omits the padding Foundation's decoder demands. Almost no JWT payload is a
        // multiple of four characters, so getting this wrong reads as "every token is
        // unreadable" rather than as an edge case.
        let jwt = try token(["sub": "user-123", "email": "a@example.com"])

        let claims = JWTClaims.decode(jwt)

        XCTAssertEqual(JWTClaims.string(claims, "sub"), "user-123")
        XCTAssertEqual(JWTClaims.string(claims, "email"), "a@example.com")
    }

    func testSomethingThatIsNotAJWTIsNilRatherThanAGuess() {
        XCTAssertNil(JWTClaims.decode("not a jwt"))
        XCTAssertNil(JWTClaims.decode("only.two"))
        XCTAssertNil(JWTClaims.decode(nil))
    }

    // MARK: - Codex

    func testCodexShowsTheCodeAndKeepsTheDeviceIdOutOfSight() async throws {
        let (http, _) = client([
            (200, #"{"user_code": "ABCD-EFGH", "device_auth_id": "internal-id", "interval": 5}"#),
        ])

        let challenge = try await CodexDeviceLogin(httpClient: http, now: { [now] in now }).begin()

        XCTAssertEqual(challenge.userCode, "ABCD-EFGH")
        XCTAssertEqual(challenge.verificationURI, ProviderEndpoints.Codex.deviceVerificationURL)
        // The device id identifies the pending authorisation, not the user, and is never shown.
        XCTAssertFalse(challenge.userCode.contains("internal-id"))
        XCTAssertEqual(challenge.continuation["device_auth_id"], "internal-id")
    }

    func testCodexAcceptsEitherSpellingOfTheCodeField() async throws {
        // Upstream has shipped both.
        let (http, _) = client([
            (200, #"{"usercode": "WXYZ-1234", "deviceAuthId": "internal-id"}"#),
        ])

        let challenge = try await CodexDeviceLogin(httpClient: http, now: { [now] in now }).begin()

        XCTAssertEqual(challenge.userCode, "WXYZ-1234")
    }

    func testCodexNeverPollsFasterThanTheFloor() async throws {
        // A provider stating no interval, or a silly one, must not turn the poll into a hot loop
        // — that earns a ban rather than an answer.
        let (http, _) = client([(200, #"{"user_code": "A", "device_auth_id": "b", "interval": 0}"#)])

        let challenge = try await CodexDeviceLogin(httpClient: http, now: { [now] in now }).begin()

        XCTAssertEqual(challenge.pollInterval, DeviceLoginTiming.minimumPollInterval)
    }

    func testCodexExchangesTheApprovedCodeForTokens() async throws {
        let (http, transport) = client([
            (200, #"{"authorization_code": "approved-code", "code_verifier": "the-verifier"}"#),
            (200, #"{"access_token": "new-access", "refresh_token": "new-refresh", "expires_in": 3600}"#),
        ])
        let challenge = DeviceLoginChallenge(
            userCode: "ABCD", verificationURI: "https://example.invalid",
            expiresAt: now.addingTimeInterval(600), pollInterval: 0,
            continuation: ["device_auth_id": "d", "user_code": "ABCD"])

        let credentials = try await CodexDeviceLogin(httpClient: http, now: { [now] in now })
            .complete(challenge)

        XCTAssertEqual(credentials.accessToken, "new-access")
        XCTAssertEqual(credentials.refreshToken, "new-refresh")

        let sent = await transport.requests
        let exchange = try XCTUnwrap(sent.last)
        let body = String(data: exchange.httpBody ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(body.contains("grant_type=authorization_code"))
        XCTAssertTrue(body.contains("code_verifier=the-verifier"))
        // Must match what the device endpoint issued the code against, even though the app never
        // navigates there.
        XCTAssertTrue(body.contains("redirect_uri="))
    }

    func testCodexTreatsARejectionAsNotYetApproved() async throws {
        // OpenAI signals "waiting for the user" with 403/404 rather than an
        // `authorization_pending` body, so a failed status has to keep the loop alive — the
        // deadline is what ends it.
        let (http, _) = client([
            (403, "not yet"),
            (200, #"{"authorization_code": "approved-code", "code_verifier": "v"}"#),
            (200, #"{"access_token": "new-access"}"#),
        ])
        let challenge = DeviceLoginChallenge(
            userCode: "ABCD", verificationURI: "https://example.invalid",
            expiresAt: now.addingTimeInterval(600), pollInterval: 0,
            continuation: ["device_auth_id": "d", "user_code": "ABCD"])

        let credentials = try await CodexDeviceLogin(httpClient: http, now: { [now] in now })
            .complete(challenge)

        XCTAssertEqual(credentials.accessToken, "new-access")
    }

    func testCodexGivesUpWhenTheCodeExpires() async throws {
        let (http, _) = client([(403, "not yet")])
        let challenge = DeviceLoginChallenge(
            userCode: "ABCD", verificationURI: "https://example.invalid",
            // Already past: the loop must not run at all.
            expiresAt: now.addingTimeInterval(-1), pollInterval: 0,
            continuation: ["device_auth_id": "d", "user_code": "ABCD"])

        do {
            _ = try await CodexDeviceLogin(httpClient: http, now: { [now] in now })
                .complete(challenge)
            XCTFail("an expired code must not resolve")
        } catch let error as DeviceLoginError {
            XCTAssertEqual(error, .expired)
        }
    }

    func testCodexPrefersTheAccountIdOverTheSubject() async throws {
        // They are different things: the account id scopes a team plan's quota, the subject
        // identifies the user. Sending a subject as an account id asks for the wrong account.
        let (http, _) = client([])
        let jwt = try token([
            "sub": "user-123",
            "email": "a@example.com",
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "acct-789", "chatgpt_plan_type": "plus",
            ],
        ])

        let profile = try await CodexDeviceLogin(httpClient: http, now: { [now] in now })
            .profile(OAuthCredentials(accessToken: "a", idToken: jwt))

        XCTAssertEqual(profile.externalAccountID, "acct-789")
        XCTAssertEqual(profile.plan, "Plus")
        XCTAssertEqual(profile.attributes["chatgpt_account_id"], "acct-789")
    }

    func testCodexSendsNoAccountHeaderWhenTheProviderNamedNoAccount() async throws {
        // A personal plan states no account id, and the usage endpoint rejects the header
        // outright — so a JWT subject must not be smuggled in as one.
        let (http, _) = client([])
        let jwt = try token(["sub": "user-123"])

        let profile = try await CodexDeviceLogin(httpClient: http, now: { [now] in now })
            .profile(OAuthCredentials(accessToken: "a", idToken: jwt))

        XCTAssertEqual(profile.externalAccountID, "user-123")
        XCTAssertTrue(profile.attributes.isEmpty)
    }

    // MARK: - xAI

    private let discovery = """
    { "token_endpoint": "https://auth.x.ai/oauth2/token",
      "device_authorization_endpoint": "https://auth.x.ai/oauth2/device" }
    """

    func testXaiDiscoversItsEndpointsAndShowsTheCode() async throws {
        let (http, transport) = client([
            (200, discovery),
            (200, #"{"user_code": "WXYZ", "device_code": "dev-1", "verification_uri": "https://auth.x.ai/device", "interval": 5, "expires_in": 900}"#),
        ])

        let challenge = try await XaiDeviceLogin(httpClient: http, now: { [now] in now }).begin()

        XCTAssertEqual(challenge.userCode, "WXYZ")
        XCTAssertEqual(challenge.verificationURI, "https://auth.x.ai/device")
        XCTAssertEqual(challenge.expiresAt, now.addingTimeInterval(900))
        let sent = await transport.requests
        XCTAssertEqual(sent.first?.url?.absoluteString, ProviderEndpoints.Xai.discoveryURL)
    }

    func testXaiRefusesAVerificationPageOffTheIssuer() async throws {
        // This app is about to tell the user to sign in at that URL. A tampered discovery
        // response pointing at a phishing page the app has just vouched for is worse than a
        // failed login.
        let (http, _) = client([
            (200, discovery),
            (200, #"{"user_code": "WXYZ", "device_code": "dev-1", "verification_uri": "https://auth.evil.example/device"}"#),
        ])

        do {
            _ = try await XaiDeviceLogin(httpClient: http, now: { [now] in now }).begin()
            XCTFail("a verification page outside x.ai must be refused")
        } catch let error as ProviderError {
            guard case .malformedPayload = error else {
                return XCTFail("expected malformedPayload, got \(error)")
            }
        }
    }

    func testXaiKeepsWaitingWhileAuthorizationIsPending() async throws {
        let (http, _) = client([
            (200, #"{"error": "authorization_pending"}"#),
            (200, #"{"access_token": "new-access", "expires_in": 3600}"#),
        ])
        let challenge = DeviceLoginChallenge(
            userCode: "WXYZ", verificationURI: "https://auth.x.ai/device",
            expiresAt: now.addingTimeInterval(600), pollInterval: 0,
            continuation: ["device_code": "dev-1",
                           "token_endpoint": "https://auth.x.ai/oauth2/token"])

        let credentials = try await XaiDeviceLogin(httpClient: http, now: { [now] in now })
            .complete(challenge)

        XCTAssertEqual(credentials.accessToken, "new-access")
    }

    func testXaiStopsWhenTheUserDeclines() async throws {
        // A refusal is terminal. Continuing to poll after one wastes the user's time and the
        // provider's patience.
        let (http, _) = client([(200, #"{"error": "access_denied"}"#)])
        let challenge = DeviceLoginChallenge(
            userCode: "WXYZ", verificationURI: "https://auth.x.ai/device",
            expiresAt: now.addingTimeInterval(600), pollInterval: 0,
            continuation: ["device_code": "dev-1",
                           "token_endpoint": "https://auth.x.ai/oauth2/token"])

        do {
            _ = try await XaiDeviceLogin(httpClient: http, now: { [now] in now })
                .complete(challenge)
            XCTFail("a declined sign-in must not resolve")
        } catch let error as DeviceLoginError {
            XCTAssertEqual(error, .declined("the sign-in was declined"))
        }
    }

    func testXaiWillNotPollAnEndpointSmuggledIntoTheChallenge() async throws {
        // The challenge is a value that may have been held across a suspension, so the endpoint
        // it carries is re-checked rather than trusted.
        let (http, transport) = client([(200, #"{"access_token": "leaked"}"#)])
        let challenge = DeviceLoginChallenge(
            userCode: "WXYZ", verificationURI: "https://auth.x.ai/device",
            expiresAt: now.addingTimeInterval(600), pollInterval: 0,
            continuation: ["device_code": "dev-1",
                           "token_endpoint": "https://auth.evil.example/oauth2/token"])

        do {
            _ = try await XaiDeviceLogin(httpClient: http, now: { [now] in now })
                .complete(challenge)
            XCTFail("the device code must not be sent off the issuer")
        } catch is ProviderError {
            // expected
        }

        let sent = await transport.requests
        XCTAssertTrue(sent.isEmpty, "nothing should have been sent")
    }
    // MARK: - A poll interval the provider chose

    /// `UInt64(seconds * 1e9)` traps once the product leaves UInt64. The floor under the
    /// interval was the only check, and a floor says nothing about a ceiling. Against the
    /// unguarded version this test aborts the process rather than failing.
    func testAnAbsurdPollIntervalIsAnErrorNotATrap() async {
        for seconds in [20_000_000_000.0, -1.0, .infinity, .nan] {
            do {
                try await DeviceLoginTiming.sleep(seconds: seconds)
                XCTFail("\(seconds) must be refused")
            } catch DeviceLoginError.malformedResponse {
                // Expected.
            } catch {
                XCTFail("wrong error for \(seconds): \(error)")
            }
        }
    }

}
