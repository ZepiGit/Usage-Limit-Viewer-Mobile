import SwiftUI
import UsageLimitsKit

struct WhatsNewSheet: View {
    @Environment(\.usageAppearance) private var appearance
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var recorded = false
    let update: WhatsNew

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(String(localized: "What’s new in \(update.version)"))
                        .usageFont(.title)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("whats-new-title")
                    bullet(Text(String(localized: "Check daily usage trends and forecasts for each limit.")))
                    bullet(Text(String(localized: "See when each account refreshes and get help if sign-in fails.")))
                    bullet(Text(String(localized: "Pin a balance to your Lock Screen, set low credit alerts and choose quiet hours.")))
                    bullet(Text(String(localized: "Find encrypted backups in Settings, now grouped by topic.")))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
                .foregroundStyle(appearance.colors.ink)
            }
            .accessibilityIdentifier("whats-new-scroll")
            Button("Close") { dismiss() }
                .buttonStyle(InkButtonStyle(fullWidth: true))
                .accessibilityIdentifier("whats-new-close")
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
        }
        .background(appearance.colors.ground)
        .task(id: scenePhase) {
            guard scenePhase == .active, !recorded else { return }
            do {
                try update.recordBuild()
                recorded = true
            } catch {
                print("[UsageLimits] Could not save the local release marker.")
            }
        }
    }

    private func bullet(_ text: Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(verbatim: "•").accessibilityHidden(true)
            text.fixedSize(horizontal: false, vertical: true)
        }
        .usageFont(.body)
    }
}
