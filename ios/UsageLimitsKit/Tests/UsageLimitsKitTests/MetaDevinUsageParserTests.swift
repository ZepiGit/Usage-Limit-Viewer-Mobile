import Foundation
import XCTest
@testable import UsageLimitsKit

final class MetaDevinUsageParserTests: XCTestCase {
    func testSharedDevinISOResetVectorsMatchAndroid() throws {
        let data = try Data(contentsOf: SharedVectors.file("devin-iso-reset.json"))
        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let vectors = try XCTUnwrap(file["vectors"] as? [[String: Any]])
        XCTAssertFalse(vectors.isEmpty)
        for vector in vectors {
            let payload = try XCTUnwrap(vector["payload"] as? [String: Any])
            let expected = try XCTUnwrap(vector["windows"] as? [[String: Any]])
            let actual = DevinUsageParser.windows(from: DevinUsageParser.parse(payload))
            XCTAssertEqual(actual.map(\.id), expected.map { $0["id"] as! String }, (vector["name"] as? String) ?? "")
            for (window, row) in zip(actual, expected) {
                XCTAssertEqual(window.usedPercent, row["usedPercent"] as? Double, (vector["name"] as? String) ?? "")
                let resetMillis = window.resetAt.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
                XCTAssertEqual(resetMillis, row["resetAt"] as? Int64, (vector["name"] as? String) ?? "")
            }
        }
    }

    func testMetaParsesCPAMCSubscriptionWindows() {
        let payload: [String: Any] = [
            "user_email": "muse@example.test",
            "user_full_name": "Muse Tester",
            "subs_tier_name": "Pro",
            "subs_usage": [
                "window": [
                    "used_percent": 25.0,
                    "resets_at": "2026-09-22T12:00:00Z",
                    "window_duration_mins": 300,
                ],
                "weekly": [
                    "used_percent": 60.0,
                    "resets_at": "2026-09-29T00:00:00Z",
                    "window_duration_mins": 10080,
                ],
            ],
        ]

        let identity = MetaUsageParser.identity(in: payload)
        XCTAssertEqual(identity.email, "muse@example.test")
        XCTAssertEqual(identity.displayName, "Muse Tester")
        XCTAssertEqual(identity.plan, "Pro")

        let windows = MetaUsageParser.parse(payload)
        XCTAssertEqual(windows.count, 2)
        XCTAssertEqual(windows[0].usedPercent, 25)
        XCTAssertEqual(windows[0].periodSeconds, 18_000)
        XCTAssertEqual(windows[0].category, .fiveHour)
        XCTAssertEqual(windows[1].usedPercent, 60)
        XCTAssertEqual(windows[1].periodSeconds, 604_800)
        XCTAssertEqual(windows[1].category, .weekly)
    }

