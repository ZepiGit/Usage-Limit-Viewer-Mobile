import XCTest
@testable import UsageLimitsKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The shape of the shared provider payload vectors.
///
/// The file pins how a documented response becomes credit rows or usage windows, and which
/// failures stay unknown rather than zero. Both parsers read it — iOS here, Android in
/// `ProviderPayloadMappingVectorsTest` — so a section this file loses or a field one side reads
/// differently has to fail a suite rather than pass as an empty test.
///
/// Only the shape is checked; each slice adds one test method per section that maps the same cases
/// through its parser.
final class ProviderPayloadMappingVectorsTests: XCTestCase {

    /// What one section's reader consumes: the case fields it hands to the client, the result form
    /// it checks when the read succeeds (a failed read is `error` alone in every section) and the
    /// balance fields it compares. A field outside these would pass unchecked while the file
    /// claims behaviour neither platform shows, so the shape checks below refuse it.
    private struct Shape {
        let inputs: Set<String>
        let result: Set<String>
        var balanceFields: Set<String> = []
    }

    private let shapes: KeyValuePairs<String, Shape> = [
        "openrouterKeyWindow": Shape(inputs: ["now", "body"], result: ["balances"],
                                     balanceFields: ["currency", "amount", "total", "resetAt", "usedPercent"]),
        "vercelAiGateway": Shape(inputs: ["status", "body"], result: ["balances"],
                                 balanceFields: ["currency", "amount", "total", "resetAt"]),
        "deepinfra": Shape(inputs: ["status", "body"], result: ["balances"],
                           balanceFields: ["currency", "amount", "total"]),
        "tokenrouter": Shape(inputs: ["status", "body"], result: ["balances"],
                             balanceFields: ["currency", "amount", "total"]),
        "ollama": Shape(inputs: ["status", "body"], result: ["windows", "balances"],
                        balanceFields: ["currency", "amount", "total"]),
        "minimax": Shape(inputs: ["status", "body"], result: ["windows"]),
        "devin": Shape(inputs: ["status", "body"], result: ["windows"]),
        "ccode": Shape(inputs: ["status", "body"], result: ["windows"]),
    ]

    private var sections: [String] { shapes.map { $0.key } }

    private func shape(_ section: String) throws -> Shape {
        try XCTUnwrap(shapes.first { $0.key == section }?.value, "\(section) has no shape")
    }

    private static let file = SharedVectors.file("provider-payload-mapping.json")

