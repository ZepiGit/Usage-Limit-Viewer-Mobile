import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The only code that sends the management key, which is an administrator key for the whole
// server. It goes into the outer Authorization header of a request to the stored address and
// nowhere else: not into an error, a description or a field.

// MARK: - Errors

/// Why the app itself sent nothing.
enum CliProxyRefusal: Error, Equatable, SettledTransportError {
    /// The request is not on the allowlist.
    case notAllowed
    /// The gate is closed, after a rejected key or during a ban.
    case held
    /// There is no key, it could not be read, or it cannot be a header value.
    case keyUnavailable

    var stopsFurtherRequests: Bool { true }
}

/// An api-call that failed for this account only, or whose provider refused the server's sign-in.
/// Its description is the sentence to store.
struct CliProxyAccountError: Equatable, SettledTransportError, CustomStringConvertible {
    let message: CliProxyMessage

    var stopsFurtherRequests: Bool { false }
    var errorDescription: String? { message.text }
    var description: String { message.text }
}

/// An outcome about the server. It ends the pass and is stored with the server, never with an
/// account.
struct CliProxyPassStopped: Equatable, SettledTransportError {
    let outcome: CliProxyOutcome

    var stopsFurtherRequests: Bool { true }
}

// MARK: - Client

/// Talks to one CLIProxyAPI server.
///
/// Every request is sent once: no retry, no redirect. What the server answers is an outcome; only
/// cancellation and `CliProxyRefusal` are thrown.
struct CliProxyClient: Sendable {
    /// A larger answer counts as unreadable.
    static let bodyLimit = 8 * 1024 * 1024
    /// Longer than the server's own 60 s for the provider, so that its answer still arrives.
    static let timeout: TimeInterval = 70
    static let maximumCalls = 3

    let address: CliProxyAddress
    /// Shared by all copies of this client.
    private let slots = CliProxySlots(CliProxyClient.maximumCalls)
    private let key: @Sendable () async throws -> String?
    private let gate: @Sendable () async -> Bool
    private let didReceive: @Sendable (CliProxyOutcome) async -> Void
    private let transport: any HTTPTransport

    /// - Parameters:
    ///   - key: reads the management key, once per request. It is never kept.
    ///   - gate: whether a request may leave now. Asked last, directly before each send.
    ///   - didReceive: told every list outcome and every call outcome that stops the pass, before
    ///     the caller gets it. Recording it where `gate` looks is what stops a request that was
    ///     waiting meanwhile.
    ///   - transport: anything but the default is for tests; another one might follow a redirect
    ///     and take the key along.
    init(
        address: CliProxyAddress,
        key: @Sendable @escaping () async throws -> String?,
        gate: @Sendable @escaping () async -> Bool,
        didReceive: @Sendable @escaping (CliProxyOutcome) async -> Void,
        transport: any HTTPTransport = CliProxyTransport()
    ) {
        self.address = address
        self.key = key
        self.gate = gate
        self.didReceive = didReceive
        self.transport = transport
    }

    func listAccounts() async throws -> CliProxyListing {
        let answer = try await exchange(method: "GET", route: "/credentials", call: nil)
        let listing = CliProxyListing(status: answer.status, body: answer.body)
        await didReceive(listing.outcome)
        return listing
    }

    /// Lets the server send one request with the token of the credential `authIndex`. At most
    /// `maximumCalls` are under way at once; the others wait.
    ///
    /// Throws `CliProxyRefusal.notAllowed` for anything outside the allowlist. `headers` must
    /// carry the placeholder as Authorization and no Host.
    func call(
        authIndex: String,
        provider: ProviderID,
        method: String,
        url: String,
        headers: [String: String],
        body: String?
    ) async throws -> CliProxyCallResult {
        var payload: [String: Any] = ["auth_index": authIndex, "method": method, "url": url, "header": headers]
        if let body { payload["data"] = body }
        try await slots.acquire()
        // After `didReceive`, so that the call this lets in finds a stop already recorded.
        defer { slots.release() }
        let answer = try await exchange(method: "POST", route: "/requests/api-call", call: (payload, provider))
        let result = CliProxyCallResult(status: answer.status, body: answer.body)
        if result.outcome.stopsPass { await didReceive(result.outcome) }
        return result
    }

