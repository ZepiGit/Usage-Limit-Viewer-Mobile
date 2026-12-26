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
                    english("What’s new in \(update.version)")
                        .usageFont(.title)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("whats-new-title")
                    bullet("CLIProxyAPI sync: connect your server once and all enabled, supported accounts appear automatically.")
                    bullet("On Overview, tap Sync CLIProxyAPI below Add account.")
                    bullet("To put your accounts in your own order, tap Reorder on Overview.")
                    bullet("Overview scrolls more smoothly.")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
                .foregroundStyle(appearance.colors.ink)
            }
            .accessibilityIdentifier("whats-new-scroll")
            Button(action: { dismiss() }) { english("Got it") }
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

    private func english(_ text: String) -> Text {
        var content = AttributedString(text)
        content.languageIdentifier = "en"
        return Text(content)
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(verbatim: "•").accessibilityHidden(true)
            english(text).fixedSize(horizontal: false, vertical: true)
        }
        .usageFont(.body)
    }
}
