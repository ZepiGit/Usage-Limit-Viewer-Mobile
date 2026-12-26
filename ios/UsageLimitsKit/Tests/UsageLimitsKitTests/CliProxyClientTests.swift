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

    private static func usageCall(_ client: CliProxyClient) async throws -> CliProxyCallResult {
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
        /// Everything the client reported.
        private(set) var outcomes: [CliProxyOutcome] = []
        private var stored: CliProxyOutcome?

        func record(_ outcome: CliProxyOutcome) {
            outcomes.append(outcome)
            if CliProxyGate.replaces(stored, minutesSince: 0, with: outcome) { stored = outcome }
        }

        func maySend() -> Bool {
            CliProxyGate.maySend(last: stored, minutesSince: 0, trigger: .automatic)
        }
    }

    /// Holds every request until the test lets it go, by the order of arrival.
    private actor Turnstile {
        private var arrivals = 0
        private var released: Set<Int> = []
        private var isOpen = false
        private var held: [Int: CheckedContinuation<Void, Never>] = [:]

        /// Returns the number of the arrival, the first being 1.
        func pass() async -> Int {
            arrivals += 1
            let arrival = arrivals
            if !isOpen, !released.contains(arrival) { await withCheckedContinuation { held[arrival] = $0 } }
            return arrival
        }

        func release(_ arrival: Int) {
            released.insert(arrival)
            held.removeValue(forKey: arrival)?.resume()
        }

        func open() {
            isOpen = true
            held.values.forEach { $0.resume() }
            held = [:]
        }
    }

    /// One call in a task of its own. `ended` stays nil while it is under way.
    @MainActor
    private final class Attempt {
        private(set) var ended: Result<CliProxyCallResult, any Error>?
        private var task: Task<Void, Never>?

        init(_ client: CliProxyClient) {
            task = Task { @MainActor in
                do {
                    self.ended = .success(try await CliProxyClientTests.usageCall(client))
                } catch {
                    self.ended = .failure(error)
                }
            }
        }

        var result: CliProxyCallResult? { try? ended?.get() }

        var error: (any Error)? {
            if case .failure(let error)? = ended { return error }
            return nil
        }

        func cancel() { task?.cancel() }

        /// Also ends a call that a broken limit would leave in the queue for good.
        func finish() async {
            task?.cancel()
            await task?.value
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

            let result = try await Self.usageCall(client)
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
            ("none", { nil }), ("empty", { "" }), ("blank", { "   " }), ("a line break", { "a\r\nX-Other: b" }),
            ("an umlaut", { "schl\u{FC}ssel" }), ("a no-break space", { "a\u{A0}b" }), ("locked", { throw Locked() }),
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

        let waiting = Task { try await Self.usageCall(client) }
        await latch.arrival()
        let rejected = try await Self.usageCall(client)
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

    /// A session can end a request as cancelled although nobody cancelled its task. Break the
    /// comparison with `.cancelled` in `exchange`: the server counts as unreachable.
    func testARequestTheSessionCancelledIsNoOutcome() async throws {
        let requests: [(name: String, send: @Sendable (CliProxyClient) async throws -> Void)] = [
            ("list", { _ = try await $0.listAccounts() }), ("call", { _ = try await Self.usageCall($0) }),
        ]
        for request in requests {
            let state = ServerState()
            let script = CliProxyScript { _ in throw URLError(.cancelled) }
            do {
                try await request.send(cliProxyClient(script, didReceive: { await state.record($0) }))
                XCTFail(request.name)
            } catch {
                XCTAssertTrue(error is CancellationError, "\(request.name): \(error)")
            }
            let recorded = await state.outcomes
            XCTAssertEqual(recorded, [], request.name)
        }
    }

    /// What the server has answered counts, whether or not anybody still waits for it: forgotten,
    /// the wrong key would be sent again by the next pass.
    func testAnAnswerThatArrivedIsRecordedAfterACancellation() async throws {
        let requests: [(name: String, send: @Sendable (CliProxyClient) async throws -> Void)] = [
            ("list", { _ = try await $0.listAccounts() }), ("call", { _ = try await Self.usageCall($0) }),
        ]
        for request in requests {
            let latch = Latch()
            let state = ServerState()
            let script = CliProxyScript { _ in
                await latch.wait()
                return (401, "")
            }
            let client = cliProxyClient(script, didReceive: { await state.record($0) })
            let task = Task { try await request.send(client) }
            await latch.arrival()
            task.cancel()
            await latch.open()
            _ = await task.result

            let recorded = await state.outcomes
            XCTAssertEqual(recorded, [.keyRejected], request.name)
        }
    }

    func testACancellationDuringTheKeyReadSendsNothing() async throws {
        let latch = Latch()
        let script = CliProxyScript { _ in (200, #"{"files":[]}"#) }
        let client = cliProxyClient(script, key: {
            await latch.wait()
            return cliProxyTestKey
        })
        let task = Task { try await client.listAccounts() }
        await latch.arrival()
        task.cancel()
        await latch.open()

        do {
            _ = try await task.value
            XCTFail("the cancelled request was sent")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        let sent = await script.requests.count
        XCTAssertEqual(sent, 0)
    }

    func testAfterARejectedListEverythingIsHeld() async throws {
        let state = ServerState()
        let script = CliProxyScript { _ in (401, "") }
        let client = cliProxyClient(
            script, gate: { await state.maySend() }, didReceive: { await state.record($0) })
        let listing = try await client.listAccounts()
        XCTAssertEqual(listing.outcome, .keyRejected)

        do {
            _ = try await Self.usageCall(client)
            XCTFail("the call was sent")
        } catch {
            XCTAssertEqual(error as? CliProxyRefusal, .held)
        }
        do {
            _ = try await client.listAccounts()
            XCTFail("the list was sent")
        } catch {
            XCTAssertEqual(error as? CliProxyRefusal, .held)
        }
        let sent = await script.requests.count
        XCTAssertEqual(sent, 1)
    }

    // MARK: Three at once

    private static let delivered = #"{"status_code":200,"body":"{}"}"#

    func testAtMostThreeCallsAreUnderWay() async {
        await SerialScheduling.run {
            let turnstile = Turnstile()
            let script = CliProxyScript { _ in
                _ = await turnstile.pass()
                return (200, Self.delivered)
            }
            let client = cliProxyClient(script)
            let attempts = (1...5).map { _ in Attempt(client) }

            await SerialScheduling.settle()
            let first = await script.requests.count
            XCTAssertEqual(first, 3)
            await turnstile.release(2)
            await SerialScheduling.settle()
            let second = await script.requests.count
            XCTAssertEqual(second, 4, "one answer lets one call go")
            await turnstile.open()
            await SerialScheduling.settle()
            let all = await script.requests.count
            XCTAssertEqual(all, 5)
            for attempt in attempts {
                XCTAssertEqual(attempt.result?.outcome, .delivered)
                await attempt.finish()
            }
        }
    }

    /// The fourth call waits for a slot while the first is rejected. The rejection takes a moment
    /// to be recorded, and until then the slot must not be handed on.
    func testACallThatWaitedForASlotIsHeldAfterARejection() async {
        await SerialScheduling.run {
            let turnstile = Turnstile()
            let recording = Latch()
            let state = ServerState()
            let script = CliProxyScript { _ in
                if await turnstile.pass() == 1 { return (401, "") }
                return (200, Self.delivered)
            }
            let client = cliProxyClient(
                script,
                gate: { await state.maySend() },
                didReceive: {
                    await recording.wait()
                    await state.record($0)
                })
            let attempts = (1...4).map { _ in Attempt(client) }
            await SerialScheduling.settle()
            await turnstile.release(1)
            await SerialScheduling.settle()
            let whileRecording = await script.requests.count
            XCTAssertEqual(whileRecording, 3, "the slot was free before the rejection was recorded")

            await recording.open()
            await SerialScheduling.settle()
            XCTAssertEqual(attempts[3].error as? CliProxyRefusal, .held)
            let sent = await script.requests.count
            XCTAssertEqual(sent, 3)

            await turnstile.open()
            for attempt in attempts { await attempt.finish() }
        }
    }

    /// Two calls are under way. The first answer rejects the key, the second one is a lost
    /// connection, which alone would hold nothing back.
    func testALateFailureDoesNotLiftTheHoldOfARejectedKey() async {
        await SerialScheduling.run {
            let turnstile = Turnstile()
            let state = ServerState()
            let script = CliProxyScript { _ in
                if await turnstile.pass() == 1 { return (401, "") }
                return (nil, "")
            }
            let client = cliProxyClient(
                script, gate: { await state.maySend() }, didReceive: { await state.record($0) })
            let attempts = (1...2).map { _ in Attempt(client) }
            await SerialScheduling.settle()
            await turnstile.release(1)
            await SerialScheduling.settle()
            await turnstile.release(2)
            await SerialScheduling.settle()
            let recorded = await state.outcomes
            XCTAssertEqual(recorded, [.keyRejected, .unreachable])

            await turnstile.open()
            let next = Attempt(client)
            await SerialScheduling.settle()
            XCTAssertEqual(next.error as? CliProxyRefusal, .held)
            let sent = await script.requests.count
            XCTAssertEqual(sent, 2)
            for attempt in attempts + [next] { await attempt.finish() }
        }
    }

    func testACancelledWaiterLeavesAtOnceAndTakesNoSlot() async {
        await SerialScheduling.run {
            let turnstile = Turnstile()
            let script = CliProxyScript { _ in
                _ = await turnstile.pass()
                return (200, Self.delivered)
            }
            let client = cliProxyClient(script)
            let attempts = (1...5).map { _ in Attempt(client) }
            await SerialScheduling.settle()

            attempts[3].cancel()
            await SerialScheduling.settle()
            XCTAssertTrue(attempts[3].error is CancellationError, "still in the queue")
            let whileFull = await script.requests.count
            XCTAssertEqual(whileFull, 3, "a cancellation frees no slot")

            await turnstile.release(1)
            await SerialScheduling.settle()
            let afterOne = await script.requests.count
            XCTAssertEqual(afterOne, 4, "the slot went to the cancelled call")

            await turnstile.open()
            for attempt in attempts { await attempt.finish() }
        }
    }

    /// Every way out of a call is taken more often than there are slots. Afterwards there must be
    /// three of them, no fewer and no more.
    func testEveryWayOutGivesTheSlotBack() async {
        enum Way: CaseIterable { case delivered, stopped, lost, noKey, held, cancelled }
        actor Current {
            var way = Way.delivered
            func set(_ way: Way) { self.way = way }
        }
        await SerialScheduling.run {
            let current = Current()
            let turnstile = Turnstile()
            let script = CliProxyScript { _ in
                switch await current.way {
                case .stopped: return (404, "")
                case .lost: return (nil, "")
                case .cancelled: throw CancellationError()
                case .delivered, .noKey, .held:
                    _ = await turnstile.pass()
                    return (200, Self.delivered)
                }
            }
            let client = cliProxyClient(
                script,
                key: { await current.way == .noKey ? nil : cliProxyTestKey },
                gate: { await current.way != .held })

            for way in Way.allCases where way != .delivered {
                await current.set(way)
                for _ in 1...4 {
                    let attempt = Attempt(client)
                    await SerialScheduling.settle()
                    XCTAssertNotNil(attempt.ended, "\(way) kept a slot")
                    await attempt.finish()
                }
            }

            await current.set(.delivered)
            let before = await script.requests.count
            let attempts = (1...4).map { _ in Attempt(client) }
            await SerialScheduling.settle()
            let after = await script.requests.count
            XCTAssertEqual(after - before, 3)
            await turnstile.open()
            for attempt in attempts { await attempt.finish() }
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

    /// Never answers, so that the test alone decides what the delegate is told and when.
    private final class SilentProtocol: URLProtocol {
        private static let starts = AsyncStream<Void>.makeStream()

        /// Returns once for each request that has started.
        static func start() async {
            var iterator = starts.stream.makeAsyncIterator()
            _ = await iterator.next()
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() { Self.starts.continuation.yield() }
        override func stopLoading() {}
    }

    /// The delegate is told by hand, because sessions differ in when they call it.
    ///
    /// Break `exchange.answer == nil` in `cancel`: the request of the 403 is cancelled. Let
    /// `didReceive response` only allow the body: the 401 is not reported.
    func testAnAnswerFromBeforeTheCancellationCountsUnlessItIsA200() async throws {
        let configuration = CliProxyTransport.configuration()
        configuration.protocolClasses = [SilentProtocol.self]
        let cases: [(status: Int, outcome: CliProxyOutcome?)] = [(401, .keyRejected), (403, .banned), (200, nil)]
        for expected in cases {
            let name = "status \(expected.status)"
            let transport = CliProxyTransport(configuration: configuration)
            let session = transport.session
            let delegate = try XCTUnwrap(session.delegate as? CliProxySessionDelegate)
            let state = ServerState()
            let client = cliProxyClient(transport, didReceive: { await state.record($0) })
            let listing = Task { try await client.listAccounts() }
            await SilentProtocol.start()
            let running = await withCheckedContinuation { (continuation: CheckedContinuation<[URLSessionTask], Never>) in
                session.getAllTasks { continuation.resume(returning: $0) }
            }
            let task = try XCTUnwrap(running.first as? URLSessionDataTask, name)
            let response = try XCTUnwrap(HTTPURLResponse(
                url: XCTUnwrap(task.originalRequest?.url), statusCode: expected.status, httpVersion: "HTTP/1.1",
                headerFields: [:]))

            delegate.urlSession(session, dataTask: task, didReceive: response, completionHandler: { _ in })
            listing.cancel()
            if expected.status == 403 {
                XCTAssertEqual(task.state, .running, "its body tells whether this is a ban")
                delegate.urlSession(session, dataTask: task, didReceive: Data(#"{"error":"IP banned"}"#.utf8))
                delegate.urlSession(session, task: task, didCompleteWithError: nil)
            }
            let result = await listing.result
            task.cancel()

            let recorded = await state.outcomes
            if let outcome = expected.outcome {
                XCTAssertEqual(recorded, [outcome], name)
                XCTAssertEqual(try? result.get().outcome, outcome, name)
            } else {
                XCTAssertEqual(recorded, [], name)
                XCTAssertThrowsError(try result.get(), name) { XCTAssertTrue($0 is CancellationError, "\($0)") }
            }
        }
    }

    /// Sends two chunks, then ends, fails or stays open, as the path says.
    ///
    /// Large and with a content type: a session may hold back a short body without one to find out
    /// its type, and an answer that never ends would then never reach the delegate.
    private final class ChunkProtocol: URLProtocol {
        static let chunk = Data(String(repeating: "12345678", count: 512).utf8)

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard let url = request.url, let response = HTTPURLResponse(
                url: url, statusCode: url.path == "/rejected" ? 401 : 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])
            else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.chunk)
            client?.urlProtocol(self, didLoad: Self.chunk)
            switch url.path {
            case "/whole": client?.urlProtocolDidFinishLoading(self)
            case "/lost": client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            default: break
            }
        }
    }

    /// Fails the test instead of hanging it when `work` never ends.
    private func withDeadline<Value: Sendable>(
        _ work: @Sendable @escaping () async throws -> Value
    ) async throws -> Value {
        let ended = expectation(description: "the request ended")
        let task = Task {
            defer { ended.fulfill() }
            return try await work()
        }
        await fulfillment(of: [ended], timeout: 30)
        task.cancel()
        return try await task.value
    }

    /// Redirects the server's address to a second host, which would answer with a good list.
    private final class RedirectProtocol: URLProtocol {
        /// The hosts asked, in order. The unchecked conformance is sound because of the lock.
        final class Hosts: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [String] = []
            func append(_ host: String) { lock.withLock { values.append(host) } }
            func take() -> [String] {
                lock.withLock {
                    defer { values = [] }
                    return values
                }
            }
        }

        static let hosts = Hosts()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard let url = request.url, let target = URL(string: "https://evil.example.test/") else { return }
            Self.hosts.append(url.host ?? "")
            let redirects = url.host != target.host
            guard let response = HTTPURLResponse(
                url: url, statusCode: redirects ? 307 : 200, httpVersion: "HTTP/1.1",
                headerFields: redirects ? ["Location": target.absoluteString] : [:])
            else { return }
            #if !canImport(FoundationNetworking)
            // swift-corelibs-foundation traps here: there only its own HTTP protocol can redirect.
            if redirects {
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            }
            #endif
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !redirects { client?.urlProtocol(self, didLoad: Data(#"{"files":[]}"#.utf8)) }
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    /// On Linux this shows only that a 307 ends as an outcome; there the refusal itself is covered
    /// by `testTheSessionDelegateRefusesARedirect`.
    func testARedirectReachesNoSecondHost() async throws {
        let configuration = CliProxyTransport.configuration()
        configuration.protocolClasses = [RedirectProtocol.self]
        let client = cliProxyClient(CliProxyTransport(configuration: configuration))
        _ = RedirectProtocol.hosts.take()

        let listing = try await withDeadline { try await client.listAccounts() }
        XCTAssertEqual(listing.outcome, .redirected)
        XCTAssertEqual(RedirectProtocol.hosts.take(), ["proxy.example.test"])
    }

    /// The session itself tells the delegate of the response. Without `finish` in `didReceive
    /// response` this request ends only with the deadline.
    func testARejectionCountsWhileItsBodyIsStillOpen() async throws {
        let configuration = CliProxyTransport.configuration()
        configuration.protocolClasses = [ChunkProtocol.self]
        let transport = CliProxyTransport(configuration: configuration)
        let rejected = try XCTUnwrap(URL(string: "https://proxy.example.test/rejected"))
        let response = try await withDeadline { try await transport.send(URLRequest(url: rejected)).1 }
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 401)
    }

    func testTheSessionStopsReadingAboveTheLimit() async throws {
        let configuration = CliProxyTransport.configuration()
        configuration.protocolClasses = [ChunkProtocol.self]
        let whole = try XCTUnwrap(URL(string: "https://proxy.example.test/whole"))
        let lost = try XCTUnwrap(URL(string: "https://proxy.example.test/lost"))
        let endless = try XCTUnwrap(URL(string: "https://proxy.example.test/endless"))

        let size = ChunkProtocol.chunk.count
        let roomy = CliProxyTransport(configuration: configuration, bodyLimit: 2 * size)
        let (data, response) = try await roomy.send(URLRequest(url: whole))
        XCTAssertEqual(data, ChunkProtocol.chunk + ChunkProtocol.chunk)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        do {
            _ = try await roomy.send(URLRequest(url: lost))
            XCTFail("a lost connection is a failure")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
        }

        // This answer never ends, so only the limit can settle it.
        let small = CliProxyTransport(configuration: configuration, bodyLimit: size + 1)
        let cut = try await withDeadline { try await small.send(URLRequest(url: endless)).0 }
        XCTAssertGreaterThan(cut.count, size + 1)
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
        // The last one is the provider's own 401, which must not read as an expired sign-in.
        let failures: [(status: Int, body: String, message: CliProxyMessage)] = [
            (400, "", .credentialUnavailable), (502, "", .relayFailed), (200, "", .invalidResponse),
            (200, #"{"status_code":401,"body":""}"#, .providerRefused),
        ]
        let requests: [ProviderID: Int] = [.claude: 1, .codex: 1, .xai: 2, .antigravity: 3]
        for id in Self.providers {
            for failure in failures {
                let name = "\(id.rawValue) \(failure.message.rawValue)"
                let script = CliProxyScript { _ in (failure.status, failure.body) }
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
                       .codex: ProviderEndpoints.Codex.resetCreditsURL,
                       .antigravity: ProviderEndpoints.Antigravity.quotaURLs[2]]
        let failures: [(status: Int, body: String, message: CliProxyMessage)] = [
            (502, "", .relayFailed), (200, #"{"status_code":401,"body":""}"#, .providerRefused),
        ]
        for (id, url) in failing {
            for failure in failures {
                let name = "\(id.rawValue) \(failure.message.rawValue)"
                let working = server(Self.usage)
                let script = CliProxyScript { request in
                    if try cliProxyBody(request)["url"] as? String == url { return (failure.status, failure.body) }
                    let (data, _) = try await working.send(request)
                    return (200, String(decoding: data, as: UTF8.self))
                }
                let result = try await provider(id, bridge(script, id))
                    .fetchUsage(credentials: CliProxyClient.placeholderCredentials, attributes: Self.attributes)
                XCTAssertFalse(result.windows.isEmpty, name)
                XCTAssertEqual(result.status, .partial, name)
                XCTAssertEqual(result.errorMessage, failure.message.text, name)
                XCTAssertEqual(result.connectionStatus, .connected, name)
            }
        }
    }

    /// The copy of the count in the usage answer makes the reading complete, but not the request.
    func testAFailedCreditReadIsNamedAlsoWhenTheCountIsKnown() async throws {
        let script = CliProxyScript { request in
            guard try cliProxyBody(request)["url"] as? String == ProviderEndpoints.Codex.usageURL else { return (502, "") }
            let answer = try JSONSerialization.data(withJSONObject: ["status_code": 200, "body": """
                {"rate_limit":{"primary_window":{"used_percent":40,"limit_window_seconds":18000}},
                 "rate_limit_reset_credits":{"available_count":2}}
                """] as [String: Any])
            return (200, String(decoding: answer, as: UTF8.self))
        }
        let result = try await provider(.codex, bridge(script, .codex))
            .fetchUsage(credentials: CliProxyClient.placeholderCredentials, attributes: Self.attributes)
        XCTAssertEqual(result.windows.map(\.usedPercent), [40])
        XCTAssertEqual(result.resetCreditCount, 2)
        XCTAssertEqual(result.status, .partial)
        XCTAssertEqual(result.errorMessage, CliProxyMessage.relayFailed.text)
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

    /// A number or a boolean is no id: read as text, it could make two accounts one.
    func testAnIdentityCountsOnlyAsText() async throws {
        let script = server { url in
            switch url {
            case ProviderEndpoints.Claude.profileURL:
                return (200, [:], #"{"account":{"uuid":7,"email":true},"organization":{"uuid":8}}"#)
            case ProviderEndpoints.Antigravity.userInfoEndpoint:
                return (200, [:], #"{"id":9,"email":10}"#)
            case ProviderEndpoints.Xai.meURL:
                return (200, [:], #"{"user_id":11}"#)
            default:
                return (200, [:], #"{"account_id":12,"email":false}"#)
            }
        }
        for id in Self.providers {
            let read = try await cliProxyClient(script).profile(authIndex: "00000000000000a1", provider: id)
            XCTAssertEqual(read, CliProxyProfile(), id.rawValue)
        }
    }
}
