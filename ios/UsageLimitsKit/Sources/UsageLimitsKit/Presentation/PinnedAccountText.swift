import Foundation

public enum PinnedAccountText {
    /// The mark beside the glyph, as a character. The rectangular and circular cells draw the
    /// exhausted sign as a shape and the rest as this text.
    public static func cellText(_ entry: PinnedAccountEntry) -> String? {
        switch entry.content.content {
        case .figure(let value): return String(value)
        case .glyphOnly: return nil
        case .unknown: return PercentToken.unknown
        case .error: return "!"
        case .exhausted: return "⊘"
        }
    }

    /// Keep the full presentation token even when the tiny icon omits or shortens it.
    public static func spoken(entry: PinnedAccountEntry, texts: any PinnedAccountTexts) -> String {
        let figure: String
        switch entry.content.content {
        case .error:
            figure = errorText(entry, texts: texts)
        case .exhausted: figure = texts.exhausted
        case .unknown: figure = texts.unknown
        case .figure, .glyphOnly:
            figure = texts.spoken(texts.figure(entry.presentation.token), entry.presentation.side)
        }
        let identity: String
        switch entry.identity {
        case .providerOnly: identity = entry.account.title
        case .email(let label): identity = "\(entry.account.title), \(label)"
        case .number(let number):
            let label = entry.account.accountLabel ?? entry.account.subtitle
            identity = "\(entry.account.title)" + (label.map { ", \($0)" } ?? "") + ", \(texts.account(number: number))"
        }
        return "\(identity), \(figure)" + (entry.content.outdated ? ", \(texts.outdated)" : "")
    }

    private static func errorText(_ entry: PinnedAccountEntry, texts: any PinnedAccountTexts) -> String {
        guard entry.account.connectionStatus == .reconnectRequired else { return texts.error }
        return StoredMessage.comesFromCliProxy(entry.account.statusMessage) ? texts.signInNeeded : texts.signInExpired
    }

    /// The inline accessory's row: one glyph and one line of text, because that family shows a
    /// single row of text and at most one image (WidgetKit, `WidgetFamily.accessoryInline`).
    public struct InlineRow: Sendable, Equatable {
        /// The first pinned account's provider; nil or an id without a glyph draws the fallback disc.
        public let glyphProviderID: String?
        public let text: String

        public init(glyphProviderID: String?, text: String) {
            self.glyphProviderID = glyphProviderID
            self.text = text
        }
    }

    /// The inline row: the first pinned account only, or nil when nothing is pinned.
    ///
    /// The glyph names the account, so the text is its figure with the side ("42% left",
    /// "42% übrig"), or the word for a state without a number ("Exhausted", "Error",
    /// "Sign-in expired", "Sign-in needed", "Unknown"). The system sets this family in its own font and drops
    /// styling, so an outdated figure cannot be underlined; it says so in the word VoiceOver uses
    /// ("42% left · Stale"), which reads plainly where a sign such as "~" would read as "about".
    public static func inlineRow(_ entries: [PinnedAccountEntry], texts: any PinnedAccountTexts) -> InlineRow? {
        guard let entry = entries.first else { return nil }
        let text: String
        switch entry.content.content {
        case .error:
            text = errorText(entry, texts: texts)
        case .exhausted: text = texts.exhausted
        case .unknown: text = texts.unknown
        case .figure, .glyphOnly:
            let figure = "\(WidgetPercentText.figure(entry.presentation.token)) \(texts.sideWord(entry.presentation.side))"
            text = entry.content.outdated ? "\(figure) · \(texts.outdated)" : figure
        }
        return InlineRow(glyphProviderID: entry.account.providerID, text: text)
    }
}
