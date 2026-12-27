import Combine
import SwiftUI
import UIKit
import UsageLimitsKit

@main
struct UsageLimitsApp: App {

    @StateObject private var store = UsageStore()

    init() {
        #if DEBUG
        if MarketingDemo.isEnabled {
            _pendingUpdate = State(initialValue: nil)
            return
        }
        #endif
        _pendingUpdate = State(initialValue: UsageStore.sharedContainer.flatMap {
            Self.updateBeforeBoot(in: $0)
        })
        // Registration must happen before launch finishes; later is a programmer error the
        // system traps rather than reports, and the app then never refreshes in the background
        // again. The store's own container is handed over rather than a second one: two
        // containers mean two credential stores and two sets of in-flight refresh locks, and
        // that lock exists precisely so one rotating refresh token cannot be spent twice.
        if let container = UsageStore.sharedContainer {
            BackgroundRefresh.register(container: container)
        }
        // Before launch finishes, for the same reason as the background registration: the
        // system delivers a launch tap to whoever is the delegate AT THAT MOMENT, so installing
        // it later means the first notification a user acts on is the one that does not route.
        NotificationRouter.shared.install()
    }

    /// Whether the process was started by the UI test bundle.
    ///
    /// One flag, read in one place. On its own `-ui-testing` suppresses a system permission
    /// prompt. It must never change what the app computes or displays, or the tests would be
    /// checking a different app from the one that ships. The sole display exception is hiding
    /// random decorative cameos. Debug fixtures also require their own flag.
    ///
    /// `nonisolated`, because it reads the process arguments and nothing of this type, and the
    /// shared container is built outside the main actor.
    nonisolated static var isUITesting: Bool {
        ProcessInfo.processInfo.arguments.contains("-ui-testing")
    }

    private static func updateBeforeBoot(in container: UsageLimitsContainer) -> WhatsNew? {
        #if DEBUG
        // Other UI fixtures seed account files before boot, not by upgrading the app.
        let flags = ProcessInfo.processInfo.arguments
        if isUITesting && flags.contains(where: { $0.hasPrefix("-fixture-") }) && !flags.contains("-fixture-whats-new") {
            return nil
        }
        #endif
        let info = Bundle.main.infoDictionary
        guard let version = info?["CFBundleShortVersionString"] as? String, !version.isEmpty,
              let code = info?["CFBundleVersion"] as? String, let build = Int(code) else { return nil }
        do {
            return try WhatsNew(container: container, version: version, build: build)
        } catch {
            print("[UsageLimits] Could not prepare the local release marker.")
            return nil
        }
    }

    /// Which tab is showing. Lifted out of `TabView`'s own state so a widget tap can select
    /// one: a deep link that opened the app on whatever tab was last used would make the
    /// tile's destination a coin toss.
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab: RootView.Tab = .overview
    @State private var router = OverviewRouter()
    @State private var detail: DetailRoute?
    @State private var pendingUpdate: WhatsNew?
    @State private var showingUpdate = false
    @State private var requestedNotifications = false

    private enum LaunchPrompt: Equatable { case whatsNew, notifications }

    private var launchPrompt: LaunchPrompt? {
        guard scenePhase == .active, store.settingsLoaded else { return nil }
        if pendingUpdate != nil { return .whatsNew }
        guard !Self.isUITesting, !store.isMarketingDemo, detail == nil, store.lastError == nil else { return nil }
        return .notifications
    }

    private enum DetailRoute: Identifiable, Hashable {
        case account(String, unavailable: Bool)
        case credits

