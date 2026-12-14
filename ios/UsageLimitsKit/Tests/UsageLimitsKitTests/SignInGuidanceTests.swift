import XCTest
@testable import UsageLimitsKit

final class SignInGuidanceTests: XCTestCase {
    private struct File: Decodable {
        let description: String
        let vectors: [Vector]
    }

    private struct Vector: Decodable {
        let provider: String
        let flow: String
        let failure: String
        let expected: String?

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["provider", "flow", "failure", "expected"])
            let c = try decoder.container(keyedBy: Keys.self)
            provider = try c.decode(String.self, forKey: Keys("provider"))
            flow = try c.decode(String.self, forKey: Keys("flow"))
            failure = try c.decode(String.self, forKey: Keys("failure"))
            expected = try c.decodeIfPresent(String.self, forKey: Keys("expected"))
        }
    }

    func testTypedAndStoredFailuresSelectTheSharedRecoveryAction() throws {
        let data = try Data(contentsOf: SharedVectors.file("sign-in-guidance.json"))
        let cases = try SharedVectors.parse(File.self, from: data).vectors
        XCTAssertFalse(cases.isEmpty)
        for vector in cases {
            let result: SignInGuidance?
            switch vector.flow {
            case "browser":
                let provider = try XCTUnwrap(ProviderID(rawValue: vector.provider))
                let error = OAuthCallbackError.providerError(code: vector.failure, description: "secret")
                result = SignInGuidance.login(provider, error: error, pastedKey: false)
            case "usage", "key":
                let provider = try XCTUnwrap(ProviderID(rawValue: vector.provider))
                let error: any Error
                switch vector.failure {
                case "401": error = ProviderError.unauthorised
                case "403": error = ProviderError.forbidden
                case "denied": error = DeviceLoginError.declined("access_denied")
                case "missing_project":
                    error = DeviceLoginError.malformedResponse("loadCodeAssist returned no GCP project id.")
                case "expired_token": error = DeviceLoginError.expired
                default: return XCTFail("Unknown usage failure: \(vector)")
                }
                result = SignInGuidance.login(provider, error: error, pastedKey: vector.flow == "key")
            case "credit":
                let provider = try XCTUnwrap(CreditProviderID(rawValue: vector.provider))
                let error: CreditError
                switch vector.failure {
                case "401", "403": error = .rejected(try XCTUnwrap(Int(vector.failure)))
                case "scope": error = .missingScope
                case "team": error = provider == .xai ? .teamIDRequired : .teamDenied
                default: return XCTFail("Unknown credit failure: \(vector)")
                }
                result = SignInGuidance.credit(provider, error: error)
            case "storedUsage":
                result = SignInGuidance.stored(try XCTUnwrap(ProviderID(rawValue: vector.provider)), message: vector.failure)
            case "storedCredit":
                result = SignInGuidance.stored(try XCTUnwrap(CreditProviderID(rawValue: vector.provider)), message: vector.failure)
            default: return XCTFail("Unknown flow: \(vector)")
            }
            XCTAssertEqual(result?.rawValue, vector.expected, String(describing: vector))
        }
    }

    func testStatusAndDeclineIgnoreUntrustedDetails() {
        let response = HTTPError.status(code: 403, body: "expired_token secret")
        XCTAssertEqual(SignInGuidance.login(.codex, error: response, pastedKey: false), .accessDenied)
        let malformed = DeviceLoginError.malformedResponse("invalid_scope secret")
        XCTAssertNil(SignInGuidance.login(.claude, error: malformed, pastedKey: false))
        for code in ["expired_token secret", "invalid_client", "server_error", "unknown_error",
                     "the device grant was refused", "the device endpoint refused the request"] {
            let refusal = DeviceLoginError.declined(code)
            XCTAssertNil(SignInGuidance.login(.kimi, error: refusal, pastedKey: false), code)
            XCTAssertNil(SignInGuidance.stored(.kimi, message: refusal.errorDescription ?? ""), code)
            let callback = OAuthCallbackError.providerError(code: code, description: "access_denied secret")
            XCTAssertNil(SignInGuidance.login(.claude, error: callback, pastedKey: false), code)
        }
    }

    func testRestrictedLabelsRemainWholeWithOrWithoutASignInFailure() {
        let restriction = "Restricted: A · B"
        let block = "Provider reports a block despite remaining quota"
        let failure = "Access denied for this account"
        XCTAssertEqual(StoredMessage.parts(of: restriction), [restriction])
        XCTAssertEqual(StoredMessage.parts(of: restriction + " · " + block), [restriction, block])
        let parts = StoredMessage.parts(of: failure + " · " + restriction + " · " + block)
        XCTAssertEqual(parts, [failure, restriction, block])
        XCTAssertEqual(SignInGuidance.stored(ProviderID.kimi, message: parts[0]), .regionalDenied)
    }
}
