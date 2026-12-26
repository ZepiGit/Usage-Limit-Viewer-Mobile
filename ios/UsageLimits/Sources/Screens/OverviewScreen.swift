import SwiftUI
import UsageLimitsKit

enum OverviewRoute: Hashable {
    case manageCredits
    case cliProxy

    @MainActor @ViewBuilder var destination: some View {
        switch self {
        case .manageCredits: CreditsScreen()
        case .cliProxy: CliProxyScreen()
        }
    }
}

struct OverviewScreen: View {
    @Environment(\.usageAppearance) private var appearance
    private var colors: UsagePalette { appearance.colors }
    @EnvironmentObject private var store: UsageStore
    @Environment(\.claudeAnimationVisible) private var claudeAnimationVisible
    @ReducesMotion private var reduceMotion
    @State private var filter = OverviewFilter.all
    @State private var arrangement: [String]?
    @State private var listMotionArmed = false
    @State private var isAdding = false
    @State private var isAddingCredit = false
    @State private var creditsExpanded = false

    let isSelected: Bool
    let openAccount: (String) -> Void

    var body: some View {
        let presentation = store.overview(store.settings.overviewLayout == .list ? filter : .all)
        let glance = presentation.glance
        let canArrange = store.hasLoaded && glance.accounts.count >= 2
        return NavigationStack {
            Group {
                if let arrangement, canArrange {
                    OverviewOrderList(glance: glance, entries: presentation.all.accounts, startingOrder: arrangement) {
                        self.arrangement = nil
                    }
                } else {
                    overview(presentation)
                        .refreshable { await store.refresh() }
                }
            }
            .navigationTitle("Overview")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: OverviewRoute.self) { $0.destination }
            .marketingDemoLabel()
            .toolbar {
                if canArrange {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        if arrangement != nil {
                            Button("Done") { arrangement = nil }
                                .accessibilityIdentifier("overview-reorder-done")
                        } else {
                            Button("Reorder") {
                                filter = .all
                                arrangement = presentation.all.accounts.map(\.id)
                            }
                            .accessibilityIdentifier("overview-reorder")
                        }
                    }
                }
            }
            .sheet(isPresented: $isAdding) { AddAccountSheet() }
            .sheet(isPresented: $isAddingCredit) { AddCreditSheet() }
            .armingListMotion($listMotionArmed, loaded: store.hasLoaded)
            .onChange(of: canArrange) { if !$0 { arrangement = nil } }
            .onChange(of: isSelected) { selected in
                if !selected {
                    arrangement = nil
                    filter = .all
                    creditsExpanded = false
                }
            }
            .onChange(of: store.credits.isEmpty) { empty in
                if empty { creditsExpanded = false }
            }
            .onChange(of: store.settings.overviewLayout) { chosen in
                if chosen == .dials { filter = .all }
            }
        }
        .onDisappear { arrangement = nil }
    }

    private func overview(_ presentation: OverviewCache.Presentation) -> some View {
        let layout = store.settings.overviewLayout
        let glance = presentation.glance
        let usageByID = presentation.usageByID
        let projection = presentation.projection
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header(projection.header, attentionCount: projection.attentionCount)
                OverviewBlocks(showCredits: store.hasLoaded && store.settings.overviewShowCredits,
                               showFirst: store.settings.overviewShowFirst) {
                    if !store.hasLoaded {
                        loading
                    } else if store.registerUnreadable {
                        UnreadableAccountRegister(identifier: "overview-register-unreadable")
                        #if DEBUG
                        if store.hasUnreadableRegisterFixture && !store.isRefreshing {
                            Button { Task { await store.recoverUnreadableRegisterFixture() } } label: {
                                Text(verbatim: "Repair test register and load")
                            }
                            .accessibilityIdentifier("overview-recover-register-fixture")
                        }
                        #endif
                    } else if glance.accounts.isEmpty {
                        empty
                    } else if layout == .list {
                        filters(attentionCount: projection.attentionCount)
                        accountList(projection.accounts, staleAfter: glance.staleAfter, usageByID: usageByID)
                        if !projection.accounts.isEmpty {
                            Text("The emphasised line is the account’s headline.")
                                .usageFont(.small)
                                .foregroundStyle(colors.faint)
                        }
                        addAccount.buttonStyle(OutlineButtonStyle(fullWidth: true))
                        syncCliProxy.buttonStyle(OutlineButtonStyle(fullWidth: true))
                    } else {
                        OverviewDials(entries: projection.accounts, now: store.now, staleAfter: glance.staleAfter,
                            mode: store.settings.percentDisplay, calendar: store.presentationCalendar,
                            usageByID: usageByID, openAccount: openAccount, addAccount: { isAdding = true })
                        syncCliProxy.buttonStyle(OutlineButtonStyle(fullWidth: true))
                        Text("Each dial shows the account’s headline. Tap one for every window and its resets.")
                            .usageFont(.small)
                            .foregroundStyle(colors.faint)
                    }
                } credits: {
                    OverviewCredits(entries: store.credits, now: store.now, staleAfter: glance.staleAfter,
                        layout: store.settings.overviewCreditLayout, expanded: creditsExpanded,
                        setExpanded: setCreditsExpanded, add: { isAddingCredit = true })
                }
            }
            .listMotion(value: projection.accounts.map(\.id), armed: listMotionArmed && isSelected)
            .padding(16)
            .readableWidth()
        }
        .accessibilityIdentifier("overview-scroll")
        .hoorayViewport("overview")
        .claudeCameoViewport(visible: isSelected && !isAdding && !isAddingCredit)
        .environment(\.claudeAnimationVisible, claudeAnimationVisible && !isAdding && !isAddingCredit)
        .background(colors.ground)
        .onDisappear { creditsExpanded = false }
    }

    private func header(_ header: OverviewHeader, attentionCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { title; Spacer(minLength: 0); headerActions }
                VStack(alignment: .leading, spacing: 4) { title; headerActions }
            }
            if !store.hasLoaded {
                Text("Loading usage").usageFont(.small).foregroundStyle(colors.faint)
            } else if store.accounts.isEmpty && !store.registerUnreadable {
                Text(verbatim: store.credits.isEmpty ? String(localized: "No accounts yet")
                    : String(localized: "No usage accounts yet"))
                    .usageFont(.small).foregroundStyle(colors.faint)
            } else if let subtitle = headerSubtitle(header, attentionCount: attentionCount) {
                Text(verbatim: subtitle).usageFont(.small).foregroundStyle(colors.faint)
            }
        }
    }

    private var title: some View {
        Text("Usage Limits").usageFont(.title).foregroundStyle(colors.ink)
            .accessibilityAddTraits(.isHeader)
    }

    private var headerActions: some View {
        HStack(spacing: 8) {
            if store.hasLoaded && !store.accounts.isEmpty {
                let mode = store.settings.percentDisplay
                Button(action: toggleMode) {
                    Text(mode == .left ? String(localized: "% left") : String(localized: "% used"))
                        .usageFont(.smallStrong)
                        .foregroundStyle(colors.muted)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .frame(minWidth: 44, minHeight: 32)
                        .overlay(RoundedRectangle(cornerRadius: UsageRadius.control, style: .continuous)
                            .stroke(colors.control, lineWidth: 1))
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mode == .left ? String(localized: "Show percentage used") : String(localized: "Show percentage left"))
                .accessibilityValue(mode == .left ? String(localized: "Left") : String(localized: "Used"))
                .accessibilityIdentifier("overview-display-mode")
            }
            Button { Task { await store.refresh() } } label: {
                Group {
                    if store.isRefreshing { ActivityMark(still: .progressIndicator) }
                    else { Image(systemName: "arrow.clockwise") }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(colors.ink)
            .accessibilityLabel(store.isRefreshing ? String(localized: "Refreshing…") : String(localized: "Refresh"))
            .disabled(store.isRefreshing)
        }
    }

    private func headerSubtitle(_ header: OverviewHeader, attentionCount: Int) -> String? {
        let phrase: String? = switch header.kind {
        case .attention: attentionCount == 1 ? String(localized: "1 needs attention")
            : String(localized: "\(attentionCount.formatted()) need attention")
        case .room: String(localized: "All accounts have room")
        case .resetOnly, .none: nil
        }
        if let reset = header.resetAt {
            let stamp = Countdown.absolute(reset, now: store.now, calendar: store.presentationCalendar)
            if let phrase { return String(localized: "\(phrase) · next reset \(stamp)") }
            return String(localized: "Next reset \(stamp)")
        }
        return phrase
    }

    private func filters(attentionCount: Int) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { filterButtons(attentionCount: attentionCount) }
                .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 0) {
                filterButtons(attentionCount: attentionCount, fullWidth: true)
            }
        }
    }

    private func filterButtons(attentionCount: Int, fullWidth: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: UsageRadius.control, style: .continuous)
        return ForEach(OverviewFilter.allCases, id: \.self) { option in
            let selected = filter == option
            Button { filter = option } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(filterLabel(option))
                    if option == .needsAttention && attentionCount > 0 {
                        Text(attentionCount.formatted()).fixedSize(horizontal: true, vertical: false)
                    }
                }
                .usageFont(selected ? .bodyStrong : .body)
                .foregroundStyle(selected ? colors.ink : colors.muted)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .frame(minWidth: 44, maxWidth: fullWidth ? .infinity : nil, minHeight: 32,
                       alignment: fullWidth ? .leading : .center)
                .background(selected ? colors.raised : Color.clear, in: shape)
                .overlay(shape.stroke(selected ? colors.muted : colors.control, lineWidth: 1))
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(DisplayText.selection(selected))
            .accessibilityIdentifier("overview-filter-\(option.rawValue)")
        }
        .motion(.stateChange, value: filter)
    }

    private func filterLabel(_ option: OverviewFilter) -> String {
        switch option {
        case .all: return String(localized: "All")
        case .needsAttention: return String(localized: "Needs attention")
        case .resetsToday: return String(localized: "Resets today")
        }
    }

    private func accountList(_ rows: [OverviewProjection.Entry], staleAfter: TimeInterval,
                             usageByID: [String: AccountUsage]) -> some View {
        LazyLedger {
            if rows.isEmpty {
                Text("No accounts match this filter.")
                    .usageFont(.body)
                    .foregroundStyle(colors.muted)
                    .padding(16)
                    .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            }
            ForEach(rows) { row in
                VStack(spacing: 0) {
                    if row.id != rows.first?.id { LedgerDivider() }
                    Button { openAccount(row.id) } label: {
                        OverviewAccountContent(entry: row, staleAfter: staleAfter, now: store.now,
                            mode: store.settings.percentDisplay, calendar: store.presentationCalendar,
                            showSubscriptionTier: store.settings.showSubscriptionTier,
                            syncStatus: usageByID[row.id].map { SyncStatus(usage: $0, store: store) })
                    }
                    .buttonStyle(OverviewRowButtonStyle())
                    .accessibilityIdentifier("overview-account-\(row.id)")
                }
                .listItemMotion(armed: listMotionArmed && isSelected)
            }
        }
    }

    private var loading: some View {
        VStack(spacing: 8) {
            AccountSkeletonCard()
            AccountSkeletonCard()
            #if DEBUG
            if store.isMarketingDemo {
                Button { store.finishDemoLoad() } label: { Text(verbatim: "Load demo accounts") }
                    .accessibilityIdentifier("overview-release-demo-load")
            }
            #endif
        }
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image("OverviewBrandMark")
                .resizable().scaledToFit().frame(height: 128)
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: store.credits.isEmpty ? String(localized: "Nothing to monitor yet")
                    : String(localized: "No usage accounts yet"))
                    .usageFont(.emptyTitle).foregroundStyle(colors.ink)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("overview-usage-empty-title")
                Text("Add an AI subscription to see its limits and resets here. Sign-in details stay on this device.")
                    .usageFont(.body).foregroundStyle(colors.muted)
            }
            addAccount.buttonStyle(InkButtonStyle(fullWidth: true))
            syncCliProxy.buttonStyle(InkButtonStyle(fullWidth: true))
            if !store.settings.overviewShowCredits
                || (store.settings.overviewCreditLayout == .compact && !store.credits.isEmpty && !creditsExpanded) {
                Button { isAddingCredit = true } label: {
                    Label("Track a prepaid credit balance", systemImage: "plus")
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(OutlineButtonStyle(fullWidth: true))
                .accessibilityIdentifier("overview-add-credit")
            }
        }
    }

    private var addAccount: some View {
        Button { isAdding = true } label: {
            Label("Add account", systemImage: "plus")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("overview-add-account")
    }

    private var syncCliProxy: some View {
        NavigationLink(value: OverviewRoute.cliProxy) {
            Label("Sync CLIProxyAPI", systemImage: "plus")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("overview-sync-cliproxy")
    }

    private func setCreditsExpanded(_ expanded: Bool) {
        withAnimation(Motion.contentSwap.animation(reduceMotion: reduceMotion)) {
            creditsExpanded = expanded
        }
    }

    private func toggleMode() {
        withAnimation(Motion.contentSwap.animation(reduceMotion: reduceMotion)) {
            store.settings.percentDisplay = store.settings.percentDisplay == .used ? .left : .used
        }
    }
}

struct OverviewAccountContent: View {
    @Environment(\.usageAppearance) private var appearance
    private var colors: UsagePalette { appearance.colors }
    let entry: OverviewProjection.Entry
    let staleAfter: TimeInterval
    let now: Date
    let mode: PercentDisplay
    let calendar: Calendar
    let showSubscriptionTier: Bool
    var syncStatus: SyncStatus? = nil
    var preview = false

    private var account: GlanceAccount { entry.account }
    private var expired: Bool { account.connectionStatus == .reconnectRequired }
    private var title: String {
        showSubscriptionTier ? account.title : provider?.displayName ?? account.title
    }
    private var provider: ProviderID? { account.providerID.flatMap(ProviderID.init(rawValue:)) }
    private var claudeMood: ClaudeCodeMood {
        guard provider == .claude, let id = entry.headlineWindowID else { return .idle }
        return ClaudeCodeMood.steady(for: account.candidates.first { $0.sourceWindowID == id })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: preview ? 5 : 8) {
            HStack(spacing: preview ? 8 : 10) {
                if let provider {
                    ClaudeProviderBadge(provider: provider, mood: claudeMood, size: preview ? 20 : 28,
                        accountID: preview ? nil : entry.id)
                    #if DEBUG
                    .environment(\.claudeAnimationDiagnosticID, "\(preview ? "preview-list" : "list"):\(entry.id)")
                    #endif
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title).usageFont(preview ? .previewTitle : .accountTitle).foregroundStyle(colors.ink)
                    if let identity = account.subtitle {
                        Text(verbatim: identity).usageFont(.small).foregroundStyle(colors.muted)
                    }
                }
                if !preview { Spacer(minLength: 0) }
                mark
                if !preview {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 16)).foregroundStyle(colors.faint)
                        .accessibilityHidden(true)
                }
            }
            VStack(alignment: .leading, spacing: preview ? 5 : 6) {
                ForEach(account.candidates, id: \.sourceWindowID) { row in
                    WindowRow(row: row, now: now,
                        severity: expired ? .stale : account.displaySeverity(of: row, at: now, staleAfter: staleAfter),
                        validity: account.readingValidity(of: row, at: now, staleAfter: staleAfter),
                        mode: mode, compact: true,
                        headline: row.sourceWindowID == entry.headlineWindowID,
                        expired: expired, calendar: calendar, preview: preview)
                }
                if expired {
                    Text(verbatim: account.signInOnServer
                        ? String(localized: "Sign-in needed · showing last known data")
                        : String(localized: "Sign-in expired · showing last known data"))
                        .usageFont(.small).foregroundStyle(colors.negativeText)
                }
                if !expired || account.statusMessage != NotificationEvaluator.signInExpiredMessage,
                   let message = usageStatusMessage(account, paused: syncStatus?.paused == true) {
                    Text(verbatim: message).usageFont(.small).foregroundStyle(colors.muted)
                }
                if !expired && [.stale, .error, .unknown].contains(account.severity) {
                    Text(verbatim: SeverityPalette.label(account.severity))
                        .usageFont(.small).foregroundStyle(colors.muted)
                }
                if let syncStatus { syncStatus }
            }
            .padding(.leading, preview ? 28 : 38)
        }
        .padding(.leading, preview ? 0 : 16)
        .padding(.trailing, preview ? 0 : 12)
        .padding(.vertical, preview ? 4 : 14)
        .frame(maxWidth: .infinity, minHeight: preview ? nil : 44, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var mark: some View {
        let severity: Severity = expired ? .error : account.quotaSeverity
        if severity != .healthy {
            Circle()
                .fill(severity == .medium ? Color.clear : colors.accent(severity))
                .overlay(Circle().stroke(colors.accent(severity), lineWidth: severity == .medium ? 1.5 : 0))
                .frame(width: 8, height: 8)
                .accessibilityLabel(expired ? DisplayText.reconnect(signInOnServer: account.signInOnServer) : SeverityPalette.label(severity))
                .accessibilityIdentifier("overview-mark-\(account.id)")
        }
    }
}

