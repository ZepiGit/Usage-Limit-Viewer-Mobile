#if DEBUG
import Foundation
import UsageLimitsKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A CLIProxyAPI server that answers from memory, and one account that came from it. Nothing here
/// opens a connection, the app group or the keychain.
enum CliProxyFixture {
    private static var isEnabled: Bool {
        UsageLimitsApp.isUITesting && ProcessInfo.processInfo.arguments.contains("-fixture-cliproxy")
    }

    static var service: (any CliProxyService)? { isEnabled ? Service() : nil }

    static func container() -> UsageLimitsContainer? {
        guard isEnabled else { return nil }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cliproxy-fixture")
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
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

    private struct NoNetwork: HTTPTransport {
        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            throw URLError(.notConnectedToInternet)
        }
    }

    private actor Service: CliProxyService {
        private var current = CliProxyState()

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

        func removeServer() { current = CliProxyState() }

        func restoreAccount(id: String) {
            current.accounts = current.accounts.map {
                $0.id == id ? CliProxyAccountEntry(id: $0.id, provider: $0.provider, maskedEmail: $0.maskedEmail, status: .synced) : $0
            }
        }
    }
}
#endif