    /// The one place a request is checked, given the key and sent. A nil status is a transport
    /// failure.
    private func exchange(
        method: String, route: String, call: (payload: [String: Any], provider: ProviderID)?
    ) async throws -> (status: Int?, body: Data) {
        guard CliProxyAllowlist.allowsManagement(method: method, route: route),
              call.map({ CliProxyAllowlist.allowsCall($0.payload, provider: $0.provider) }) ?? true,
              let url = URL(string: address.base + "/v8/management" + route)
        else { throw CliProxyRefusal.notAllowed }

        var request = URLRequest(
            url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.timeout)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let call {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(
                withJSONObject: call.payload, options: [.sortedKeys, .withoutEscapingSlashes])
        }
        let managementKey = try await currentKey()
        request.setValue("Bearer " + managementKey, forHTTPHeaderField: "Authorization")

        // Last, so that nothing this request waited for can outdate the answer.
        guard await gate() else { throw CliProxyRefusal.held }
        try Task.checkCancellation()
        do {
            let (data, response) = try await transport.send(request)
            guard let status = (response as? HTTPURLResponse)?.statusCode else { return (nil, Data()) }
            return (status, data.count > Self.bodyLimit ? Data() : data)
        } catch let error where error is CancellationError || (error as? URLError)?.code == .cancelled {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return (nil, Data())
        }
    }

    private func currentKey() async throws -> String {
        let stored: String?
        do {
            stored = try await key()
        } catch let error as CancellationError {
            throw error
        } catch {
            throw CliProxyRefusal.keyUnavailable
        }
        guard let stored, Self.canSend(key: stored) else { throw CliProxyRefusal.keyUnavailable }
        return stored
    }

    /// Outside printable ASCII no header can carry the key; a line break would even start another
    /// header.
    static func canSend(key: String) -> Bool {
        key.unicodeScalars.allSatisfy { (" "..."~").contains($0) } && key.unicodeScalars.contains { $0 != " " }
    }
}

/// Admits a fixed number of holders and lets the others wait in order. The unchecked conformance
/// is sound because `free` and `waiting` are only touched under the lock.
final class CliProxySlots: @unchecked Sendable {
    private let lock = NSLock()
    private var free: Int
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

    init(_ count: Int) {
        free = count
    }

    /// Returns with a slot, which the caller must release, or throws `CancellationError` without one.
    func acquire() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let settled = lock.withLock { () -> Result<Void, any Error>? in
                    // Under the lock: a cancellation from before found nobody in the queue, and a
                    // later one waits for the lock and then finds this caller there.
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if free > 0 {
                        free -= 1
                        return .success(())
                    }
                    waiting.append((id, continuation))
                    return nil
                }
                if let settled { continuation.resume(with: settled) }
            }
        } onCancel: {
            let left = lock.withLock { () -> CheckedContinuation<Void, any Error>? in
                guard let index = waiting.firstIndex(where: { $0.id == id }) else { return nil }
                return waiting.remove(at: index).continuation
            }
            left?.resume(throwing: CancellationError())
        }
    }

    /// Hands the slot to the first in the queue. It never becomes free in between, so nobody who
    /// comes later can overtake.
    func release() {
        let next = lock.withLock { () -> CheckedContinuation<Void, any Error>? in
            guard waiting.isEmpty else { return waiting.removeFirst().continuation }
            free += 1
            return nil
        }
        next?.resume()
    }
}

// MARK: - Bridge to the provider clients

extension CliProxyClient {
    /// What a provider client gets for a synced account: the placeholder, never a token.
    static let placeholderCredentials = OAuthCredentials(accessToken: CliProxyAllowlist.tokenPlaceholder)

    /// An HTTP client whose every request travels through the server with the token of one
    /// credential. `ClaudeClient`, `CodexClient`, `XaiClient` and `AntigravityClient` work on it
    /// unchanged; renewing a token or spending a credit through it is refused unsent.
    func httpClient(
        authIndex: String,
        provider: ProviderID,
        now: @Sendable @escaping () -> Date = { Date() }
    ) -> UsageHTTPClient {
        UsageHTTPClient(
            transport: CliProxyCredentialTransport(client: self, authIndex: authIndex, provider: provider),
            maxRetries: 0,
            now: now)
    }
}

