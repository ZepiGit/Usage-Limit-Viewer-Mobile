#if DEBUG
import Foundation
import UsageLimitsKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A CLIProxyAPI server that answers from memory, with a seeded or initially empty register.
/// Nothing here opens a connection, the app group or the keychain.
enum CliProxyFixture {
    private static var isEnabled: Bool {
        UsageLimitsApp.isUITesting && ProcessInfo.processInfo.arguments.contains("-fixture-cliproxy")
    }

    // Starting empty exercises the container's own sync and removal, not just the Settings state.
    private static let startsEmpty = ProcessInfo.processInfo.arguments.contains("-cliproxy-start-empty")
    static var service: (any CliProxyService)? { isEnabled && !startsEmpty ? Service() : nil }

    static func container() -> UsageLimitsContainer? {
        guard isEnabled else { return nil }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cliproxy-fixture")
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if startsEmpty {
            return UsageLimitsContainer(
                directory: directory, credentials: InMemoryCredentialStore(), transport: Server())
        }
        let register = """
            [{"account":{"id":"codex:fixture","provider":"codex","externalAccountID":"cliproxy:fixture",
              "displayName":"Codex","credentialReference":"cliproxy:none","createdAt":"2026-09-01T00:00:00Z",
              "attributes":{"source":"cliproxy"}},
              "snapshot":{"accountID":"codex:fixture","fetchedAt":"2026-09-01T00:00:00Z","status":"failed",
              "windows":[],"resetCreditCount":1,"applicableResetCreditCount":1,
              "errorMessage":"\(CliProxyMessage.signInRequired.text)","connectionStatus":"reconnectRequired"}}]
            """
        try? Data(register.utf8).write(to: directory.appendingPathComponent(AccountRepository.fileName))
        return UsageLimitsContainer(
            directory: directory, credentials: InMemoryCredentialStore(), transport: NoNetwork())
    }

    private struct Server: HTTPTransport {
        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            guard let url = request.url, url.path.hasSuffix("/credentials"),
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key",
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            else { throw URLError(.notConnectedToInternet) }
            // Both are enabled but need a sign-in, so the list alone is enough for the sync.
            let list = """
                {"files":[
                  {"id":"one","type":"codex","auth_index":"one","email":"a@example.test","disabled":false,"requires_sign_in":true},
                  {"id":"two","type":"claude","auth_index":"two","email":"b@example.test","disabled":false,"requires_sign_in":true}
                ]}
                """
            return (Data(list.utf8), response)
        }
    }

    private struct NoNetwork: HTTPTransport {
        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            throw URLError(.notConnectedToInternet)
        }
    }

    private actor Service: CliProxyService {
        private var current = CliProxyState()

        init() {
            if ProcessInfo.processInfo.arguments.contains("-cliproxy-connected") {
                current = CliProxyState(address: "https://proxy.example.test", outcome: .complete, accounts: [
                    CliProxyAccountEntry(id: "codex:fixture", provider: .codex, maskedEmail: nil, status: .needsSignIn)
                ])
            }
        }

        func state() -> CliProxyState { current }

        func connect(address: String, key: String) -> CliProxyConnectResult {
            switch CliProxyAddress.parse(address) {
            case .failure(let error): return .invalidAddress(error)
            case .success(let parsed):
                guard !key.isEmpty else { return .keyMissing }
                guard key == "fixture-key" else { return .answered(.banned) }
                current = CliProxyState(
                    address: parsed.base, outcome: .complete, checkedAt: Date(),
                    accounts: [
                        CliProxyAccountEntry(id: "one", provider: .codex, maskedEmail: "a***@example.test", status: .synced),
                        CliProxyAccountEntry(id: "two", provider: .xai, maskedEmail: nil, status: .removed),
                    ],
                    unsupported: [CliProxyUnsupportedType(type: "copilot", count: 2)])
                return .answered(.complete)
            }
        }

        func test() -> CliProxyOutcome? { current.outcome }

        func removeServer() async throws {
            try await UsageStore.sharedContainer?.cliProxy.removeServer()
            current = CliProxyState()
        }

        func restoreAccount(id: String) {
            current.accounts = current.accounts.map {
                $0.id == id ? CliProxyAccountEntry(id: $0.id, provider: $0.provider, maskedEmail: $0.maskedEmail, status: .synced) : $0
            }
        }
    }
}
#endif
