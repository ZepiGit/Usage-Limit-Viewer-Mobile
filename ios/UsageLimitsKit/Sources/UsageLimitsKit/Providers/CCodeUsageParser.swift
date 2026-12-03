import Foundation

/// Reads CCode's `GET /v1/limits` and the plan of `GET /v1/key` (documented at
/// https://ccode.si/docs/api).
///
/// The top-level `windows` hold `five_hour` (also accepted under the alias `5h`), `weekly` and
/// `monthly` — a 30-day window. Each counts dollars, `used` of `limit`, so the used share is
/// `used / limit` (more precise than the whole-number `percent`), falling back to `percent` only
/// when a dollar figure is missing. CCode meters after each request, so `used` can pass `limit`:
/// such a window is exhausted at 100 %, not unknown — unlike the percent-only providers, where an
/// out-of-range share stays unknown. A zero limit, a negative figure and a negative percent stay
/// unknown. `resets_at` is an ISO timestamp; `null` means the window has not started, so it shows
/// no reset time. An absent window, or one whose value is not an object, is omitted, never zero.
/// `tiers`, `models` (per-model caps) and `limited` are not read.
public enum CCodeUsageParser {

    private static let windows: [(keys: [String], id: String, label: String, seconds: Int64)] = [
        (["five_hour", "5h"], "ccode-five_hour", "5h limit", 5 * 3_600),
        (["weekly"], "ccode-weekly", "Weekly", 7 * 86_400),
        (["monthly"], "ccode-monthly", "Monthly", 30 * 86_400),
    ]

    public static func parse(_ payload: [String: Any]) -> [UsageWindow] {
        let all = JSONSupport.object(payload, "windows")
        return windows.compactMap { keys, id, label, seconds in
            // The first key that is present and not null is taken; if that value is not an
            // object the window is omitted — there is no fall-through to the alias.
            guard let entry = JSONSupport.field(all, keys) as? [String: Any] else { return nil }
            let used = usedPercent(entry)
            return UsageWindow(
                id: id,
                label: label,
                category: WindowCategory.from(periodSeconds: seconds),
                usedPercent: used,
                periodSeconds: seconds,
                resetAt: JSONSupport.date(JSONSupport.string(entry, "resets_at")),
                exhausted: used == 100)
        }
    }

    /// The plan name is data, not translated; missing or blank leaves the title at "CCode".
    public static func plan(_ key: [String: Any]) -> String? {
        planLabel(JSONSupport.string(key, "plan"))
    }

    static func usedPercent(_ entry: [String: Any]) -> Double? {
        if let used = JSONSupport.double(entry, "used"), let limit = JSONSupport.double(entry, "limit") {
            return limit > 0 && used >= 0 ? min(used / limit * 100, 100) : nil
        }
        return JSONSupport.double(entry, "percent").flatMap { $0 >= 0 ? min($0, 100) : nil }
    }
}