/// Turns a provider client's request into an api-call for one credential, and the provider's
/// answer back into a response.
struct CliProxyCredentialTransport: HTTPTransport {
    let client: CliProxyClient
    let authIndex: String
    let provider: ProviderID

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url, let method = request.httpMethod else { throw CliProxyRefusal.notAllowed }
        var headers = (request.allHTTPHeaderFields ?? [:]).filter {
            !["authorization", "host"].contains($0.key.lowercased())
        }
        headers["Authorization"] = CliProxyAllowlist.authorization
        var body: String?
        if let data = request.httpBody {
            guard let text = String(data: data, encoding: .utf8) else { throw CliProxyRefusal.notAllowed }
            body = text
        }

        let result = try await client.call(
            authIndex: authIndex, provider: provider, method: method, url: url.absoluteString,
            headers: headers, body: body)
        switch result {
        case .delivered(let delivery):
            // As a 401 the provider client would report an expired sign-in and ask for a renewal,
            // but the sign-in is the server's and this app has nothing to renew.
            if delivery.status == 401 { throw CliProxyAccountError(message: .providerRefused) }
            guard let response = HTTPURLResponse(
                url: url, statusCode: delivery.status, httpVersion: "HTTP/1.1", headerFields: delivery.headers)
            else { throw CliProxyAccountError(message: .invalidResponse) }
            return (Data(delivery.body.utf8), response)
        case .failed(let outcome):
            if !outcome.stopsPass, let message = outcome.message { throw CliProxyAccountError(message: message) }
            throw CliProxyPassStopped(outcome: outcome)
        }
    }
}

// MARK: - Identity

/// What a provider says about the account behind a credential. Nil means it did not say.
struct CliProxyProfile: Sendable, Equatable {
    /// The id a direct sign-in stores. Codex has none.
    var stableID: String?
    /// The Claude organization or the Codex workspace.
    var workspace: String?
    var email: String?
    /// A label, not the raw tier. Claude only.
    var plan: String?
}

extension CliProxyClient {
    /// Asks the provider who a credential belongs to, with one read.
    ///
    /// - Parameter attributes: as for `fetchUsage`; Codex takes its `chatgpt_account_id` from it.
    func profile(
        authIndex: String, provider: ProviderID, attributes: [String: String] = [:]
    ) async throws -> CliProxyProfile {
        let http = httpClient(authIndex: authIndex, provider: provider)
        switch provider {
        case .claude:
            let payload = try await Self.object(
                http, url: ProviderEndpoints.Claude.profileURL,
                headers: ["anthropic-beta": ProviderEndpoints.Claude.betaHeader], endpoint: "claude profile")
            let account = JSONSupport.object(payload, "account")
            return CliProxyProfile(
                stableID: CliProxyJSON.text(account, "uuid"),
                workspace: CliProxyJSON.text(JSONSupport.object(payload, "organization"), "uuid"),
                email: CliProxyJSON.text(account, "email"),
                plan: ClaudeUsageParser.parsePlan(payload))
        case .antigravity:
            let payload = try await Self.object(
                http, url: ProviderEndpoints.Antigravity.userInfoEndpoint, endpoint: "google userinfo")
            return CliProxyProfile(
                stableID: CliProxyJSON.text(payload, "id"), email: CliProxyJSON.text(payload, "email"))
        case .xai:
            let payload = try await Self.object(http, url: ProviderEndpoints.Xai.meURL, endpoint: "xai me")
            return CliProxyProfile(stableID: CliProxyJSON.text(payload, "user_id"))
        case .codex:
            let payload = try await CodexClient(httpClient: http).usagePayload(
                headers: CodexClient.usageHeaders(
                    credentials: Self.placeholderCredentials, attributes: attributes))
            return CliProxyProfile(
                workspace: CliProxyJSON.text(payload, "account_id"), email: CliProxyJSON.text(payload, "email"))
        case .kimi, .devin, .meta, .zai, .opencode, .ollama, .minimax, .ccode:
            throw CliProxyRefusal.notAllowed
        }
    }

    private static func object(
        _ http: UsageHTTPClient, url: String, headers: [String: String] = [:], endpoint: String
    ) async throws -> [String: Any] {
        let response = try await ProviderHTTP.request(
            http, url: url, headers: headers.merging(["Accept": "application/json"]) { own, _ in own },
            endpoint: endpoint)
        return try ProviderHTTP.decodeObject(response.body, endpoint: endpoint)
    }
}

