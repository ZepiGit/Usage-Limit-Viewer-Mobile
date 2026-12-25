import XCTest
@testable import UsageLimitsKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Shared with the vector tests

/// Answers from a closure and records what was asked. A nil status is a failed connection.
actor CliProxyScript: HTTPTransport {
    private let answer: @Sendable (URLRequest) async throws -> (status: Int?, body: String)
    private(set) var requests: [URLRequest] = []

    init(_ answer: @Sendable @escaping (URLRequest) async throws -> (status: Int?, body: String)) {
        self.answer = answer
    }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let reply = try await answer(request)
        guard let status = reply.status, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])
        else { throw URLError(.cannotConnectToHost) }
        return (Data(reply.body.utf8), response)
    }
}

let cliProxyTestKey = "synthetic-management-key"

func cliProxyClient(
    _ transport: any HTTPTransport,
    key: @Sendable @escaping () async throws -> String? = { cliProxyTestKey },
    gate: @Sendable @escaping () async -> Bool = { true },
    didReceive: @Sendable @escaping (CliProxyOutcome) async -> Void = { _ in }
) -> CliProxyClient {
    guard case .success(let address) = CliProxyAddress.parse("https://proxy.example.test/cpa") else {
        preconditionFailure("the test address is valid")
    }
    return CliProxyClient(address: address, key: key, gate: gate, didReceive: didReceive, transport: transport)
}

func cliProxyBody(_ request: URLRequest) throws -> [String: Any] {
    try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
}

// MARK: - Tests

