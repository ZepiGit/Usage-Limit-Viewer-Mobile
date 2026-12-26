import SwiftUI
import UsageLimitsKit

struct OverviewDials: View {
    @EnvironmentObject private var store: UsageStore
    @Environment(\.usageAppearance) private var appearance
    private var colors: UsagePalette { appearance.colors }
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .headline) private var appColumnWidth: CGFloat = 136
    @ScaledMetric(relativeTo: .caption) private var previewColumnWidth: CGFloat = 100

    let entries: [OverviewProjection.Entry]
    let now: Date
    let staleAfter: TimeInterval
    let mode: PercentDisplay
    let calendar: Calendar
    var preview = false
    var usageByID: [String: AccountUsage] = [:]
    var openAccount: ((String) -> Void)? = nil
    var addAccount: (() -> Void)? = nil

    var body: some View {
        let identities = OverviewProjection.sameProviderIdentities(in: entries)
        if dynamicTypeSize >= .accessibility1 {
            singleColumn(identities)
        } else if preview {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 8) { cells(identities) }
                    .frame(minWidth: max(88, previewColumnWidth) * 2 + 8)
                    .fixedSize(horizontal: true, vertical: false)
                singleColumn(identities)
            }
        } else {
            ViewThatFits(in: .horizontal) {
                if entries.count > 1 {
                    grid(identities, columns: 3, minimum: max(136, appColumnWidth))
                }
                grid(identities, columns: 2, minimum: max(136, appColumnWidth))
                singleColumn(identities)
            }
        }
    }

    private func grid(_ identities: [String: SameProviderIdentity], columns: Int, minimum: CGFloat) -> some View {
        let spacing: CGFloat = 12
        let item = GridItem(.flexible(minimum: minimum), spacing: spacing, alignment: .top)
        return LazyVGrid(columns: Array(repeating: item, count: columns), spacing: spacing) {
            cells(identities)
        }
        .frame(minWidth: minimum * CGFloat(columns) + spacing * CGFloat(columns - 1))
    }

    private func singleColumn(_ identities: [String: SameProviderIdentity]) -> some View {
        VStack(spacing: preview ? 8 : 12) { cells(identities) }
    }

    @ViewBuilder private func cells(_ identities: [String: SameProviderIdentity]) -> some View {
        ForEach(entries) { entry in
            OverviewDialTile(entry: entry, now: now, staleAfter: staleAfter,
                mode: mode, calendar: calendar, preview: preview,
                identity: identities[entry.id] ?? .providerOnly,
                syncStatus: usageByID[entry.id].map { SyncStatus(usage: $0, store: store) }, openAccount: openAccount)
        }
        if !preview, let addAccount {
            Button(action: addAccount) {
                VStack(spacing: 8) {
                    Image(systemName: "plus").usageFont(.title).accessibilityHidden(true)
                    Text("Add account").usageFont(.bodyStrong)
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(colors.muted)
                .padding(12)
                .frame(maxWidth: .infinity, minHeight: 180, maxHeight: .infinity)
                .contentShape(RoundedRectangle(cornerRadius: UsageRadius.card, style: .continuous))
            }
            .buttonStyle(OverviewDialButtonStyle(dashed: true))
            .accessibilityLabel(String(localized: "Add account"))
            .accessibilityIdentifier("overview-add-account")
        }
    }
}

extension SameProviderIdentity {
    var overviewLabel: String? {
        switch self {
        case .providerOnly: return nil
        case .email(let email): return email
        case .number(let number): return String(localized: "Account \(number)")
        }
    }
}

private struct OverviewDialTile: View {
    @Environment(\.usageAppearance) private var appearance
    private var colors: UsagePalette { appearance.colors }
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let entry: OverviewProjection.Entry
    let now: Date
    let staleAfter: TimeInterval
    let mode: PercentDisplay
    let calendar: Calendar
    let preview: Bool
    let identity: SameProviderIdentity
    let syncStatus: SyncStatus?
    let openAccount: ((String) -> Void)?