        var id: Self { self }
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if Self.isUITesting && ProcessInfo.processInfo.arguments.contains("-fixture-sign-in-motion") {
                AddAccountSheet.motionAccessibilityFixture()
                    .environmentObject(store)
                    .appAppearance(store.settings)
                    .environment(\.reduceMotionOverride, ProcessInfo.processInfo.arguments.contains("-reduce-motion"))
            } else if Self.isUITesting && ProcessInfo.processInfo.arguments.contains("-fixture-credits-widget") {
                CreditsWidgetFixture()
            } else {
                appContent
            }
            #else
            appContent
            #endif
        }
    }

    private var appContent: some View {
        RootView(tab: $tab, claudeAnimationVisible: detail == nil && pendingUpdate == nil, openAccount: openAccount)
            .disabled(pendingUpdate != nil)
            // A widget or notification tap can arrive during the sheet. Keep its destination
            // but give the cover its binding only after the sheet has finished dismissing.
            .fullScreenCover(item: pendingUpdate == nil ? $detail : .constant(nil)) { route in
                NavigationStack {
                    detailScreen(route)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Close") { detail = nil }
                                    .accessibilityIdentifier("overview-close-detail")
                            }
                        }
                }
                .environmentObject(store)
                .appAppearance(store.settings)
                .environment(\.hoorayPlayback, store.hoorayPlayback)
                .hoorayOpening(playback: store.hoorayPlayback, ready: store.hasLoaded && store.openingClaimed)
                .environment(\.providerIconChoices, store.settings.providerIcons)
                .environment(\.claudeAnimationVisible, true)
                #if DEBUG
                .motionLogOverlay()
                #endif
                .modifier(StoreErrorAlert(store: store))
            }
            .sheet(isPresented: $showingUpdate, onDismiss: { pendingUpdate = nil }) {
                if let pendingUpdate {
                    WhatsNewSheet(update: pendingUpdate).appAppearance(store.settings)
                }
            }
            .environmentObject(store)
            .environment(\.hoorayPlayback, store.hoorayPlayback)
            .hoorayOpening(playback: store.hoorayPlayback,
                           ready: store.hasLoaded && store.openingClaimed && detail == nil && pendingUpdate == nil)
            .environment(\.providerIconChoices, store.settings.providerIcons)
            #if DEBUG
            .environment(\.reduceMotionOverride,
                ProcessInfo.processInfo.arguments.contains("-reduce-motion") ? true : nil)
            #endif
            .modifier(StoreErrorAlert(store: store, enabled: detail == nil && pendingUpdate == nil))
            .onOpenURL { url in
                apply(router.open(url, loadedAccountIDs: loadedAccountIDs))
            }
            .onChange(of: store.hasLoaded) { loaded in
                if loaded { apply(router.accountsLoaded(store.accounts.map(\.account.id))) }
            }
            .onChange(of: scenePhase) { phase in
                store.sceneChanged(phase.openingPhase)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)
                .receive(on: RunLoop.main)) { _ in
                store.updatePresentationClock()
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)
                .receive(on: RunLoop.main)) { _ in
                store.updatePresentationClock()
            }
            .task {
                guard !store.isMarketingDemo else { return }
                NotificationRouter.shared.onTap = { destination in
                    switch destination {
                    case .account(let id): openAccount(id)
                    case .credits:
                        // A newer credit tap supersedes a usage tap still waiting on the register.
                        router = OverviewRouter()
                        tab = .overview
                        detail = .credits
                    }
                }
            }
            .appAppearance(store.settings)
            // The opening owns cache load, atomic claim and then the automatic refresh.
            .task { store.sceneChanged(scenePhase.openingPhase) }
            .task(id: launchPrompt) {
                switch launchPrompt {
                case .whatsNew:
                    showingUpdate = true
                case .notifications:
                    guard !requestedNotifications else { return }
                    await store.waitForOpening()
                    guard !Task.isCancelled else { return }
                    requestedNotifications = true
                    _ = await NotificationScheduler.requestAuthorization()
                case nil:
                    break
                }
            }
    }

    @ViewBuilder
    private func detailScreen(_ route: DetailRoute) -> some View {
        switch route {
        case .credits:
            // The register remains useful even if the balance was removed after the alert.
            CreditsScreen()
        case .account(let id, let unavailable):
            AccountDetailScreen(
                accountID: id, unavailable: unavailable,
                // A removal can finish after the user has gone on to another account.
                onDisconnected: { if detail == route { detail = nil } })
                .navigationTitle("Account details")
                .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var loadedAccountIDs: [String]? {
        store.hasLoaded ? store.accounts.map(\.account.id) : nil
    }

    private func openAccount(_ id: String) {
        apply(router.notification(accountID: id, loadedAccountIDs: loadedAccountIDs))
    }

    private func apply(_ destination: OverviewDestination?) {
        guard let destination else { return }
        tab = .overview
        switch destination {
        case .overview:
            detail = nil
        case .refreshOverview:
            detail = nil
            Task { await store.refresh() }
        case .account(let id):
            detail = .account(id, unavailable: false)
        case .unavailable(let id):
            // An empty list from a register that could not be read does not say the account is
            // gone. The detail then follows the store instead of being pinned to "unavailable":
            // the storage wording now, and the account itself once a later read finds it.
            detail = .account(id, unavailable: !store.registerUnreadable)
        }
    }
}

extension ScenePhase {
    var openingPhase: AppOpeningCoordinator.Phase {
        switch self {
        case .active: return .active
        case .inactive: return .inactive
        case .background: return .background
        @unknown default: return .inactive
        }
    }
}

private struct StoreErrorAlert: ViewModifier {
    @ObservedObject var store: UsageStore
    var enabled = true

    func body(content: Content) -> some View {
        content.alert("Something went wrong", isPresented: Binding(
            get: { enabled && store.lastError != nil },
            set: { if enabled && !$0 { store.clearError() } }
        )) {
            Button("OK", role: .cancel) { store.clearError() }
        } message: {
            Text(verbatim: DisplayText.stored(store.lastError ?? ""))
        }
    }
}

struct RootView: View {
    @Environment(\.usageAppearance) private var appearance
    @EnvironmentObject private var store: UsageStore

    private var mayDrawAppContent: Bool {
        #if DEBUG
        if UsageLimitsApp.isUITesting && ProcessInfo.processInfo.arguments.contains("-fixture-settings-gates") {
            return true
        }
        #endif
        return store.settingsLoaded || store.settingsUnreadable
    }
    enum Tab: Hashable { case overview, resets, settings }

    @Binding var tab: Tab
    var claudeAnimationVisible = true
    let openAccount: (String) -> Void

    var body: some View {
        Group {
            if mayDrawAppContent {
                tabs
            } else {
                Color("LaunchNeutral").ignoresSafeArea()
            }
        }
        .modifier(ClaudeCameoOverlay(playback: store.hoorayPlayback,
            visible: claudeAnimationVisible && tab == .overview && store.hasLoaded
                && store.lastError == nil && !UsageLimitsApp.isUITesting,
            animateFigure: store.settings.animateClaudeCodeIcon,
            openingClaimed: { store.openingClaimed }))
    }

    private var tabs: some View {
        TabView(selection: $tab) {
            OverviewScreen(isSelected: tab == .overview, openAccount: openAccount)
                .environment(\.claudeAnimationVisible, claudeAnimationVisible && tab == .overview)
                .tabItem { Label("Overview", systemImage: "gauge.with.dots.needle.33percent") }
                .tag(Tab.overview)
            ResetsScreen()
                .environment(\.claudeAnimationVisible, claudeAnimationVisible && tab == .resets)
                .tabItem { Label("Resets", systemImage: "clock.arrow.circlepath") }
                .tag(Tab.resets)
            SettingsScreen()
                .environment(\.claudeAnimationVisible, claudeAnimationVisible && tab == .settings)
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(Tab.settings)
        }
        .tint(appearance.colors.ink)
        #if DEBUG
        .motionLogOverlay(visible: claudeAnimationVisible, releaseCapture: store.hoorayPlayback.captureReleaseAction)
        .claudeStillSheet()
        .overlay(alignment: .topTrailing) {
            if let stage = store.uiTestSettingsLoadStage {
                Button { store.releaseSettingsLoadGate() } label: {
                    Text(verbatim: "Continue settings load")
                }
                    .accessibilityIdentifier("settings-load-release-\(stage)")
            }
        }
        #if !os(Linux)
        .overlay(alignment: .topLeading) {
            if SettingsTrace.isEnabled {
                SettingsTraceProbe().frame(width: 1, height: 1).allowsHitTesting(false)
            }
        }
        #endif
        #endif
    }
}

#if DEBUG
private extension View {
    func motionLogOverlay(visible: Bool = true, releaseCapture: (() -> Void)? = nil) -> some View {
        overlay(alignment: .top) {
            if visible && MotionLog.isEnabled { MotionLogOverlay(releaseCapture: releaseCapture) }
        }
    }
}

/// Observed separately so publishing a note never re-evaluates the screens being logged.
private struct MotionLogOverlay: View {
    @Environment(\.usageAppearance) private var appearance
    @ObservedObject private var log = MotionLog.shared
    let releaseCapture: (() -> Void)?

    var body: some View {
        if let releaseCapture {
            Button(action: releaseCapture) { strip.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: log.text))
                .accessibilityIdentifier("hooray-capture-release")
        } else {
            strip.accessibilityIdentifier("motion-log").allowsHitTesting(false)
        }
    }

    private var strip: some View {
        Text(verbatim: log.text)
            .font(.caption2)
            .lineLimit(1)
            .padding(4)
            .frame(maxWidth: .infinity)
            .background(appearance.colors.ground)
    }
}
#endif