final class CliProxyClientTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_757_000_000)

    private func usageCall(_ client: CliProxyClient) async throws -> CliProxyCallResult {
        try await client.call(
            authIndex: "00000000000000a1", provider: .claude, method: "GET",
            url: ProviderEndpoints.Claude.usageURL, headers: ["Authorization": "Bearer $TOKEN$"], body: nil)
    }

    /// Holds whoever waits until it is opened, and tells the test that somebody does.
    private actor Latch {
        private var isOpen = false
        private var held: [CheckedContinuation<Void, Never>] = []
        private var arrived = false
        private var watchers: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            arrived = true
            watchers.forEach { $0.resume() }
            watchers = []
            if !isOpen { await withCheckedContinuation { held.append($0) } }
        }

        func arrival() async {
            if !arrived { await withCheckedContinuation { watchers.append($0) } }
        }

        func open() {
            isOpen = true
            held.forEach { $0.resume() }
            held = []
        }
    }

    /// The stored server state as far as the gate needs it.
    private actor ServerState {
        private(set) var outcomes: [CliProxyOutcome] = []
        func record(_ outcome: CliProxyOutcome) { outcomes.append(outcome) }
        func maySend() -> Bool {
            CliProxyGate.maySend(last: outcomes.last, minutesSince: 0, trigger: .automatic)
        }
    }

    private actor Counter {
        private var count = 0
        func next() -> Int {
            count += 1
            return count
        }
    }

    // MARK: Sending

    func testTheListIsAskedOnceAtTheStoredAddress() async throws {
        let script = CliProxyScript { _ in (200, #"{"files":[]}"#) }
        let listing = try await cliProxyClient(script).listAccounts()

        XCTAssertEqual(listing.outcome, .complete)
        let sent = await script.requests
        XCTAssertEqual(sent.map { $0.url?.absoluteString }, ["https://proxy.example.test/cpa/v8/management/credentials"])
        XCTAssertEqual(sent.first?.httpMethod, "GET")
        XCTAssertNil(sent.first?.httpBody)
        XCTAssertEqual(sent.first?.timeoutInterval, 70)
        XCTAssertEqual(sent.first?.httpShouldHandleCookies, false)
    }

    /// Every failing status, a redirect and a broken connection included, ends after one request.
    func testNoFailureIsAskedAgain() async throws {
        let cases: [(status: Int?, list: CliProxyOutcome, call: CliProxyOutcome)] = [
            (401, .keyRejected, .keyRejected), (302, .redirected, .redirected), (429, .serverError, .serverError),
            (502, .serverError, .relayFailed), (nil, .unreachable, .unreachable),
        ]
        for expected in cases {
            let name = "status \(expected.status.map(String.init) ?? "none")"
            let script = CliProxyScript { _ in (expected.status, "") }
            let state = ServerState()
            let client = cliProxyClient(script, didReceive: { await state.record($0) })

            let listing = try await client.listAccounts()
            XCTAssertEqual(listing.outcome, expected.list, name)
            XCTAssertNil(listing.entries, name)
            let afterList = await script.requests.count
            XCTAssertEqual(afterList, 1, name)

            let result = try await usageCall(client)
            XCTAssertEqual(result, .failed(expected.call), name)
            let afterCall = await script.requests.count
            XCTAssertEqual(afterCall, 2, name)

            // An outcome about one account must not become the state of the server.
            let recorded = await state.outcomes
            XCTAssertEqual(recorded, expected.call.stopsPass ? [expected.list, expected.call] : [expected.list], name)
        }
    }

    func testAnAnswerOverTheLimitIsUnreadable() async throws {
        let padding = String(repeating: " ", count: CliProxyClient.bodyLimit)
        let script = CliProxyScript { _ in (200, #"{"files":[]}"# + padding) }
        let listing = try await cliProxyClient(script).listAccounts()
        XCTAssertEqual(listing.outcome, .invalidResponse)
    }

    // MARK: The key

    func testTheKeyIsOnlyInTheOuterAuthorizationHeader() async throws {
        let script = CliProxyScript { _ in (200, #"{"status_code":200,"body":"{}"}"#) }
        let client = cliProxyClient(script)
        _ = try await client.listAccounts()
        // A provider client that was handed something else than the placeholder.
        _ = try await client.httpClient(authIndex: "00000000000000a1", provider: .claude).request(
            url: ProviderEndpoints.Claude.usageURL,
            headers: ["authorization": "Bearer " + cliProxyTestKey, "Host": "evil.example.test", "Accept": "text/plain"])

        let sent = await script.requests
        XCTAssertEqual(sent.count, 2)
        for request in sent {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + cliProxyTestKey)
            XCTAssertFalse(request.url?.absoluteString.contains(cliProxyTestKey) ?? true)
            for (name, value) in request.allHTTPHeaderFields ?? [:] where name.lowercased() != "authorization" {
                XCTAssertFalse(value.contains(cliProxyTestKey), name)
            }
            XCTAssertFalse(String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains(cliProxyTestKey))
        }
        XCTAssertEqual(
            try cliProxyBody(sent[1])["header"] as? [String: String],
            ["Authorization": "Bearer $TOKEN$", "Accept": "text/plain"])
    }

    func testNoTextContainsTheKeyOrTheAnswer() async throws {
        let answer = "answer-" + cliProxyTestKey
        var texts: [String] = []
        for status in [200, 302, 400, 401, 403, 502, nil] as [Int?] {
            let client = cliProxyClient(CliProxyScript { _ in (status, answer) })
            texts += [String(describing: client), String(reflecting: client)]
            var dumped = ""
            dump(client, to: &dumped)
            texts.append(dumped)
            texts.append(String(reflecting: try await client.listAccounts()))
            do {
                _ = try await client.httpClient(authIndex: "00000000000000a1", provider: .claude)
                    .request(url: ProviderEndpoints.Claude.usageURL)
                XCTFail("\(answer) is no delivered answer")
            } catch {
                texts += [String(describing: error), String(reflecting: error), error.localizedDescription]
            }
        }
        let delivery = CliProxyDelivery(status: 200, headers: ["x-test": answer], body: answer)
        texts += [String(describing: delivery), "\(CliProxyCallResult.delivered(delivery))"]
        for text in texts { XCTAssertFalse(text.contains(cliProxyTestKey), text) }
    }

    func testWithoutAUsableKeyNothingIsSent() async throws {
        struct Locked: Error {}
        let keys: [(name: String, read: @Sendable () async throws -> String?)] = [
            ("none", { nil }), ("empty", { "" }), ("a line break", { "a\r\nX-Other: b" }), ("locked", { throw Locked() }),
        ]
        for key in keys {
            let script = CliProxyScript { _ in (200, #"{"files":[]}"#) }
            do {
                _ = try await cliProxyClient(script, key: key.read).listAccounts()
                XCTFail(key.name)
            } catch {
                XCTAssertEqual(error as? CliProxyRefusal, .keyUnavailable, key.name)
            }
            let sent = await script.requests.count
            XCTAssertEqual(sent, 0, key.name)
        }
    }

    // MARK: Order

    /// The first call stands in its key read, past every earlier check, while a second one is
    /// rejected. Asking the gate before the key instead of directly before the send lets it out.
    func testAWaitingCallIsNotSentAfterAnotherOneWasRejected() async throws {
        let latch = Latch()
        let reads = Counter()
        let state = ServerState()
        let script = CliProxyScript { _ in (401, "") }
        let client = cliProxyClient(
            script,
            key: {
                if await reads.next() == 1 { await latch.wait() }
                return cliProxyTestKey
            },
            gate: { await state.maySend() },
            didReceive: { await state.record($0) })

        let waiting = Task { try await usageCall(client) }
        await latch.arrival()
        let rejected = try await usageCall(client)
        XCTAssertEqual(rejected, .failed(.keyRejected))
        await latch.open()

        do {
            _ = try await waiting.value
            XCTFail("the waiting call was sent")
        } catch {
            XCTAssertEqual(error as? CliProxyRefusal, .held)
        }
        let sent = await script.requests.count
        XCTAssertEqual(sent, 1)
    }

    /// The connection is held open until the task is cancelled, then fails as URLSession does or
    /// in some other way. Neither may be read as an unreachable server.
    func testCancellationIsNeverAnOutcome() async throws {
        for code in [URLError.Code.cancelled, .networkConnectionLost] {
            let latch = Latch()
            let state = ServerState()
            let script = CliProxyScript { _ in
                await withTaskCancellationHandler { await latch.wait() } onCancel: { Task { await latch.open() } }
                throw URLError(code)
            }
            let client = cliProxyClient(script, didReceive: { await state.record($0) })
            let task = Task {
                try await client.httpClient(authIndex: "00000000000000a1", provider: .claude)
                    .request(url: ProviderEndpoints.Claude.usageURL)
            }
            await latch.arrival()
            task.cancel()

            do {
                _ = try await task.value
                XCTFail("\(code)")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(code): \(error)")
            }
            let recorded = await state.outcomes
            XCTAssertEqual(recorded, [], "\(code)")
        }
    }

    // MARK: The production session

    func testTheSessionKeepsNothing() {
        let configuration = CliProxyTransport().session.configuration
        XCTAssertNil(configuration.urlCache)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertEqual(configuration.httpCookieAcceptPolicy, .never)
        XCTAssertEqual(configuration.timeoutIntervalForRequest, 70)
    }

    private final class Answer: @unchecked Sendable {
        var calls = 0
        var request: URLRequest?
    }

    func testTheSessionDelegateRefusesARedirect() throws {
        let transport = CliProxyTransport()
        let delegate = try XCTUnwrap(transport.session.delegate as? CliProxySessionDelegate)
        let source = try XCTUnwrap(URL(string: "https://proxy.example.test/v8/management/credentials"))
        let target = try XCTUnwrap(URL(string: "https://evil.example.test/"))
        let response = try XCTUnwrap(HTTPURLResponse(
            url: source, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString]))
        let answer = Answer()

        #if canImport(ObjectiveC)
        // The protocol method is optional there; one the session does not see refuses nothing.
        XCTAssertTrue(delegate.responds(to: #selector(
            URLSessionTaskDelegate.urlSession(_:task:willPerformHTTPRedirection:newRequest:completionHandler:))))
        #endif
        delegate.urlSession(
            transport.session, task: transport.session.dataTask(with: source), willPerformHTTPRedirection: response,
            newRequest: URLRequest(url: target),
            completionHandler: {
                answer.calls += 1
                answer.request = $0
            })

        XCTAssertEqual(answer.calls, 1)
        XCTAssertNil(answer.request)
    }

    /// Sends two chunks of eight bytes, then ends, fails or stays open, as the path says.
    private final class ChunkProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard let url = request.url, let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])
            else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("12345678".utf8))
            client?.urlProtocol(self, didLoad: Data("12345678".utf8))
            switch url.path {
            case "/whole": client?.urlProtocolDidFinishLoading(self)
            case "/lost": client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            default: break
            }
        }
    }

    func testTheSessionStopsReadingAboveTheLimit() async throws {
        let configuration = CliProxyTransport.configuration()
        configuration.protocolClasses = [ChunkProtocol.self]
        let whole = try XCTUnwrap(URL(string: "https://proxy.example.test/whole"))
        let lost = try XCTUnwrap(URL(string: "https://proxy.example.test/lost"))
        let endless = try XCTUnwrap(URL(string: "https://proxy.example.test/endless"))

        let roomy = CliProxyTransport(configuration: configuration, bodyLimit: 16)
        let (data, response) = try await roomy.send(URLRequest(url: whole))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "1234567812345678")
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        do {
            _ = try await roomy.send(URLRequest(url: lost))
            XCTFail("a lost connection is a failure")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
        }

        // This answer never ends, so only the limit can settle it.
        let (cut, _) = try await CliProxyTransport(configuration: configuration, bodyLimit: 10)
            .send(URLRequest(url: endless))
        XCTAssertGreaterThan(cut.count, 10)
    }

    // MARK: - Bridge

    private typealias Reply = (status: Int, headers: [String: String], body: String)

    /// Plays the server: takes the api-call apart and answers with what the provider would say.
    private func server(_ provider: @Sendable @escaping (String) -> Reply) -> CliProxyScript {
        CliProxyScript { request in
            let call = try cliProxyBody(request)
            let reply = provider(try XCTUnwrap(call["url"] as? String))
            let answer = try JSONSerialization.data(withJSONObject: [
                "status_code": reply.status, "header": reply.headers.mapValues { [$0] }, "body": reply.body,
            ] as [String: Any])
            return (200, String(decoding: answer, as: UTF8.self))
        }
    }

    private func bridge(_ transport: any HTTPTransport, _ provider: ProviderID) -> UsageHTTPClient {
        cliProxyClient(transport).httpClient(authIndex: "00000000000000a1", provider: provider, now: { [now] in now })
    }

    private static let providers: [ProviderID] = [.claude, .codex, .xai, .antigravity]
    private static let attributes = ["project_id": "project-one", "chatgpt_account_id": "workspace-one"]

    private func provider(_ id: ProviderID, _ http: UsageHTTPClient) -> any SyncProvider {
        let clock: @Sendable () -> Date = { [now] in now }
        switch id {
        case .claude: return ClaudeClient(httpClient: http, now: clock)
        case .codex: return CodexClient(httpClient: http, now: clock)
        case .xai: return XaiClient(httpClient: http, now: clock)
        default: return AntigravityClient(httpClient: http, now: clock)
        }
    }

    @Sendable private static func usage(_ url: String) -> Reply {
        switch url {
        case ProviderEndpoints.Claude.usageURL:
            return (200, [:], #"{"five_hour":{"utilization":21.0},"seven_day":{"utilization":63.0}}"#)
        case ProviderEndpoints.Codex.usageURL:
            return (200, [:], """
                {"plan_type":"plus","account_id":"workspace-one","email":"ada@example.test",
                 "rate_limit":{"primary_window":{"used_percent":40,"limit_window_seconds":18000}}}
                """)
        case ProviderEndpoints.Codex.resetCreditsURL:
            return (200, [:], #"{"credits":[],"available_count":2}"#)
        case ProviderEndpoints.Xai.billingURL + "?format=credits":
            return (200, [:], #"{"config":{"creditUsagePercent":64.0}}"#)
        case ProviderEndpoints.Xai.billingURL:
            return (200, [:], #"{"config":{"monthlyLimit":{"val":1000},"used":{"val":341}}}"#)
        case ProviderEndpoints.Antigravity.quotaURLs[0]:
            return (200, [:], """
                {"groups":[{"displayName":"Gemini Models","buckets":[
                  {"bucketId":"gemini-5h","window":"5h","remainingFraction":0.25}]}]}
                """)
        case ProviderEndpoints.Antigravity.quotaURLs[1]:
            return (403, [:], "")
        case ProviderEndpoints.Antigravity.quotaURLs[2]:
            return (200, [:], #"{"groups":[]}"#)
        default:
            return (404, [:], "")
        }
    }

    func testEveryProviderReadsTheSameUsageThroughTheServerAsDirectly() async throws {
        for id in Self.providers {
            let direct = CliProxyScript { request in
                let reply = Self.usage(request.url?.absoluteString ?? "")
                return (reply.status, reply.body)
            }
            let expected = try await provider(id, UsageHTTPClient(transport: direct, maxRetries: 0))
                .fetchUsage(credentials: OAuthCredentials(accessToken: "synthetic-access"), attributes: Self.attributes)
            let script = server(Self.usage)
            let result = try await provider(id, bridge(script, id))
                .fetchUsage(credentials: CliProxyClient.placeholderCredentials, attributes: Self.attributes)

            XCTAssertFalse(result.windows.isEmpty, id.rawValue)
            XCTAssertEqual(result.windows, expected.windows, id.rawValue)
            XCTAssertEqual(result.status, expected.status, id.rawValue)
            XCTAssertEqual(result.errorMessage, expected.errorMessage, id.rawValue)
            XCTAssertEqual(result.plan, expected.plan, id.rawValue)
            XCTAssertEqual(result.resetCreditCount, expected.resetCreditCount, id.rawValue)

            // The same requests, but for the token.
            let plain = await direct.requests
            let relayed = try await script.requests.map(cliProxyBody)
            XCTAssertEqual(relayed.map { $0["url"] as? String }, plain.map { $0.url?.absoluteString }, id.rawValue)
            for (call, request) in zip(relayed, plain) {
                var headers = request.allHTTPHeaderFields ?? [:]
                headers["Authorization"] = "Bearer $TOKEN$"
                XCTAssertEqual(call["header"] as? [String: String], headers, id.rawValue)
                XCTAssertEqual(call["method"] as? String, request.httpMethod, id.rawValue)
                XCTAssertEqual(
                    call["data"] as? String, request.httpBody.map { String(decoding: $0, as: UTF8.self) }, id.rawValue)
            }
        }
    }

    func testAProviderThrottleKeepsItsHintAndIsNotRepeated() async throws {
        for (hint, expected) in [("120", 120.0), ("Thu, 04 Sep 2025 16:33:20 GMT", 3_600.0)] {
            let script = server { _ in (429, ["Retry-After": hint], "") }
            do {
                _ = try await provider(.claude, bridge(script, .claude))
                    .fetchUsage(credentials: CliProxyClient.placeholderCredentials, attributes: [:])
                XCTFail(hint)
            } catch ProviderError.rateLimited(_, let retryAfter) {
                XCTAssertEqual(retryAfter, expected, hint)
            }
            let sent = await script.requests.count
            XCTAssertEqual(sent, 1, hint)
        }
    }

    /// Not "No usage could be read (…)", whichever way the client combines its hosts or views.
    func testAFailureOfTheAccountKeepsItsSentence() async throws {
        let failures: [(status: Int, message: CliProxyMessage)] = [
            (400, .credentialUnavailable), (502, .relayFailed), (200, .invalidResponse),
        ]
        let requests: [ProviderID: Int] = [.claude: 1, .codex: 1, .xai: 2, .antigravity: 3]
        for id in Self.providers {
            for failure in failures {
                let name = "\(id.rawValue) \(failure.message.rawValue)"
                let script = CliProxyScript { _ in (failure.status, "") }
                do {
                    _ = try await provider(id, bridge(script, id))
                        .fetchUsage(credentials: CliProxyClient.placeholderCredentials, attributes: Self.attributes)
                    XCTFail(name)
                } catch {
                    XCTAssertEqual(error as? CliProxyAccountError, CliProxyAccountError(message: failure.message), name)
                    XCTAssertEqual((error as? any LocalizedError)?.errorDescription, failure.message.text, name)
                }
                let sent = await script.requests.count
                XCTAssertEqual(sent, requests[id], name)
            }
        }
    }

    func testAFailureOfOneViewIsNamedBesideTheOther() async throws {
        let failing = [ProviderID.xai: ProviderEndpoints.Xai.billingURL,
                       .antigravity: ProviderEndpoints.Antigravity.quotaURLs[2]]
        for (id, url) in failing {
            let working = server(Self.usage)
            let script = CliProxyScript { request in
                if try cliProxyBody(request)["url"] as? String == url { return (502, "") }
                let (data, _) = try await working.send(request)
                return (200, String(decoding: data, as: UTF8.self))
            }
            let result = try await provider(id, bridge(script, id))
                .fetchUsage(credentials: CliProxyClient.placeholderCredentials, attributes: Self.attributes)
            XCTAssertFalse(result.windows.isEmpty, id.rawValue)
            XCTAssertEqual(result.status, .partial, id.rawValue)
            XCTAssertEqual(result.errorMessage, CliProxyMessage.relayFailed.text, id.rawValue)
        }
    }

    /// Wherever in the account's requests it comes, an outcome about the server is the last one.
    func testAPassStoppingOutcomeEndsTheAccountsRequests() async throws {
        let requests: [ProviderID: Int] = [.claude: 1, .codex: 2, .xai: 2, .antigravity: 3]
        for id in Self.providers {
            for position in 1...(requests[id] ?? 1) {
                let name = "\(id.rawValue), request \(position)"
                let working = server(Self.usage)
                let count = Counter()
                let script = CliProxyScript { request in
                    if await count.next() == position { return (403, #"{"error":"IP banned"}"#) }
                    let (data, _) = try await working.send(request)
                    return (200, String(decoding: data, as: UTF8.self))
                }
                do {
                    _ = try await provider(id, bridge(script, id))
                        .fetchUsage(credentials: CliProxyClient.placeholderCredentials, attributes: Self.attributes)
                    XCTFail(name)
                } catch {
                    XCTAssertEqual(error as? CliProxyPassStopped, CliProxyPassStopped(outcome: .banned), name)
                }
                let sent = await script.requests.count
                XCTAssertEqual(sent, position, name)
            }
        }
    }

    func testRenewingATokenAndSpendingACreditAreRefusedUnsent() async throws {
        let credentials = OAuthCredentials(accessToken: "$TOKEN$", refreshToken: "synthetic-refresh")
        let script = CliProxyScript { _ in (200, #"{"status_code":200,"body":"{}"}"#) }
        for id in Self.providers {
            do {
                _ = try await provider(id, bridge(script, id)).refresh(credentials: credentials)
                XCTFail(id.rawValue)
            } catch {
                XCTAssertEqual(error as? CliProxyRefusal, .notAllowed, id.rawValue)
            }
        }
        do {
            try await CodexClient(httpClient: bridge(script, .codex))
                .redeemResetCredit(credentials: credentials, attributes: [:])
            XCTFail("the credit was spent")
        } catch {
            XCTAssertEqual(error as? CliProxyRefusal, .notAllowed)
        }
        let sent = await script.requests.count
        XCTAssertEqual(sent, 0)
    }

    // MARK: Identity

    func testEachProviderNamesItsAccountWithOneRead() async throws {
        let script = server { url in
            switch url {
            case ProviderEndpoints.Claude.profileURL:
                return (200, [:], """
                    {"account":{"uuid":"uuid-one","email":"ada@example.test"},
                     "organization":{"uuid":"org-one","rate_limit_tier":"default_claude_max_5x"}}
                    """)
            case ProviderEndpoints.Antigravity.userInfoEndpoint:
                return (200, [:], #"{"id":"google-one","email":"ada@example.test"}"#)
            case ProviderEndpoints.Xai.meURL:
                return (200, [:], #"{"user_id":"sub-one","id":"other"}"#)
            default:
                return Self.usage(url)
            }
        }
        let client = cliProxyClient(script)
        let expected: [(ProviderID, CliProxyProfile)] = [
            (.claude, CliProxyProfile(
                stableID: "uuid-one", workspace: "org-one", email: "ada@example.test", plan: "Max 5×")),
            (.codex, CliProxyProfile(workspace: "workspace-one", email: "ada@example.test")),
            (.xai, CliProxyProfile(stableID: "sub-one")),
            (.antigravity, CliProxyProfile(stableID: "google-one", email: "ada@example.test")),
        ]
        for (id, profile) in expected {
            let read = try await client.profile(authIndex: "00000000000000a1", provider: id)
            XCTAssertEqual(read, profile, id.rawValue)
        }
        let sent = await script.requests.count
        XCTAssertEqual(sent, expected.count)
    }
}
