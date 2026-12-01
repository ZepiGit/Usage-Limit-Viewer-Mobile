import Foundation

public enum UpcomingResets {
    /// The windows the Resets screen lists at `now`, in the order given: those whose reset is
    /// strictly after `now`.
    ///
    /// A reset at or before `now` has already happened, and the reading still holds the window
    /// that ended until the next sync replaces it. Listing it would show "now" above the real
    /// next reset, so it is left out, as Android's Resets tab does. A window with no reset time
    /// has nothing to list.
    public static func windows(_ windows: [UsageWindow], at now: Date) -> [UsageWindow] {
        windows.filter { window in window.resetAt.map { $0 > now } ?? false }
    }
}