    private var account: GlanceAccount { entry.account }
    private var expired: Bool { account.connectionStatus == .reconnectRequired }
    private var provider: ProviderID? { account.providerID.flatMap(ProviderID.init(rawValue:)) }
    private var name: String { provider?.displayName ?? account.title }
    private var diameter: Double { preview ? 64 : 104 }
    private var stroke: Double { preview ? 5 : 8 }
    private var figureOutside: Bool { dynamicTypeSize >= .xLarge }

    var body: some View {
        let row = entry.headlineWindowID.flatMap { id in account.candidates.first { $0.sourceWindowID == id } }
        let validity = account.readingValidity(of: row, at: now, staleAfter: staleAfter)
        let presentation = row.map {
            WindowPresentation(remaining: $0.remainingPercent, severity: $0.severity,
                validity: expired ? .stale : validity, mode: mode)
        } ?? .absent(mode)
        let severity = account.displaySeverity(of: row, at: now, staleAfter: staleAfter)
        let value = spoken(presentation, row: row, validity: validity)
        let identity = identity.overviewLabel
        let label = identity.map { String(localized: "\(name) · \($0)") } ?? name
        let tile = content(presentation, row: row, validity: validity, severity: severity, identity: identity)
        if let openAccount {
            Button { openAccount(entry.id) } label: { tile }
                .buttonStyle(OverviewDialButtonStyle())
                .accessibilityLabel(label)
                .accessibilityValue(value)
                .accessibilityIdentifier("overview-dial-\(entry.id)")
        } else {
            tile
                .background(colors.surface, in: RoundedRectangle(cornerRadius: UsageRadius.card, style: .continuous))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityValue(value)
                .accessibilityIdentifier("settings-preview-dial-\(entry.id)")
        }
    }