// MARK: - Production transport

/// The connection to the server: a session of its own that keeps nothing and follows nothing.
final class CliProxyTransport: HTTPTransport {
    let session: URLSession
    private let receiver: CliProxySessionDelegate

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = CliProxyClient.timeout
        return configuration
    }

    init(
        configuration: URLSessionConfiguration = CliProxyTransport.configuration(),
        bodyLimit: Int = CliProxyClient.bodyLimit
    ) {
        let receiver = CliProxySessionDelegate(bodyLimit: bodyLimit)
        self.receiver = receiver
        session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: nil)
    }

    deinit {
        // A session keeps its delegate alive until it is invalidated.
        session.finishTasksAndInvalidate()
    }

    /// Stops reading once the body is over the limit and returns what came so far, which is then
    /// longer than the limit.
    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                receiver.start(task, continuation)
                // A cancellation from before `start` found nothing to cancel.
                if Task.isCancelled { receiver.cancel(task) }
            }
        } onCancel: {
            receiver.cancel(task)
        }
    }
}

/// Collects the answers of one session and refuses every redirect. The unchecked conformance is
/// sound because `exchanges` is only touched under the lock.
final class CliProxySessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Exchange {
        let continuation: CheckedContinuation<(Data, URLResponse), any Error>
        var data = Data()
        /// A response other than 200. Once it is here it counts, whatever happens afterwards.
        var answer: URLResponse?
        var isCancelled = false
    }

    private let bodyLimit: Int
    private let lock = NSLock()
    private var exchanges: [Int: Exchange] = [:]

    init(bodyLimit: Int) {
        self.bodyLimit = bodyLimit
    }

    /// Registered and resumed as one step, so that `cancel` only ever meets a running task.
    func start(_ task: URLSessionTask, _ continuation: CheckedContinuation<(Data, URLResponse), any Error>) {
        lock.withLock {
            exchanges[task.taskIdentifier] = Exchange(continuation: continuation)
            task.resume()
        }
    }

    /// Does nothing before `start`: the session would report the end to nobody, and the waiting
    /// caller would never hear of it. Nothing either after an answer other than 200: cut off, a
    /// rejected key would not be recorded and the next pass would send it again.
    func cancel(_ task: URLSessionTask) {
        let isOpen = lock.withLock { () -> Bool in
            guard let exchange = exchanges[task.taskIdentifier], exchange.answer == nil else { return false }
            exchanges[task.taskIdentifier]?.isCancelled = true
            return true
        }
        if isOpen { task.cancel() }
    }

    private func finish(_ task: URLSessionTask, error: (any Error)?) {
        guard let exchange = lock.withLock({ exchanges.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let answer = exchange.answer {
            exchange.continuation.resume(returning: (exchange.data, answer))
        } else if let error {
            exchange.continuation.resume(throwing: error)
        } else if let response = task.response {
            exchange.continuation.resume(returning: (exchange.data, response))
        } else {
            exchange.continuation.resume(throwing: URLError(.badServerResponse))
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let status = (response as? HTTPURLResponse)?.statusCode, status != 200 else {
            completionHandler(.allow)
            return
        }
        // Only the body of a 403 says more than its status: whether it is a ban.
        let needsBody = status == 403
        lock.withLock {
            // The body of a request that is already cancelled does not arrive any more.
            if needsBody, exchanges[dataTask.taskIdentifier]?.isCancelled == true { return }
            exchanges[dataTask.taskIdentifier]?.answer = response
        }
        if needsBody {
            completionHandler(.allow)
            return
        }
        finish(dataTask, error: nil)
        completionHandler(.cancel)
        // swift-corelibs-foundation ignores what the handler is given.
        dataTask.cancel()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let isOverLimit = lock.withLock { () -> Bool in
            guard exchanges[dataTask.taskIdentifier] != nil else { return false }
            exchanges[dataTask.taskIdentifier]?.data.append(data)
            return (exchanges[dataTask.taskIdentifier]?.data.count ?? 0) > bodyLimit
        }
        guard isOverLimit else { return }
        finish(dataTask, error: nil)
        dataTask.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        finish(task, error: error)
    }
}