    private func root() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.file)
        let object = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(object as? [String: Any], "the provider payload vector file must be one JSON object")
    }

    private func cases(_ section: String) throws -> [[String: Any]] {
        let value = try XCTUnwrap(try root()[section] as? [Any], "\(section) must be a JSON array")
        // An emptied section would turn its reader into a loop over nothing that always passes.
        XCTAssertFalse(value.isEmpty, "\(section) must hold at least one case")
        return try value.map { try XCTUnwrap($0 as? [String: Any], "\(section) holds only JSON objects") }
    }

    private func string(_ where_: String, _ value: Any?) throws -> String {
        try XCTUnwrap(value as? String, "\(where_) must be a JSON string")
    }

    private func decimalText(_ where_: String, _ value: Any?) throws {
        let text = try string(where_, value)
        XCTAssertNotNil(text.range(of: #"^-?\d+(\.\d+)?$"#, options: .regularExpression),
                        "\(where_) must be a decimal string, was \"\(text)\"")
        XCTAssertNotNil(Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")),
                        "\(where_) must parse as a decimal, was \"\(text)\"")
    }

    private func instant(_ where_: String, _ value: Any?) throws {
        let text = try string(where_, value)
        XCTAssertNotNil(Self.instantDate(text),
                        "\(where_) must be an ISO-8601 UTC instant, was \"\(text)\"")
    }

    /// A JSON value as the text a parser receives. A number stays a number: `true` serialized
    /// back is text, not digits, and a case's body can be handed over whole.
    private func jsonText(_ value: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    func testTheFileHoldsTheDescriptionAndExactlyTheListedSections() throws {
        let root = try root()
        XCTAssertEqual(Set(root.keys), Set(sections + ["description"]))
        XCTAssertFalse(try string("description", root["description"]).isEmpty)
    }

    func testEveryCaseCarriesANameTheInputsItsReaderConsumesAndOneExpectForm() throws {
        for section in sections {
            for (index, vector) in try cases(section).enumerated() {
                let where_ = "\(section)[\(index)]"
                XCTAssertEqual(Set(vector.keys), Set(["name", "expect"]).union(try shape(section).inputs),
                               "\(where_): fields")
                XCTAssertFalse(try string("\(where_).name", vector["name"]).isEmpty)
                if let status = vector["status"] {
                    XCTAssertNotNil(Int(try XCTUnwrap(jsonText(status), "\(where_).status is not a number")),
                                    "\(where_).status must be a JSON integer")
                }
                if let now = vector["now"] { try instant("\(where_).now", now) }
                let expect = try XCTUnwrap(vector["expect"] as? [String: Any],
                                           "\(where_).expect must be a JSON object")
                try checkExpect("\(where_).expect", section, expect)
            }
        }
    }

    func testBalancesCarryStringAmountsAndWindowsCarryAUsedPercentThatMayBeNull() throws {
        for section in sections {
            for (index, vector) in try cases(section).enumerated() {
                let expect = try XCTUnwrap(vector["expect"] as? [String: Any])
                if let balances = expect["balances"] as? [Any] {
                    for (row, element) in balances.enumerated() {
                        let where_ = "\(section)[\(index)].expect.balances[\(row)]"
                        let balance = try XCTUnwrap(element as? [String: Any], "\(where_) must be a JSON object")
                        let allowed = try shape(section).balanceFields
                        XCTAssertTrue(allowed.isSuperset(of: balance.keys),
                                      "\(where_) has unexpected keys \(balance.keys)")
                        XCTAssertTrue(Set(balance.keys).isSuperset(of: ["currency", "amount"]),
                                      "\(where_) is missing \(Set(["currency", "amount"]).subtracting(balance.keys))")
                        _ = try string("\(where_).currency", balance["currency"])
                        try decimalText("\(where_).amount", balance["amount"])
                        if let total = balance["total"], !(total is NSNull) { try decimalText("\(where_).total", total) }
                        if let reset = balance["resetAt"], !(reset is NSNull) { try instant("\(where_).resetAt", reset) }
                        if let used = balance["usedPercent"], !(used is NSNull) {
                            let text = try XCTUnwrap(jsonText(used),
                                                     "\(where_).usedPercent must be a JSON number or null")
                            XCTAssertNotNil(Double(text), "\(where_).usedPercent must be a JSON number or null")
                        }
                    }
                }
                if let windows = expect["windows"] as? [Any] {
                    for (row, element) in windows.enumerated() {
                        let where_ = "\(section)[\(index)].expect.windows[\(row)]"
                        let window = try XCTUnwrap(element as? [String: Any], "\(where_) must be a JSON object")
                        XCTAssertEqual(Set(window.keys), ["id", "usedPercent", "resetAt"])
                        _ = try string("\(where_).id", window["id"])
                        if let used = window["usedPercent"], !(used is NSNull) {
                            let text = try XCTUnwrap(jsonText(used), "\(where_).usedPercent must be a JSON number or null")
                            XCTAssertNotNil(Double(text), "\(where_).usedPercent must be a JSON number or null")
                        }
                        if let reset = window["resetAt"], !(reset is NSNull) { try instant("\(where_).resetAt", reset) }
                    }
                }
            }
        }
    }

    /// The OpenRouter key window: one row per key, its reset at the next UTC boundary of
    /// `limit_reset`, and its used share clamped to 0...100. A limit with no remainder must stay
    /// unknown rather than read as an empty balance.
    func testAnOpenRouterKeyLimitCarriesItsPeriodResetAndClampedUsedShare() throws {
        for (index, vector) in try cases("openrouterKeyWindow").enumerated() {
            let where_ = "openrouterKeyWindow[\(index)]"
            let nowValue = try XCTUnwrap(vector["now"], "\(where_) needs a now instant")
            let now = try XCTUnwrap(Self.instantDate(try string("\(where_).now", nowValue)))
            let body = try XCTUnwrap(vector["body"] as? [String: Any], "\(where_).body must be a JSON object")
            let expect = try XCTUnwrap(vector["expect"] as? [String: Any])
            let balances: [CreditBalance]
            do {
                balances = try OpenRouterCreditParser.parseKey(body, now: now)
            } catch {
                let creditError = try XCTUnwrap(error as? CreditError, "\(where_): \(error)")
                XCTAssertEqual(Self.errorKind(creditError),
                               try string("\(where_).expect.error", expect["error"]),
                               "\(where_): \(error)")
                continue
            }
            XCTAssertNil(expect["error"], "\(where_): the parse succeeded but the case expects an error")
            let rows = try XCTUnwrap(expect["balances"] as? [Any], "\(where_).expect.balances")
            XCTAssertEqual(rows.count, balances.count, "\(where_): row count")
            for (row, element) in rows.enumerated() {
                let at = "\(where_).expect.balances[\(row)]"
                let expected = try XCTUnwrap(element as? [String: Any], "\(at) must be a JSON object")
                let balance = balances[row]
                XCTAssertEqual(balance.currency, try string("\(at).currency", expected["currency"]), at)
                XCTAssertEqual(balance.amount,
                               Self.decimal(try string("\(at).amount", expected["amount"])), at)
                if let total = expected["total"], !(total is NSNull) {
                    XCTAssertEqual(balance.total, Self.decimal(try string("\(at).total", total)), at)
                } else {
                    XCTAssertNil(balance.total, at)
                }
                if let reset = expected["resetAt"], !(reset is NSNull) {
                    XCTAssertEqual(balance.resetsAt,
                                   Self.instantDate(try string("\(at).resetAt", reset)), at)
                } else {
                    XCTAssertNil(balance.resetsAt, at)
                }
                if let used = expected["usedPercent"], !(used is NSNull) {
                    let text = try XCTUnwrap(jsonText(used), "\(at).usedPercent must be a JSON number")
                    let expectedUsed = try XCTUnwrap(Double(text))
                    let percent = try XCTUnwrap(balance.remainingPercent, "\(at) has no bar to measure")
                    XCTAssertEqual(100 - percent, expectedUsed, accuracy: 1e-9, at)
                } else {
                    XCTAssertNil(balance.remainingPercent, "\(at): a row without a used share has no bar")
                }
            }
        }
    }

    /// The Vercel AI Gateway credits call: decimal strings only, an optional Token Pass row with
    /// its reset, and 401/403 as the documented failures. A JSON number must stay unknown rather
    /// than be rounded into a balance, and a null Token Pass must not become a second zero.
    func testVercelAiGatewayReadsDecimalStringsAndRefusesTheRest() async throws {
        for (index, vector) in try cases("vercelAiGateway").enumerated() {
            let where_ = "vercelAiGateway[\(index)]"
            let status = try XCTUnwrap(Int(try XCTUnwrap(jsonText(vector["status"] as Any))),
                                       "\(where_).status must be a JSON integer")
            let body = try XCTUnwrap(jsonText(vector["body"] as Any), "\(where_).body must be JSON")
            let expect = try XCTUnwrap(vector["expect"] as? [String: Any])
            let client = VercelCreditClient(httpClient: UsageHTTPClient(
                transport: StatusTransport(status: status, body: body), maxRetries: 0))
            let balances: [CreditBalance]
            do {
                balances = try await client.fetchBalances(key: "vck-test", attributes: [:])
            } catch {
                let creditError = try XCTUnwrap(error as? CreditError, "\(where_): \(error)")
                XCTAssertEqual(Self.errorKind(creditError),
                               try string("\(where_).expect.error", expect["error"]),
                               "\(where_): \(error)")
                continue
            }
            XCTAssertNil(expect["error"], "\(where_): the read succeeded but the case expects an error")
            let rows = try XCTUnwrap(expect["balances"] as? [Any], "\(where_).expect.balances")
            XCTAssertEqual(rows.count, balances.count, "\(where_): row count")
            for (row, element) in rows.enumerated() {
                let at = "\(where_).expect.balances[\(row)]"
                let expected = try XCTUnwrap(element as? [String: Any], "\(at) must be a JSON object")
                let balance = balances[row]
                XCTAssertEqual(balance.currency, try string("\(at).currency", expected["currency"]), at)
                XCTAssertEqual(balance.amount, Self.decimal(try string("\(at).amount", expected["amount"])), at)
                if let total = expected["total"], !(total is NSNull) {
                    XCTAssertEqual(balance.total, Self.decimal(try string("\(at).total", total)), at)
                } else {
                    XCTAssertNil(balance.total, at)
                }
                if let reset = expected["resetAt"], !(reset is NSNull) {
                    XCTAssertEqual(balance.resetsAt,
                                   Self.instantDate(try string("\(at).resetAt", reset)), at)
                } else {
                    XCTAssertNil(balance.resetsAt, at)
                }
                XCTAssertNil(balance.remainingPercent, "\(at): no row of this provider draws a bar")
            }
        }
    }

    /// DeepInfra's billing checklist: `stripe_balance` is signed cents where NEGATIVE is money left
    /// to spend, so a positive (owed) figure reads as a negative row. Each live scoped credit is one
    /// more row, an expired one adds none, and `limit` is a spending cap that never becomes a
    /// balance. A missing checklist and an unreadable figure must stay unknown, never zero.
    func testDeepinfraReadsTheSignedPrepaidBalanceAndTheLiveScopedCredits() async throws {
        for (index, vector) in try cases("deepinfra").enumerated() {
            let where_ = "deepinfra[\(index)]"
            let status = try XCTUnwrap(Int(try XCTUnwrap(jsonText(vector["status"] as Any))),
                                       "\(where_).status must be a JSON integer")
            let body = try XCTUnwrap(jsonText(vector["body"] as Any), "\(where_).body must be JSON")
            let expect = try XCTUnwrap(vector["expect"] as? [String: Any])
            let client = DeepInfraCreditClient(httpClient: UsageHTTPClient(
                transport: StatusTransport(status: status, body: body), maxRetries: 0))
            let balances: [CreditBalance]
            do {
                balances = try await client.fetchBalances(key: "di-test", attributes: [:])
            } catch {
                let creditError = try XCTUnwrap(error as? CreditError, "\(where_): \(error)")
                XCTAssertEqual(Self.errorKind(creditError),
                               try string("\(where_).expect.error", expect["error"]),
                               "\(where_): \(error)")
                continue
            }
            XCTAssertNil(expect["error"], "\(where_): the read succeeded but the case expects an error")
            let rows = try XCTUnwrap(expect["balances"] as? [Any], "\(where_).expect.balances")
            XCTAssertEqual(rows.count, balances.count, "\(where_): row count")
            for (row, element) in rows.enumerated() {
                let at = "\(where_).expect.balances[\(row)]"
                let expected = try XCTUnwrap(element as? [String: Any], "\(at) must be a JSON object")
                let balance = balances[row]
                XCTAssertEqual(balance.currency, try string("\(at).currency", expected["currency"]), at)
                XCTAssertEqual(balance.amount, Self.decimal(try string("\(at).amount", expected["amount"])), at)
                if let total = expected["total"], !(total is NSNull) {
                    XCTAssertEqual(balance.total, Self.decimal(try string("\(at).total", total)), at)
                } else {
                    XCTAssertNil(balance.total, at)
                }
                XCTAssertNil(balance.remainingPercent, "\(at): no row of this provider draws a bar")
            }
        }
    }

    /// TokenRouter's management wallet: the topped-up balance plus the currently valid voucher
    /// balance is the amount, and no cap is documented, so there is no bar. A wallet without a
    /// topped-up balance must stay unknown rather than read as the vouchers alone.
    func testTokenrouterAddsTheValidVouchersToTheToppedUpBalance() async throws {
        for (index, vector) in try cases("tokenrouter").enumerated() {
            let where_ = "tokenrouter[\(index)]"
            let status = try XCTUnwrap(Int(try XCTUnwrap(jsonText(vector["status"] as Any))),
                                       "\(where_).status must be a JSON integer")
            let body = try XCTUnwrap(jsonText(vector["body"] as Any), "\(where_).body must be JSON")
            let expect = try XCTUnwrap(vector["expect"] as? [String: Any])
            let client = TokenRouterCreditClient(httpClient: UsageHTTPClient(
                transport: StatusTransport(status: status, body: body), maxRetries: 0))
            let balances: [CreditBalance]
            do {
                balances = try await client.fetchBalances(key: "tr-test", attributes: [:])
            } catch {
                let creditError = try XCTUnwrap(error as? CreditError, "\(where_): \(error)")
                XCTAssertEqual(Self.errorKind(creditError),
                               try string("\(where_).expect.error", expect["error"]),
                               "\(where_): \(error)")
                continue
            }
            XCTAssertNil(expect["error"], "\(where_): the read succeeded but the case expects an error")
            let rows = try XCTUnwrap(expect["balances"] as? [Any], "\(where_).expect.balances")
            XCTAssertEqual(rows.count, balances.count, "\(where_): row count")
            for (row, element) in rows.enumerated() {
                let at = "\(where_).expect.balances[\(row)]"
                let expected = try XCTUnwrap(element as? [String: Any], "\(at) must be a JSON object")
                let balance = balances[row]
                XCTAssertEqual(balance.currency, try string("\(at).currency", expected["currency"]), at)
                XCTAssertEqual(balance.amount, Self.decimal(try string("\(at).amount", expected["amount"])), at)
                if let total = expected["total"], !(total is NSNull) {
                    XCTAssertEqual(balance.total, Self.decimal(try string("\(at).total", total)), at)
                } else {
                    XCTAssertNil(balance.total, at)
                }
                XCTAssertNil(balance.remainingPercent, "\(at): the wallet states no cap, so the row draws no bar")
            }
        }
    }

    /// Ollama Cloud serves two accounts from one call: the `included` credits as usage windows and
    /// the `purchased` balance as money. A current plan's allowance is one window whose used share
    /// is what it has spent; a legacy plan states session and weekly limits as remaining
    /// percentages. A missing block is omitted, never zero, and a rejected key is invalid on both
    /// accounts.
    func testOllamaReadsTheIncludedAllowanceBesideTheLegacyLimitsAndThePurchasedBalance() async throws {
        for (index, vector) in try cases("ollama").enumerated() {
            let where_ = "ollama[\(index)]"
            let status = try XCTUnwrap(Int(try XCTUnwrap(jsonText(vector["status"] as Any))),
                                       "\(where_).status must be a JSON integer")
            let body = try XCTUnwrap(jsonText(vector["body"] as Any), "\(where_).body must be JSON")
            let expect = try XCTUnwrap(vector["expect"] as? [String: Any])

            var windows: [UsageWindow] = []
            var windowError: String?
            do {
                let client = OllamaClient(httpClient: UsageHTTPClient(
                    transport: StatusTransport(status: status, body: body), maxRetries: 0))
                windows = try await client.fetchUsage(
                    credentials: OAuthCredentials(accessToken: "ollama-test"), attributes: [:]).windows
            } catch {
                windowError = Self.usageErrorKind(error)
            }

            var balances: [CreditBalance] = []
            var balanceError: String?
            do {
                let client = OllamaCreditClient(httpClient: UsageHTTPClient(
                    transport: StatusTransport(status: status, body: body), maxRetries: 0))
                balances = try await client.fetchBalances(key: "ollama-test", attributes: [:])
            } catch {
                balanceError = Self.creditErrorKind(error)
            }

            if let expected = expect["error"] as? String {
                XCTAssertEqual(windowError, expected, "\(where_): usage windows")
                XCTAssertEqual(balanceError, expected, "\(where_): purchased balance")
                continue
            }
            XCTAssertNil(windowError, "\(where_): the windows did not read")
            XCTAssertNil(balanceError, "\(where_): the balance did not read")

            let expectedWindows = try XCTUnwrap(expect["windows"] as? [Any], "\(where_).expect.windows")
            XCTAssertEqual(expectedWindows.count, windows.count, "\(where_): window count")
            for (row, element) in expectedWindows.enumerated() {
                let at = "\(where_).expect.windows[\(row)]"
                let expected = try XCTUnwrap(element as? [String: Any], "\(at) must be a JSON object")
                let window = windows[row]
                XCTAssertEqual(window.id, try string("\(at).id", expected["id"]), at)
                if let used = expected["usedPercent"], !(used is NSNull) {
                    let text = try XCTUnwrap(jsonText(used), "\(at).usedPercent must be a JSON number")
                    let expectedUsed = try XCTUnwrap(Double(text))
                    let actual = try XCTUnwrap(window.usedPercent, "\(at) has no used share")
                    XCTAssertEqual(actual, expectedUsed, accuracy: 1e-9, at)
                } else {
                    XCTAssertNil(window.usedPercent, "\(at): an unreadable share stays unknown")
                }
                if let reset = expected["resetAt"], !(reset is NSNull) {
                    XCTAssertEqual(window.resetAt,
                                   Self.instantDate(try string("\(at).resetAt", reset)), at)
                } else {
                    XCTAssertNil(window.resetAt, at)
                }
            }

            let expectedBalances = (expect["balances"] as? [Any]) ?? []
            XCTAssertEqual(expectedBalances.count, balances.count, "\(where_): balance row count")
            for (row, element) in expectedBalances.enumerated() {
                let at = "\(where_).expect.balances[\(row)]"
                let expected = try XCTUnwrap(element as? [String: Any], "\(at) must be a JSON object")
                let balance = balances[row]
                XCTAssertEqual(balance.currency, try string("\(at).currency", expected["currency"]), at)
                XCTAssertEqual(balance.amount, Self.decimal(try string("\(at).amount", expected["amount"])), at)
                if let total = expected["total"], !(total is NSNull) {
                    XCTAssertEqual(balance.total, Self.decimal(try string("\(at).total", total)), at)
                } else {
                    XCTAssertNil(balance.total, "\(at): the purchased balance states no cap")
                }
                XCTAssertNil(balance.remainingPercent, "\(at): a row without a cap draws no bar")
            }
        }
    }

    /// The MiniMax Token Plan: one five-hour and one weekly window per `model_name`, with the
    /// ambiguous `*_usage_count` resolved the way the vendor's own CLI resolves it — read as a
    /// remaining count, flipped to consumed when a stated percentage agrees better with that
    /// reading. A rejected key arrives as HTTP 200 with `base_resp.status_code` 1004, any other
    /// envelope code stays unknown, and a plan without a weekly allowance is one window rather
    /// than a zero-percent week.
    func testMinimaxReadsOneFiveHourAndOneWeeklyWindowPerModelAndHonoursTheEnvelope() async throws {
        for (index, vector) in try cases("minimax").enumerated() {
            let where_ = "minimax[\(index)]"
            let status = try XCTUnwrap(Int(try XCTUnwrap(jsonText(vector["status"] as Any))),
                                       "\(where_).status must be a JSON integer")
            let body = try XCTUnwrap(jsonText(vector["body"] as Any), "\(where_).body must be JSON")
            let expect = try XCTUnwrap(vector["expect"] as? [String: Any])

            var windows: [UsageWindow] = []
            var errorKind: String?
            do {
                let client = MiniMaxClient(httpClient: UsageHTTPClient(
                    transport: StatusTransport(status: status, body: body), maxRetries: 0))
                windows = try await client.fetchUsage(
                    credentials: OAuthCredentials(
                        accessToken: "mm-test", providerData: ["region": "intl"]),
                    attributes: [:]).windows
            } catch {
                errorKind = Self.usageErrorKind(error)
            }

            if let expected = expect["error"] as? String {
                XCTAssertEqual(errorKind, expected, "\(where_): usage windows")
                continue
            }
            XCTAssertNil(errorKind, "\(where_): the windows did not read")

            let expectedWindows = try XCTUnwrap(expect["windows"] as? [Any], "\(where_).expect.windows")
            XCTAssertEqual(expectedWindows.count, windows.count, "\(where_): window count")
            for (row, element) in expectedWindows.enumerated() {
                let at = "\(where_).expect.windows[\(row)]"
                let expected = try XCTUnwrap(element as? [String: Any], "\(at) must be a JSON object")
                let window = windows[row]
                XCTAssertEqual(window.id, try string("\(at).id", expected["id"]), at)
                if let used = expected["usedPercent"], !(used is NSNull) {
                    let text = try XCTUnwrap(jsonText(used), "\(at).usedPercent must be a JSON number")
                    let expectedUsed = try XCTUnwrap(Double(text))
                    let actual = try XCTUnwrap(window.usedPercent, "\(at) has no used share")
                    XCTAssertEqual(actual, expectedUsed, accuracy: 1e-9, at)
                } else {
                    XCTAssertNil(window.usedPercent, "\(at): an unreadable share stays unknown")
                }
                if let reset = expected["resetAt"], !(reset is NSNull) {
                    XCTAssertEqual(window.resetAt,
                                   Self.instantDate(try string("\(at).resetAt", reset)), at)
                } else {
                    XCTAssertNil(window.resetAt, at)
                }
            }
        }
    }

    /// Devin's `GetUserStatus`: `userStatus.planStatus` states what remains of the daily and weekly
    /// quota, so a window's used share is 100 minus the remainder. A status that states neither
    /// window is a failed read, never an empty one: an empty success would replace the account's
    /// previous windows with nothing, while a failure keeps them.
    func testDevinReadsTheRemainingDailyAndWeeklyQuotaAndRefusesAStatusWithNoWindow() async throws {
        for (index, vector) in try cases("devin").enumerated() {
            let where_ = "devin[\(index)]"
            let status = try XCTUnwrap(Int(try XCTUnwrap(jsonText(vector["status"] as Any))),
                                       "\(where_).status must be a JSON integer")
            let body = try XCTUnwrap(jsonText(vector["body"] as Any), "\(where_).body must be JSON")
            let expect = try XCTUnwrap(vector["expect"] as? [String: Any])

            var windows: [UsageWindow] = []
            var errorKind: String?
            do {
                let client = DevinClient(httpClient: UsageHTTPClient(
                    transport: StatusTransport(status: status, body: body), maxRetries: 0))
                windows = try await client.fetchUsage(
                    credentials: OAuthCredentials(accessToken: "devin-test"), attributes: [:]).windows
            } catch {
                errorKind = Self.usageErrorKind(error)
            }

            if let expected = expect["error"] as? String {
                XCTAssertEqual(errorKind, expected, "\(where_): usage windows")
                continue
            }
            XCTAssertNil(errorKind, "\(where_): the windows did not read")

            let expectedWindows = try XCTUnwrap(expect["windows"] as? [Any], "\(where_).expect.windows")
            XCTAssertEqual(expectedWindows.count, windows.count, "\(where_): window count")
            for (row, element) in expectedWindows.enumerated() {
                let at = "\(where_).expect.windows[\(row)]"
                let expected = try XCTUnwrap(element as? [String: Any], "\(at) must be a JSON object")
                let window = windows[row]
                XCTAssertEqual(window.id, try string("\(at).id", expected["id"]), at)
                if let used = expected["usedPercent"], !(used is NSNull) {
                    let text = try XCTUnwrap(jsonText(used), "\(at).usedPercent must be a JSON number")
                    let expectedUsed = try XCTUnwrap(Double(text))
                    let actual = try XCTUnwrap(window.usedPercent, "\(at) has no used share")
                    XCTAssertEqual(actual, expectedUsed, accuracy: 1e-9, at)
                } else {
                    XCTAssertNil(window.usedPercent, "\(at): an unreadable share stays unknown")
                }
                if let reset = expected["resetAt"], !(reset is NSNull) {
                    XCTAssertEqual(window.resetAt,
                                   Self.instantDate(try string("\(at).resetAt", reset)), at)
                } else {
                    XCTAssertNil(window.resetAt, at)
                }
            }
        }
    }

    /// CCode's dollar windows: `used / limit` is the used share where both figures are present,
    /// the whole-number `percent` stands in where one is missing, and an over-limit window is
    /// exhausted at 100 rather than unknown — CCode meters after each request, so `used` can pass
    /// `limit`. `five_hour` wins over its `5h` alias, absent windows are omitted rather than read
    /// as zero, and a body without a `windows` object is a failed read that keeps the previous
    /// reading. The client's second request (`/v1/key`) receives the same scripted body, which is
    /// harmless: every success body is a JSON object and every error case fails on `/v1/limits`.
    func testCcodeReadsTheDollarWindowsAndKeepsAMissingWindowsObjectUnknown() async throws {
        for (index, vector) in try cases("ccode").enumerated() {
            let where_ = "ccode[\(index)]"
            let status = try XCTUnwrap(Int(try XCTUnwrap(jsonText(vector["status"] as Any))),
                                       "\(where_).status must be a JSON integer")
            let body = try XCTUnwrap(jsonText(vector["body"] as Any), "\(where_).body must be JSON")
            let expect = try XCTUnwrap(vector["expect"] as? [String: Any])

            var windows: [UsageWindow] = []
            var errorKind: String?
            do {
                let client = CCodeClient(httpClient: UsageHTTPClient(
                    transport: StatusTransport(status: status, body: body), maxRetries: 0))
                windows = try await client.fetchUsage(
                    credentials: OAuthCredentials(accessToken: "ccode-test"), attributes: [:]).windows
            } catch {
                errorKind = Self.usageErrorKind(error)
            }

            if let expected = expect["error"] as? String {
                XCTAssertEqual(errorKind, expected, "\(where_): usage windows")
                continue
            }
            XCTAssertNil(errorKind, "\(where_): the windows did not read")

            let expectedWindows = try XCTUnwrap(expect["windows"] as? [Any], "\(where_).expect.windows")
            XCTAssertEqual(expectedWindows.count, windows.count, "\(where_): window count")
            for (row, element) in expectedWindows.enumerated() {
                let at = "\(where_).expect.windows[\(row)]"
                let expected = try XCTUnwrap(element as? [String: Any], "\(at) must be a JSON object")
                let window = windows[row]
                XCTAssertEqual(window.id, try string("\(at).id", expected["id"]), at)
                if let used = expected["usedPercent"], !(used is NSNull) {
                    let text = try XCTUnwrap(jsonText(used), "\(at).usedPercent must be a JSON number")
                    let expectedUsed = try XCTUnwrap(Double(text))
                    let actual = try XCTUnwrap(window.usedPercent, "\(at) has no used share")
                    XCTAssertEqual(actual, expectedUsed, accuracy: 1e-9, at)
                } else {
                    XCTAssertNil(window.usedPercent, "\(at): an unreadable share stays unknown")
                }
                if let reset = expected["resetAt"], !(reset is NSNull) {
                    XCTAssertEqual(window.resetAt,
                                   Self.instantDate(try string("\(at).resetAt", reset)), at)
                } else {
                    XCTAssertNil(window.resetAt, at)
                }
            }
        }
    }

    /// One scripted reply, so a vector can pin a status as well as a body.
    private actor StatusTransport: HTTPTransport {
        let status: Int
        let body: String

        init(status: Int, body: String) {
            self.status = status
            self.body = body
        }

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://example.invalid")!,
                statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!
            return (Data(body.utf8), response)
        }
    }

    /// A usage read that fails is unknown unless the endpoint named the credential as rejected
    /// or the read as refused.
    private static func usageErrorKind(_ error: Error) -> String {
        guard let providerError = error as? ProviderError else { return "unknown" }
        if case .unauthorised = providerError { return "invalidKey" }
        if case .forbidden = providerError { return "forbidden" }
        return "unknown"
    }

    private static func creditErrorKind(_ error: Error) -> String {
        guard let creditError = error as? CreditError else { return "unknown" }
        return errorKind(creditError)
    }

    /// The failure kinds the vectors name; a malformed payload is unknown, never zero.
    private static func errorKind(_ error: CreditError) -> String {
        switch error {
        case .rejected(let status): return status == 403 ? "forbidden" : "invalidKey"
        // Vercel's 403 asks for a team id instead of naming a rejected key; it is still a 403.
        case .teamDenied: return "forbidden"
        // DeepInfra's 403 names the scope the key lacks; it is still a 403.
        case .missingScope: return "forbidden"
        default: return "unknown"
        }
    }

    private static func decimal(_ text: String) -> Decimal? {
        Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))
    }

    private func checkExpect(_ where_: String, _ section: String, _ expect: [String: Any]) throws {
        if expect["error"] != nil {
            XCTAssertEqual(Set(expect.keys), ["error"], "\(where_): error cannot accompany balances or windows")
            XCTAssertTrue(["invalidKey", "forbidden", "unknown"].contains(try string("\(where_).error", expect["error"])),
                          "\(where_).error must be invalidKey, forbidden or unknown")
        } else {
            let form = try shape(section).result
            XCTAssertEqual(Set(expect.keys), form, "\(where_): a \(section) read states exactly \(form)")
        }
        if let balances = expect["balances"] { XCTAssertTrue(balances is [Any], "\(where_).balances must be an array") }
        if let windows = expect["windows"] { XCTAssertTrue(windows is [Any], "\(where_).windows must be an array") }
    }

    /// An ISO-8601 UTC instant, with or without fractional seconds. CCode's vectors carry
    /// millisecond stamps (`2026-12-07T11:34:55.776Z`), which the whole-second formatter rejects;
    /// these are the two formatters `JSONSupport.date` tries, in the same order, so a parsed
    /// expectation compares exactly against what the parser read.
    private static func instantDate(_ text: String) -> Date? {
        fractionalFormatter.date(from: text) ?? instantFormatter.date(from: text)
    }

    private static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let instantFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
}
