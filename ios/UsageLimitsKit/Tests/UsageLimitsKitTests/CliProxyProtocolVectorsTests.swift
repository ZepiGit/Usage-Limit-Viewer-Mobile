import XCTest
@testable import UsageLimitsKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The requests the app may make and how it reads the answers, proven against the vector files
/// the Android suite reads too. Requests and answers go through the real client, so a rule that
/// only its parser knows fails here.
final class CliProxyProtocolVectorsTests: XCTestCase {

    // MARK: - Requests

    private struct RequestFile: Decodable {
        let management: [Route]
        let deniedManagement: [DeniedRoute]
        let allowed: [Upstream]
        let denied: [DeniedUpstream]

        init(from decoder: Decoder) throws {
            let texts = ["description", "managementRule", "upstreamRule", "bodyRule", "schema"]
            try requireExactKeys(decoder, Set(texts + [
                "management", "deniedManagement", "allowed", "denied", "deniedBodies"]))
            let c = try decoder.container(keyedBy: Keys.self)
            for text in texts { _ = try c.decode(String.self, forKey: Keys(text)) }
            management = try c.decode([Route].self, forKey: Keys("management"))
            deniedManagement = try c.decode([DeniedRoute].self, forKey: Keys("deniedManagement"))
            allowed = try c.decode([Upstream].self, forKey: Keys("allowed"))
            denied = try c.decode([DeniedUpstream].self, forKey: Keys("denied"))
        }
    }