    func testDevinParsesJSONStatusAndBuildsFingerprint() throws {
        let payload: [String: Any] = [
            "userStatus": [
                "email": "devin@example.test",
                "userId": "user-123",
                "userName": "Devin Tester",
                "planStatus": [
                    "planInfo": ["planName": "Team"],
                    "dailyQuotaRemainingPercent": 75,
                    "weeklyQuotaRemainingPercent": 40,
                    "dailyQuotaResetAt": 1_800_000_000,
                    "weeklyQuotaResetAt": 1_800_060_000,
                ],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        let status = try DevinUsageParser.parse(data)
        XCTAssertEqual(status.email, "devin@example.test")
        XCTAssertEqual(status.userID, "user-123")
        XCTAssertEqual(status.plan, "Team")
        XCTAssertEqual(status.dailyRemainingPercent, 75)
        XCTAssertEqual(status.weeklyRemainingPercent, 40)
        XCTAssertEqual(DevinUsageParser.windows(from: status).map(\.usedPercent), [25, 60])

        let fingerprint = DevinUsageParser.deviceFingerprintForSeed("session")
        XCTAssertEqual(fingerprint.count, ProviderEndpoints.Devin.fingerprintHexLength)
        let request = DevinUsageParser.requestData(sessionToken: "session", deviceFingerprint: fingerprint)
        XCTAssertFalse(request.isEmpty)
    }

    func testDevinParsesConnectRPCBinaryStatus() throws {
        var planInfo: [UInt8] = []
        appendString(&planInfo, field: 2, value: "Pro")
        var planStatus: [UInt8] = []
        appendBytes(&planStatus, field: 1, value: planInfo)
        appendVarintField(&planStatus, field: 14, value: 80)
        appendVarintField(&planStatus, field: 15, value: 50)
        appendVarintField(&planStatus, field: 17, value: 1_800_000_000)
        var userStatus: [UInt8] = []
        appendString(&userStatus, field: 3, value: "Devin Tester")
        appendString(&userStatus, field: 7, value: "devin@example.test")
        appendString(&userStatus, field: 36, value: "user-123")
        appendBytes(&userStatus, field: 13, value: planStatus)
        var outer: [UInt8] = []
        appendBytes(&outer, field: 1, value: userStatus)

        let status = try DevinUsageParser.parseProto(outer)
        XCTAssertEqual(status.userID, "user-123")
        XCTAssertEqual(status.plan, "Pro")
        XCTAssertEqual(status.dailyRemainingPercent, 80)
        XCTAssertEqual(status.weeklyRemainingPercent, 50)
        XCTAssertEqual(status.dailyResetAt, Date(timeIntervalSince1970: 1_800_000_000))
    }

    func testDevinSkipsFixedWidthProtobufFieldsInsteadOfDroppingTheQuota() throws {
        // A double (wire 1) or float (wire 5) anywhere before the quota fields made the reader
        // throw; the nested loops swallow that and stop, so the percentages were silently lost.
        var planStatus: [UInt8] = []
        appendVarint(&planStatus, UInt64(9 << 3 | 1)); planStatus += [UInt8](repeating: 0, count: 8)
        appendVarint(&planStatus, UInt64(10 << 3 | 5)); planStatus += [UInt8](repeating: 0, count: 4)
        appendVarintField(&planStatus, field: 14, value: 80)
        appendVarintField(&planStatus, field: 15, value: 50)
        var userStatus: [UInt8] = []
        appendVarint(&userStatus, UInt64(40 << 3 | 1)); userStatus += [UInt8](repeating: 0, count: 8)
        appendBytes(&userStatus, field: 13, value: planStatus)
        var outer: [UInt8] = []
        appendBytes(&outer, field: 1, value: userStatus)

        let status = try DevinUsageParser.parseProto(outer)
        XCTAssertEqual(status.dailyRemainingPercent, 80)
        XCTAssertEqual(status.weeklyRemainingPercent, 50)
    }

    func testDevinReadsAnOmittedZeroPercentWithAResetStampAsExhausted() throws {
        // proto3 omits a zero scalar: a spent daily window arrives as its reset stamp alone.
        var planStatus: [UInt8] = []
        appendVarintField(&planStatus, field: 15, value: 50)
        appendVarintField(&planStatus, field: 17, value: 1_800_000_000)
        var userStatus: [UInt8] = []
        appendBytes(&userStatus, field: 13, value: planStatus)
        var outer: [UInt8] = []
        appendBytes(&outer, field: 1, value: userStatus)

        let daily = try XCTUnwrap(DevinUsageParser.windows(from: DevinUsageParser.parseProto(outer))
            .first { $0.id == "devin-daily" })
        XCTAssertEqual(daily.remainingPercent, 0)
        XCTAssertTrue(daily.exhausted)

        // No reset stamp, nothing to infer from: the weekly stays as stated, daily stays absent.
        var bare: [UInt8] = []
        appendVarintField(&bare, field: 15, value: 50)
        var bareUser: [UInt8] = []
        appendBytes(&bareUser, field: 13, value: bare)
        var bareOuter: [UInt8] = []
        appendBytes(&bareOuter, field: 1, value: bareUser)
        XCTAssertEqual(DevinUsageParser.windows(from: try DevinUsageParser.parseProto(bareOuter)).map(\.id),
                       ["devin-weekly"])
    }

    func testDevinProtobufMillisecondResetIsNoResetAsOnTheJSONRoute() throws {
        // Resets are Unix seconds; the shared vector's `devin[5]` pins the JSON route, which the
        // binary route the client asks for first must match.
        var planStatus: [UInt8] = []
        appendVarintField(&planStatus, field: 14, value: 54)
        appendVarintField(&planStatus, field: 17, value: 1_789_372_800_000)
        appendVarintField(&planStatus, field: 18, value: 1_789_891_200_000)
        var userStatus: [UInt8] = []
        appendBytes(&userStatus, field: 13, value: planStatus)
        var outer: [UInt8] = []
        appendBytes(&outer, field: 1, value: userStatus)

        let windows = DevinUsageParser.windows(from: try DevinUsageParser.parseProto(outer))
        // The daily window keeps its percentage without a reset; the weekly one, with no
        // percentage and no valid reset, is absent rather than exhausted.
        XCTAssertEqual(windows.map(\.id), ["devin-daily"])
        XCTAssertEqual(windows.first?.usedPercent, 46)
        XCTAssertNil(windows.first?.resetAt)
    }

    func testDevinJSONOmittedPercentWithResetIsExhaustedButAnInvalidOneStaysDropped() {
        let omitted = DevinUsageParser.parse([
            "planStatus": ["dailyQuotaResetAt": 1_800_000_000, "weeklyQuotaRemainingPercent": 40]])
        XCTAssertEqual(omitted.dailyRemainingPercent, 0)
        let invalid = DevinUsageParser.parse([
            "planStatus": ["dailyQuotaRemainingPercent": 150, "dailyQuotaResetAt": 1_800_000_000]])
        XCTAssertNil(invalid.dailyRemainingPercent)
    }

    func testMetaIgnoresAPercentKeyAndReadsOnlyUsedPercent() {
        // Android reads used_percent alone; `percent` was an iOS-only remaining guess.
        let windows = MetaUsageParser.parse([
            "subs_usage": ["window": ["percent": 30.0, "resets_at": "2026-09-22T12:00:00Z"]]])
        XCTAssertTrue(windows.allSatisfy { $0.remainingPercent == nil })
    }

    private func appendString(_ bytes: inout [UInt8], field: Int, value: String) {
        appendBytes(&bytes, field: field, value: Array(value.utf8))
    }

    private func appendBytes(_ bytes: inout [UInt8], field: Int, value: [UInt8]) {
        appendVarint(&bytes, UInt64(field << 3 | 2))
        appendVarint(&bytes, UInt64(value.count))
        bytes.append(contentsOf: value)
    }

    private func appendVarint(_ bytes: inout [UInt8], _ value: UInt64) {
        var value = value
        while value >= 0x80 {
            bytes.append(UInt8(value & 0x7f) | 0x80)
            value >>= 7
        }
        bytes.append(UInt8(value))
    }

    private func appendVarintField(_ bytes: inout [UInt8], field: Int, value: UInt64) {
        appendVarint(&bytes, UInt64(field << 3))
        appendVarint(&bytes, value)
    }
}
