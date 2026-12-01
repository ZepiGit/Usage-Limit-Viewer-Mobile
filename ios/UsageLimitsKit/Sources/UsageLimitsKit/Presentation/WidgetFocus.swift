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
