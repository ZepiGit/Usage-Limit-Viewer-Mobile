import Foundation

/// What a widget with room for one usage window shows at one date: the selection's first account
/// and that account's headline (`GlanceAccount.representative(at:)`, ADR 0002).
///
/// The Usage Ring, the small tile and the Lock Screen accessories draw the figure and the fill,
/// and say the window's label, severity and reset, from this one row, so what they write and what
/// they draw describe the same window. The snapshot's summary rows (`summaryLineShort`,
/// `summaryLineLong`) are a horizon choice fixed when the selection was made; a two-window
/// account's five-hour summary can read 80 % left while its weekly headline reads 5 %, so a
/// one-window surface never takes them.
public struct WidgetFocus: Sendable, Equatable {
    public let account: GlanceAccount
    /// The account headline at the date this focus was taken; nil when the account reports no
    /// windows. Taken per timeline entry, because a reset falling due changes it.
    public let row: GlanceRow?

    /// Nil when the selection holds no account.
    public init?(snapshot: GlanceSnapshot, at date: Date) {
        guard let account = snapshot.accounts.first else { return nil }
        self.account = account
        self.row = account.representative(at: date)
    }
}

public extension GlanceAccount {
    /// The reset sentence beside `row` at `date`: "Resets Fri 09:00" for a reset still ahead,
    /// "Reset · refresh pending" when the reset has passed since this account's fetch, and nil
    /// without a reset or when the reading was taken after its reported reset.
    ///
    /// The pending sentence follows `GlanceRow.resetPending(at:fetchedAt:)`, the rule that also
    /// decides the figure's validity. A provider can report a reset instant that has already
    /// passed in a fresh reading; that figure is current, the refresh has happened, and no later
    /// reset is known to name.
    func resetLine(
        of row: GlanceRow?, at date: Date, calendar: Calendar = .current,
        texts: any CountdownTexts = EnglishCountdownTexts()
    ) -> String? {
        guard let row, let reset = row.resetAt,
              reset > date || row.resetPending(at: date, fetchedAt: fetchedAt) else { return nil }
        return Countdown.resetLine(resetAt: reset, now: date, calendar: calendar, texts: texts)
    }
}