    private func content(_ presentation: WindowPresentation, row: GlanceRow?,
                         validity: ReadingValidity, severity: Severity, identity: String?) -> some View {
        VStack(spacing: preview ? 8 : 12) {
            ZStack {
                ring(presentation, row: row)
                VStack(spacing: preview ? 2 : 4) {
                    if let provider {
                        ClaudeProviderBadge(provider: provider, mood: ClaudeCodeMood.steady(for: row),
                            size: preview ? 16 : 34, staticSize: preview ? 16 : 30,
                            amplitude: preview ? 0.6 : 0.7, accountID: preview ? nil : entry.id)
                        #if DEBUG
                        .environment(\.claudeAnimationDiagnosticID, "\(preview ? "preview-dial" : "dial"):\(entry.id)")
                        #endif
                    }
                    if !figureOutside { figure(presentation, severity: severity) }
                }
            }
            .frame(width: diameter, height: diameter)
            .accessibilityHidden(true)
            if figureOutside { figure(presentation, severity: severity).accessibilityHidden(true) }
            VStack(spacing: 4) {
                Text(verbatim: name)
                    .usageFont(preview ? .smallStrong : .bodyStrong)
                    .foregroundStyle(colors.ink)
                if let identity {
                    Text(verbatim: identity).usageFont(.small).foregroundStyle(colors.muted)
                }
                if expired {
                    Text(verbatim: DisplayText.reconnect(signInOnServer: account.signInOnServer)).usageFont(.small).foregroundStyle(colors.negativeText)
                } else if let row {
                    Text(verbatim: windowStamp(row, validity: validity))
                        .usageFont(.small).foregroundStyle(colors.faint)
                }
            }
            if let syncStatus { syncStatus }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, preview ? 12 : 16)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: preview ? nil : 180, alignment: .top)
        .contentShape(RoundedRectangle(cornerRadius: UsageRadius.card, style: .continuous))
    }

    private func ring(_ presentation: WindowPresentation, row: GlanceRow?) -> some View {
        ZStack {
            Circle().stroke(colors.rule, style: StrokeStyle(lineWidth: stroke, lineCap: .round))
            Circle()
                .trim(from: 0, to: presentation.fill ?? 0)
                .stroke(arcColor(presentation, row: row), style: StrokeStyle(lineWidth: stroke, lineCap: .round))
                .rotationEffect(Angle.degrees(-90))
                .motion(.move, value: presentation.fill)
        }
        .padding(stroke / 2)
        .frame(width: diameter, height: diameter)
        .subject(entry.headlineWindowID)
    }

    private func arcColor(_ presentation: WindowPresentation, row: GlanceRow?) -> Color {
        guard presentation.fill != nil, let fill = colors.fill(presentation.fillState) else { return .clear }
        if expired { return colors.faint }
        if presentation.fillState == .data, row?.severity == .low || row?.severity == .exhausted {
            return colors.warning
        }
        return fill
    }

    private func figure(_ presentation: WindowPresentation, severity: Severity) -> some View {
        let text = PercentText.figure(presentation)
        return Text(verbatim: text)
            .usageFont(preview ? .compactFigure : .dialFigure)
            .foregroundStyle(expired || !presentation.hasFigure ? colors.faint : colors.figureColor(severity))
            .fixedSize(horizontal: true, vertical: true)
            .figureUnit(key: [text, mode.rawValue], anchor: .center)
            .subject(entry.headlineWindowID)
    }

    private func windowStamp(_ row: GlanceRow, validity: ReadingValidity) -> String {
        let label = DisplayText.windowLabel(row.label, category: row.category, scope: row.scope)
        if validity == .resetDue {
            let stamp = String(localized: "Reset due")
            return String(localized: "\(label) · \(stamp)")
        }
        if let reset = row.resetAt {
            let stamp = Countdown.absolute(reset, now: now, calendar: calendar)
            return String(localized: "\(label) · \(stamp)")
        }
        return label
    }

    private func spoken(_ presentation: WindowPresentation, row: GlanceRow?, validity: ReadingValidity) -> String {
        // A window with no figure is spoken as Unknown alone, not as "dash remaining".
        var parts = presentation.hasFigure
            ? [PercentText.spoken(PercentText.figure(presentation), mode)]
            : [String(localized: "Unknown")]
        if let row {
            let label = DisplayText.windowLabel(row.label, category: row.category, scope: row.scope)
            parts.append(String(localized: "Headline: \(label)"))
            if let reset = row.resetAt {
                let stamp = Countdown.absolute(reset, now: now, calendar: calendar)
                parts.append(String(localized: "Resets \(stamp)"))
            }
        }
        switch validity {
        case .current:
            if let row, row.severity == .low || row.severity == .exhausted || row.severity == .limited {
                parts.append(SeverityPalette.label(row.severity))
            }
        case .stale: parts.append(String(localized: "Stale"))
        case .resetDue: parts.append(String(localized: "Reset due"))
        case .error: parts.append(String(localized: "Error"))
        }
        if expired {
            parts.append(account.signInOnServer
                ? String(localized: "Sign-in needed · showing last known data")
                : String(localized: "Sign-in expired · showing last known data"))
            parts.append(DisplayText.reconnect(signInOnServer: account.signInOnServer))
        }
        if !expired || account.statusMessage != NotificationEvaluator.signInExpiredMessage,
           let message = usageStatusMessage(account, paused: syncStatus?.paused == true) {
            parts.append(message)
        }
        if let syncStatus { parts.append(syncStatus.text) }
        return parts.joined(separator: ", ")
    }
}

private struct OverviewDialButtonStyle: ButtonStyle {
    @Environment(\.usageAppearance) private var appearance
    private var colors: UsagePalette { appearance.colors }
    var dashed = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? colors.raised : dashed ? Color.clear : colors.surface,
                in: RoundedRectangle(cornerRadius: UsageRadius.card, style: .continuous))
            .overlay {
                if dashed {
                    RoundedRectangle(cornerRadius: UsageRadius.card, style: .continuous)
                        .stroke(colors.control, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                }
            }
            .pressRelease(isPressed: configuration.isPressed)
    }
}