private struct OverviewRowButtonStyle: ButtonStyle {
    @Environment(\.usageAppearance) private var appearance
    private var colors: UsagePalette { appearance.colors }
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? colors.raised : Color.clear)
            .pressRelease(isPressed: configuration.isPressed)
    }
}

/// One quota window: its name, what is left, a bar, and when it returns.
struct WindowRow: View {
    @Environment(\.usageAppearance) private var appearance
    private var colors: UsagePalette { appearance.colors }

    let row: GlanceRow
    let now: Date
    /// What colours the figure. The caller's aged verdict where it has one; a row's own severity
    /// knows only its percentage, so left alone it paints a stale reading as fresh.
    var severity: Severity? = nil
    /// Whether the reading can be trusted, which decides how the bar is painted. Separate from
    /// `severity`, which only colours the figure. Not defaulted: a caller that forgets it would
    /// paint a stale reading as fresh.
    let validity: ReadingValidity
    /// Which side the figure and the bar count. Not defaulted: a caller that forgets it would
    /// silently show LEFT on a screen the user switched to USED.
    let mode: PercentDisplay
    var compact = false
    var headline = false
    var expired = false
    var calendar = Calendar.current
    var preview = false
    var displayPreviewTitle: String? = nil

    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .caption) private var compactNameWidth: CGFloat = 58
    @ScaledMetric(relativeTo: .subheadline) private var compactFigureWidth: CGFloat = 42
    @ScaledMetric(relativeTo: .caption) private var stampWidth: CGFloat = 104

    private var shown: Severity { severity ?? row.severity }
    /// Built from the raw row — an aged `severity` replaces it for the figure's colour only.
    private var presentation: WindowPresentation {
        WindowPresentation(remaining: row.remainingPercent, severity: row.severity, validity: expired ? .stale : validity, mode: mode)
    }
    private var segmentColors: [Color] { [colors.data, colors.ink, colors.faint, colors.muted] }

    /// The window's name: the three horizons the app names itself are translated, a provider's
    /// own label is shown as it came.
    private var rowLabel: String {
        DisplayText.windowLabel(row.label, category: row.category, scope: row.scope)
    }

    /// "left" or "used": the word that says which side the figure counts.
    private var sideWord: String { PercentText.sideWord(mode) }

    var body: some View {
        if let displayPreviewTitle {
            VStack(alignment: .leading, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        displayTitle(displayPreviewTitle).fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 0)
                        figure.fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        displayTitle(displayPreviewTitle)
                        figure
                    }
                }
                UsageBar(presentation: presentation).accessibilityHidden(true)
            }
        } else if compact {
            let stamp = preview ? nil : resetStampText
            Group {
                if typeSize >= .xxxLarge {
                    stacked(stamp: stamp)
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            name.frame(width: preview ? 50 : compactNameWidth, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                            bar.frame(minWidth: 24)
                            figure.frame(width: preview ? 34 : compactFigureWidth, alignment: .trailing)
                                .fixedSize(horizontal: false, vertical: true)
                            if !preview {
                                Text(verbatim: stamp ?? "")
                                    .usageFont(.small)
                                    .foregroundStyle(colors.faint)
                                    .multilineTextAlignment(.trailing)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(width: stampWidth, alignment: .trailing)
                            }
                        }
                        stacked(stamp: stamp)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(compactAccessibilityLabel(stamp: stamp))
        } else {
            detail
        }
    }

    private func stacked(stamp: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            name
            figure
            bar
            if let stamp {
                Text(verbatim: stamp).usageFont(.small).foregroundStyle(colors.faint)
            }
        }
    }

    private func displayTitle(_ title: String) -> some View {
        Text(verbatim: title).usageFont(.previewTitle).foregroundStyle(colors.muted)
    }

    private var name: some View {
        Text(verbatim: rowLabel)
            .usageFont(preview ? (headline ? .micro : .previewWindow) : (headline ? .smallStrong : .small))
            .foregroundStyle(headline && !expired ? colors.ink : colors.faint)
    }

    private var bar: some View {
        UsageBar(presentation: presentation, height: preview ? 3 : 4,
            emphasis: headline && !expired ? 1 : 0.4)
            .subject(row.sourceWindowID)
            .accessibilityHidden(true)
    }

    private var resetStampText: String? {
        if validity == .resetDue { return String(localized: "Reset due") }
        return row.resetAt.map { Countdown.absolute($0, now: now, calendar: calendar) }
    }

    private func compactAccessibilityLabel(stamp: String?) -> Text {
        let spokenFigure = presentation.hasFigure
            ? PercentText.spoken(figureText, mode) : String(localized: "Unknown")
        let reading = String(localized: "\(rowLabel): \(spokenFigure)")
        var parts = [headline ? String(localized: "Headline: \(reading)") : reading]
        if let stamp { parts.append(stamp) }
        if validity == .stale || validity == .error { parts.append(SeverityPalette.label(shown)) }
        return Text(verbatim: parts.joined(separator: ", "))
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: rowLabel)
                    .usageFont(.body)
                    .foregroundStyle(colors.muted)
                Spacer()
                figure
            }

            if row.segments.isEmpty || presentation.fillState == .noFill {
                UsageBar(presentation: presentation)
                    .subject(row.sourceWindowID)
                    .accessibilityLabel(String(localized: "\(rowLabel): \(PercentText.spoken(figureText, mode))"))
            } else {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(colors.rule)
                        ForEach(row.segments.indices, id: \.self) { index in
                            let start = min(row.segments.prefix(index).reduce(0) { $0 + $1.usedPercent }, totalUsed)
                            let end = min(start + row.segments[index].usedPercent, totalUsed)
                            Rectangle().fill(validity == .current && !expired
                                ? segmentColors[index % segmentColors.count] : colors.staleMark)
                                .frame(width: geometry.size.width * CGFloat((end - start) / 100))
                                .offset(x: geometry.size.width * CGFloat(start / 100))
                        }
                        if totalUsed - segmentTotal >= 0.5 {
                            Rectangle().fill(colors.faint)
                                .frame(width: geometry.size.width * CGFloat((totalUsed - segmentTotal) / 100))
                                .offset(x: geometry.size.width * CGFloat(segmentTotal / 100))
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                }
                .frame(height: 6)
                .accessibilityLabel(String(localized: "\(rowLabel): \(PercentText.spoken(figureText, mode))"))
                Text("Usage breakdown").usageFont(.small).foregroundStyle(colors.muted)
                ForEach(row.segments.indices, id: \.self) { index in
                    HStack(spacing: 6) {
                        Circle().fill(segmentColors[index % segmentColors.count]).frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text(verbatim: segmentLegend(row.segments[index]))
                            .usageFont(.small).foregroundStyle(colors.muted)
                    }
                }
            }

            if validity == .resetDue {
                Text("Reset due").usageFont(.small).foregroundStyle(colors.faint)
            } else if let resetAt = row.resetAt {
                Text(verbatim: Countdown.resetsInLine(until: resetAt, from: now, texts: LocalizedCountdownTexts()))
                    .usageFont(.small)
                    .foregroundStyle(colors.faint)
            }
        }
    }

    private var figureFont: UsageFont {
        if !presentation.hasFigure { return .small }
        if displayPreviewTitle != nil { return .displayPreviewFigure }
        if preview { return .previewFigure }
        return compact ? .compactFigure : .figure
    }

    private var figure: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(figureText)
                .usageFont(figureFont)
                .foregroundStyle(!presentation.hasFigure || expired ? colors.faint
                    : compact && !headline ? colors.muted : colors.figureColor(shown))
            if presentation.hasFigure && !compact {
                Text(sideWord).usageFont(.small).foregroundStyle(colors.muted)
            }
        }
        .figureUnit(key: presentation.hasFigure ? [figureText, sideWord] : [figureText], anchor: .trailing)
        .subject(row.sourceWindowID)
    }

    /// "Opus usage: 20%": the segment's own label is data, and its share is a used figure whatever
    /// the mode, since the bar it belongs to always draws usage.
    private func segmentLegend(_ segment: UsageSegment) -> String {
        let token = UsageWindow.percentToken(segment.usedPercent, exhausted: false, mode: .left)
        let share = PercentText.figure(token: token)
        return String(localized: "\(segment.label) usage: \(share)")
    }

    private var totalUsed: Double { min(row.remainingPercent.map { 100 - $0 } ?? row.segments.reduce(0) { $0 + $1.usedPercent }, 100) }
    private var segmentTotal: Double { min(row.segments.reduce(0) { $0 + $1.usedPercent }, totalUsed) }

    /// An em dash, never a zero.
    ///
    /// A window whose percentage the provider did not report is unknown, and "0%" would state
    /// something it never said — in the one direction that would make a user stop working.
    private var figureText: String {
        PercentText.figure(presentation)
    }
}