    private struct Route: Decodable {
        let method: String
        let route: String

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["method", "route"])
            let c = try decoder.container(keyedBy: Keys.self)
            method = try c.decode(String.self, forKey: Keys("method"))
            route = try c.decode(String.self, forKey: Keys("route"))
        }
    }

    private struct DeniedRoute: Decodable {
        let name: String
        let method: String
        let route: String

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "method", "route"])
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: Keys("name"))
            method = try c.decode(String.self, forKey: Keys("method"))
            route = try c.decode(String.self, forKey: Keys("route"))
        }
    }

    private struct Upstream: Decodable {
        let provider: ProviderID
        let method: String
        let url: String

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["provider", "method", "url"])
            let c = try decoder.container(keyedBy: Keys.self)
            provider = try c.decode(ProviderID.self, forKey: Keys("provider"))
            method = try c.decode(String.self, forKey: Keys("method"))
            url = try c.decode(String.self, forKey: Keys("url"))
        }
    }

    private struct DeniedUpstream: Decodable {
        let name: String
        let provider: ProviderID
        let method: String
        let url: String
        let authorization: String

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "provider", "method", "url", "authorization"])
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: Keys("name"))
            provider = try c.decode(ProviderID.self, forKey: Keys("provider"))
            method = try c.decode(String.self, forKey: Keys("method"))
            url = try c.decode(String.self, forKey: Keys("url"))
            authorization = try c.decode(String.self, forKey: Keys("authorization"))
        }
    }

    private func requestData() throws -> Data {
        try Data(contentsOf: SharedVectors.file("cliproxy-requests.json"))
    }

    private func requests() throws -> RequestFile {
        try SharedVectors.parse(RequestFile.self, from: requestData())
    }

    func testExactlyTheListedManagementRoutesAreAllowed() throws {
        let file = try requests()
        XCTAssertFalse(file.deniedManagement.isEmpty)
        XCTAssertEqual(
            CliProxyAllowlist.management.map { "\($0.method) \($0.route)" },
            file.management.map { "\($0.method) \($0.route)" })
        for route in file.management {
            XCTAssertTrue(CliProxyAllowlist.allowsManagement(method: route.method, route: route.route), route.route)
        }
        for route in file.deniedManagement {
            XCTAssertFalse(CliProxyAllowlist.allowsManagement(method: route.method, route: route.route), route.name)
        }
    }

    func testExactlyTheListedUpstreamRequestsAreSent() async throws {
        let file = try requests()
        XCTAssertEqual(
            CliProxyAllowlist.upstream.map { "\($0.provider.rawValue) \($0.method) \($0.url)" },
            file.allowed.map { "\($0.provider.rawValue) \($0.method) \($0.url)" })

        for request in file.allowed {
            let script = CliProxyScript { _ in (200, #"{"status_code":200,"body":""}"#) }
            let result = try await cliProxyClient(script).call(
                authIndex: "00000000000000a1", provider: request.provider, method: request.method,
                url: request.url, headers: ["Authorization": "Bearer $TOKEN$"], body: nil)
            XCTAssertEqual(result.outcome, .delivered, request.url)
            let sent = await script.requests
            XCTAssertEqual(sent.count, 1, request.url)
            let body = try cliProxyBody(sent[0])
            XCTAssertEqual(Set(body.keys), ["auth_index", "method", "url", "header"], request.url)
            XCTAssertEqual(body["url"] as? String, request.url)
            XCTAssertEqual(body["method"] as? String, request.method, request.url)
        }
    }

    func testADeniedUpstreamRequestNeverReachesTheTransport() async throws {
        let file = try requests()
        XCTAssertFalse(file.denied.isEmpty)
        for request in file.denied {
            let script = CliProxyScript { _ in (200, #"{"status_code":200,"body":""}"#) }
            do {
                _ = try await cliProxyClient(script).call(
                    authIndex: "00000000000000a1", provider: request.provider, method: request.method,
                    url: request.url, headers: ["Authorization": request.authorization], body: nil)
                XCTFail("sent: \(request.name)")
            } catch {
                XCTAssertEqual(error as? CliProxyRefusal, .notAllowed, request.name)
            }
            let sent = await script.requests.count
            XCTAssertEqual(sent, 0, request.name)
        }
    }

    /// Every denied body the parameters of `call` can express is refused there too, unsent.
    func testADeniedBodyNeverReachesTheTransport() async throws {
        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: requestData()) as? [String: Any])
        let vectors = try XCTUnwrap(file["deniedBodies"] as? [[String: Any]])
        var offered = 0
        for vector in vectors {
            XCTAssertEqual(Set(vector.keys).subtracting(["provider"]), ["name", "body"])
            let name = try XCTUnwrap(vector["name"] as? String)
            let denied = try XCTUnwrap(vector["body"] as? [String: Any], name)
            var provider = ProviderID.claude
            if let named = vector["provider"] {
                provider = try XCTUnwrap((named as? String).flatMap(ProviderID.init(rawValue:)), name)
            }
            XCTAssertFalse(CliProxyAllowlist.allowsCall(denied, provider: provider), name)
            guard Set(denied.keys).isSubset(of: ["auth_index", "method", "url", "header", "data"]) else { continue }

            offered += 1
            let script = CliProxyScript { _ in (200, #"{"status_code":200,"body":"{}"}"#) }
            do {
                _ = try await cliProxyClient(script).call(
                    authIndex: denied["auth_index"] as? String ?? "", provider: provider,
                    method: try XCTUnwrap(denied["method"] as? String, name),
                    url: try XCTUnwrap(denied["url"] as? String, name),
                    headers: try XCTUnwrap(denied["header"] as? [String: String], name),
                    body: denied["data"] as? String)
                XCTFail("sent: \(name)")
            } catch {
                XCTAssertEqual(error as? CliProxyRefusal, .notAllowed, name)
            }
            let sent = await script.requests.count
            XCTAssertEqual(sent, 0, name)
        }
        XCTAssertGreaterThan(offered, 0)
    }

    /// What the vectors do not state about the placeholder and the data.
    func testOnlyTheWholePlaceholderIsRefusedAndItCannotHide() {
        func allows(_ provider: ProviderID, _ method: String, _ url: String, data: String) -> Bool {
            CliProxyAllowlist.allowsCall([
                "auth_index": "00000000000000a1", "method": method, "url": url,
                "header": ["Authorization": "Bearer $TOKEN$"], "data": data,
            ], provider: provider)
        }
        let quota = ProviderEndpoints.Antigravity.quotaURLs[0]
        XCTAssertTrue(allows(.antigravity, "POST", quota, data: "$TOKEN"))
        // The mark makes one Character with the last sign, and the server still replaces it.
        XCTAssertFalse(allows(.antigravity, "POST", quota, data: "$TOKEN$\u{301}"))
        XCTAssertFalse(allows(.claude, "GET", ProviderEndpoints.Claude.usageURL, data: ""))
    }

    // MARK: - Responses

    private struct ResponseFile: Decodable {
        let list: [ListVector]
        let call: [CallVector]
        let readings: [ReadingVector]
        let gate: [GateVector]
        let recording: [RecordingVector]
        let messages: [String: String]

        init(from decoder: Decoder) throws {
            let texts = ["description", "textRule", "statusRule", "listRule", "entryRule", "reconcileRule",
                         "callRule", "readingsRule", "gateRule", "messagesRule", "schema"]
            try requireExactKeys(decoder, Set(texts + ["list", "call", "readings", "gate", "recording", "messages"]))
            let c = try decoder.container(keyedBy: Keys.self)
            for text in texts { _ = try c.decode(String.self, forKey: Keys(text)) }
            list = try c.decode([ListVector].self, forKey: Keys("list"))
            call = try c.decode([CallVector].self, forKey: Keys("call"))
            readings = try c.decode([ReadingVector].self, forKey: Keys("readings"))
            gate = try c.decode([GateVector].self, forKey: Keys("gate"))
            recording = try c.decode([RecordingVector].self, forKey: Keys("recording"))
            messages = try c.decode([String: String].self, forKey: Keys("messages"))
        }
    }

    private struct ListVector: Decodable {
        let name: String
        let status: Int?
        let body: String
        let outcome: CliProxyOutcome
        let credentials: [Entry]?

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "status", "body", "outcome", "credentials"])
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: Keys("name"))
            status = try c.decodeIfPresent(Int.self, forKey: Keys("status"))
            body = try c.decode(String.self, forKey: Keys("body"))
            outcome = try c.decode(CliProxyOutcome.self, forKey: Keys("outcome"))
            credentials = try c.decodeIfPresent([Entry].self, forKey: Keys("credentials"))
        }
    }

    private struct Entry: Decodable {
        let value: CliProxyListEntry

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            if c.contains(Keys("unsupported")) {
                try requireExactKeys(decoder, ["id", "unsupported", "enabled"])
                value = .unsupported(CliProxyUnsupportedCredential(
                    id: try c.decode(String.self, forKey: Keys("id")),
                    type: try c.decode(String.self, forKey: Keys("unsupported")),
                    enabled: try c.decode(Bool.self, forKey: Keys("enabled"))))
                return
            }
            try requireExactKeys(decoder, [
                "id", "authIndex", "provider", "email", "workspace", "project", "plan", "enabled", "needsSignIn"])
            value = .supported(CliProxyCredential(
                id: try c.decode(String.self, forKey: Keys("id")),
                authIndex: try c.decodeIfPresent(String.self, forKey: Keys("authIndex")),
                provider: try c.decode(ProviderID.self, forKey: Keys("provider")),
                email: try c.decodeIfPresent(String.self, forKey: Keys("email")),
                workspace: try c.decodeIfPresent(String.self, forKey: Keys("workspace")),
                project: try c.decodeIfPresent(String.self, forKey: Keys("project")),
                plan: try c.decodeIfPresent(String.self, forKey: Keys("plan")),
                enabled: try c.decode(Bool.self, forKey: Keys("enabled")),
                needsSignIn: try c.decode(Bool.self, forKey: Keys("needsSignIn"))))
        }
    }

    private struct CallVector: Decodable {
        let name: String
        let status: Int?
        let body: String
        let outcome: CliProxyOutcome
        let delivered: Delivered?

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "status", "body", "outcome", "delivered"])
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: Keys("name"))
            status = try c.decodeIfPresent(Int.self, forKey: Keys("status"))
            body = try c.decode(String.self, forKey: Keys("body"))
            outcome = try c.decode(CliProxyOutcome.self, forKey: Keys("outcome"))
            delivered = try c.decodeIfPresent(Delivered.self, forKey: Keys("delivered"))
        }
    }

    private struct Delivered: Decodable {
        let status: Int
        let retryAfter: String?
        let body: String

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["status", "retryAfter", "body"])
            let c = try decoder.container(keyedBy: Keys.self)
            status = try c.decode(Int.self, forKey: Keys("status"))
            retryAfter = try c.decodeIfPresent(String.self, forKey: Keys("retryAfter"))
            body = try c.decode(String.self, forKey: Keys("body"))
        }
    }

    private struct ReadingVector: Decodable {
        let name: String
        let needsSignIn: Bool
        let outcome: CliProxyOutcome?
        let innerStatus: Int?
        let send: Bool
        let message: String?
        let connection: String
        let stored: Bool

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, [
                "name", "needsSignIn", "outcome", "innerStatus", "send", "message", "connection", "stored"])
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: Keys("name"))
            needsSignIn = try c.decode(Bool.self, forKey: Keys("needsSignIn"))
            outcome = try c.decodeIfPresent(CliProxyOutcome.self, forKey: Keys("outcome"))
            innerStatus = try c.decodeIfPresent(Int.self, forKey: Keys("innerStatus"))
            send = try c.decode(Bool.self, forKey: Keys("send"))
            message = try c.decodeIfPresent(String.self, forKey: Keys("message"))
            connection = try c.decode(String.self, forKey: Keys("connection"))
            stored = try c.decode(Bool.self, forKey: Keys("stored"))
        }
    }

    private struct GateVector: Decodable {
        let name: String
        let last: CliProxyOutcome?
        let minutesSince: Int
        let trigger: String
        let send: Bool

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "last", "minutesSince", "trigger", "send"])
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: Keys("name"))
            last = try c.decodeIfPresent(CliProxyOutcome.self, forKey: Keys("last"))
            minutesSince = try c.decode(Int.self, forKey: Keys("minutesSince"))
            trigger = try c.decode(String.self, forKey: Keys("trigger"))
            send = try c.decode(Bool.self, forKey: Keys("send"))
        }
    }

    private struct RecordingVector: Decodable {
        let name: String
        let stored: CliProxyOutcome?
        let minutesSince: Int
        let received: CliProxyOutcome
        let kept: String

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["name", "stored", "minutesSince", "received", "kept"])
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: Keys("name"))
            stored = try c.decodeIfPresent(CliProxyOutcome.self, forKey: Keys("stored"))
            minutesSince = try c.decode(Int.self, forKey: Keys("minutesSince"))
            received = try c.decode(CliProxyOutcome.self, forKey: Keys("received"))
            kept = try c.decode(String.self, forKey: Keys("kept"))
        }
    }

    private func responses() throws -> ResponseFile {
        try SharedVectors.parse(
            ResponseFile.self, from: Data(contentsOf: SharedVectors.file("cliproxy-responses.json")))
    }

    func testEveryListAnswerIsReadAsTheVectorsSay() async throws {
        let vectors = try responses().list
        XCTAssertFalse(vectors.isEmpty)
        for vector in vectors {
            let script = CliProxyScript { _ in (vector.status, vector.body) }
            let listing = try await cliProxyClient(script).listAccounts()
            XCTAssertEqual(listing.outcome, vector.outcome, vector.name)
            XCTAssertEqual(listing.entries, vector.credentials?.map(\.value), vector.name)
            let sent = await script.requests.count
            XCTAssertEqual(sent, 1, vector.name)
        }
    }

    func testEveryCallAnswerIsReadAsTheVectorsSay() async throws {
        let vectors = try responses().call
        XCTAssertFalse(vectors.isEmpty)
        for vector in vectors {
            let script = CliProxyScript { _ in (vector.status, vector.body) }
            let result = try await cliProxyClient(script).call(
                authIndex: "00000000000000a1", provider: .claude, method: "GET",
                url: ProviderEndpoints.Claude.usageURL, headers: ["Authorization": "Bearer $TOKEN$"], body: nil)
            XCTAssertEqual(result.outcome, vector.outcome, vector.name)
            var delivery: CliProxyDelivery?
            if case .delivered(let value) = result { delivery = value }
            XCTAssertEqual(delivery?.status, vector.delivered?.status, vector.name)
            XCTAssertEqual(delivery?.retryAfter, vector.delivered?.retryAfter, vector.name)
            XCTAssertEqual(delivery?.body, vector.delivered?.body, vector.name)
            let sent = await script.requests.count
            XCTAssertEqual(sent, 1, vector.name)
        }
    }

    func testEveryReadingIsStoredAsTheVectorsSay() throws {
        let vectors = try responses().readings
        XCTAssertFalse(vectors.isEmpty)
        for vector in vectors {
            let unsent = CliProxyReading.withoutRequest(needsSignIn: vector.needsSignIn)
            XCTAssertEqual(unsent == nil, vector.send, vector.name)
            let reading: CliProxyReading
            if let unsent {
                reading = unsent
            } else {
                let outcome = try XCTUnwrap(vector.outcome, vector.name)
                reading = .after(outcome, innerStatus: vector.innerStatus)
                XCTAssertEqual(outcome.stopsPass, !vector.stored, vector.name)
            }
            XCTAssertEqual(reading.message?.rawValue, vector.message, vector.name)
            XCTAssertEqual(reading.connection.rawValue, vector.connection, vector.name)
            XCTAssertEqual(reading.stored, vector.stored, vector.name)
        }
    }

    func testTheGateAnswersAsTheVectorsSay() throws {
        let vectors = try responses().gate
        XCTAssertFalse(vectors.isEmpty)
        let now = Date(timeIntervalSince1970: 1_767_225_600)
        for vector in vectors {
            let trigger = try XCTUnwrap(CliProxyGate.Trigger(rawValue: vector.trigger), vector.name)
            XCTAssertEqual(
                CliProxyGate.maySend(last: vector.last, minutesSince: vector.minutesSince, trigger: trigger),
                vector.send, vector.name)
            // The same answer from the stored time, anywhere inside that minute.
            for seconds in [0.0, 59.0] {
                let time = now.addingTimeInterval(-(Double(vector.minutesSince) * 60 + seconds))
                XCTAssertEqual(
                    CliProxyGate.maySend(last: vector.last, at: time, now: now, trigger: trigger),
                    vector.send, "\(vector.name), \(seconds) s into the minute")
            }
        }
    }

    func testWhichOutcomeStaysStoredIsAsTheVectorsSay() throws {
        let vectors = try responses().recording
        XCTAssertFalse(vectors.isEmpty)
        let now = Date(timeIntervalSince1970: 1_767_225_600)
        for vector in vectors {
            XCTAssertTrue(["stored", "received"].contains(vector.kept), vector.name)
            let isReplaced = vector.kept == "received"
            XCTAssertEqual(
                CliProxyGate.replaces(vector.stored, minutesSince: vector.minutesSince, with: vector.received),
                isReplaced, vector.name)
            for seconds in [0.0, 59.0] {
                let time = now.addingTimeInterval(-(Double(vector.minutesSince) * 60 + seconds))
                XCTAssertEqual(
                    CliProxyGate.replaces(vector.stored, at: time, now: now, with: vector.received),
                    isReplaced, "\(vector.name), \(seconds) s into the minute")
            }
        }
    }

    func testEverySentenceIsTheSharedOne() throws {
        let messages = try responses().messages
        XCTAssertEqual(Set(messages.keys), Set(CliProxyMessage.allCases.map(\.rawValue)))
        for message in CliProxyMessage.allCases {
            XCTAssertEqual(message.text, messages[message.rawValue], message.rawValue)
            XCTAssertFalse(message.text.lowercased().contains("expired"), message.rawValue)
        }
    }

    // MARK: - Types the vectors do not cover

    func testANumberIsNotABooleanAndABooleanIsNotANumber() {
        func listing(_ extra: String, disabled: String = "false") -> CliProxyListing {
            CliProxyListing(status: 200, body: Data("""
                {"files": [{"id": "a.json", "type": "copilot", "disabled": \(disabled)}]\(extra)}
                """.utf8))
        }
        XCTAssertEqual(listing("").outcome, .complete)
        XCTAssertEqual(listing("", disabled: "0").outcome, .incomplete)
        XCTAssertEqual(listing("", disabled: "1").outcome, .incomplete)
        XCTAssertEqual(listing(#", "has_more": 0"#).outcome, .incomplete)
        XCTAssertEqual(listing(#", "has_more": null"#).outcome, .incomplete)
        XCTAssertEqual(listing(#", "total": true"#).outcome, .incomplete)
        XCTAssertEqual(listing(#", "total": null"#).outcome, .incomplete)
        XCTAssertEqual(
            CliProxyCallResult(status: 200, body: Data(#"{"status_code": true, "body": ""}"#.utf8)),
            .failed(.invalidResponse))
    }
}
