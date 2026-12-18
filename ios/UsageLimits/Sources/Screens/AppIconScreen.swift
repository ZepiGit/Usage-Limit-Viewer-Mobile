import SwiftUI
import UIKit

enum AppIconChoice: CaseIterable {
    case current, gaugeCoin, aiGauge, aiHourglass, aiRefreshRing, aiBattery

    private static let catalog: [(id: AppIconChoice, assetSuffix: String, label: String)] = [
        (.current, "Current", String(localized: "Default")),
        (.gaugeCoin, "GaugeCoin", String(localized: "Gauge Coin")),
        (.aiGauge, "AIGauge", String(localized: "Gauge")),
        (.aiHourglass, "AIHourglass", String(localized: "Hourglass")),
        (.aiRefreshRing, "AIRefreshRing", String(localized: "Refresh Ring")),
        (.aiBattery, "AIBattery", String(localized: "Battery")),
    ]

    static var allCases: [AppIconChoice] { catalog.map(\.id) }
    private var metadata: (id: AppIconChoice, assetSuffix: String, label: String) {
        Self.catalog.first { $0.id == self }!
    }
    var iconName: String? { self == .current ? nil : "AppIcon-\(metadata.assetSuffix)" }
    var previewAsset: String { "AppIconPreview\(metadata.assetSuffix)" }
    var label: String { metadata.label }

    @MainActor
    static var active: AppIconChoice {
        allCases.first { $0.iconName == UIApplication.shared.alternateIconName } ?? .current
    }
}

struct AppIconScreen: View {
    @Environment(\.usageAppearance) private var appearance
    @Environment(\.dynamicTypeSize) private var typeSize
    private var colors: UsagePalette { appearance.colors }
    @State private var selected = AppIconChoice.active
    @State private var applying = false
    @State private var showError = false
    @State private var errorMessage = ""

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(minimum: 96), spacing: 12), count: typeSize >= .accessibility3 ? 1 : typeSize >= .accessibility1 ? 2 : 3)
    }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(AppIconChoice.allCases, id: \.self) { choice in
                    Button {
                        guard choice != selected, UIApplication.shared.supportsAlternateIcons else { return }
                        applying = true
                        Task { @MainActor in
                            defer { applying = false }
                            do {
                                try await UIApplication.shared.setAlternateIconName(choice.iconName)
                                selected = AppIconChoice.active
                            } catch {
                                errorMessage = error.localizedDescription
                                showError = true
                            }
                        }
                    } label: {
                        VStack(spacing: 6) {
                            Image(choice.previewAsset)
                                .resizable()
                                .frame(width: 56, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 14)
                                        .stroke(selected == choice ? colors.ink : .clear, lineWidth: 1.5)
                                }
                            Text(choice.label).usageFont(.small).foregroundStyle(colors.ink)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, minHeight: 100)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
                    .disabled(applying || !UIApplication.shared.supportsAlternateIcons)
                    .accessibilityLabel(choice.label)
                    .accessibilityValue(DisplayText.selection(selected == choice))
                }
            }
            .padding(16)
        }
        .background(colors.ground)
        .navigationTitle("App icon")
        .alert("Could not change icon", isPresented: $showError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage)
        }
    }
}
