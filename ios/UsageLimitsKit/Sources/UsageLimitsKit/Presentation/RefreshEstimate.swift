import Foundation

/// An interval estimate, not a scheduled task. iOS chooses when to run a background pass.
public struct RefreshEstimate: Sendable {
    public let cooldownUntil: Date?
    public let nextAt: Date?

    public init(lastAttemptAt: Date?, intervalMinutes: Int, notBefore: TimeInterval?, now: Date) {
        cooldownUntil = Self.activeCooldown(until: notBefore, now: now)
        let interval = TimeInterval(max(intervalMinutes, AppSettings.minimumSyncIntervalMinutes)) * 60
        let target = max(lastAttemptAt?.addingTimeInterval(interval) ?? now, cooldownUntil ?? now)
        nextAt = target > now ? target : nil
    }

    public static func activeCooldown(until deadline: TimeInterval?, now: Date) -> Date? {
        guard let deadline, RateLimitCooldown.shouldSkip(automatic: true, until: deadline, now: now) else { return nil }
        return Date(timeIntervalSince1970: deadline)
    }
}
