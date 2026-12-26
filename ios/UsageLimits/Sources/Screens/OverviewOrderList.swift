import SwiftUI
import UsageLimitsKit

/// Both layouts use the system reorder handles. Freeze the initial rank until the first
/// move; after that the store projects pending writes over the current register.
struct OverviewOrderList: View {
    @Environment(\.usageAppearance) private var appearance
    @EnvironmentObject private var store: UsageStore
    @State private var hasMoved = false

    let glance: GlanceSnapshot
    let startingOrder: [String]
    let finish: () -> Void

    var body: some View {
        let entries = glance.overview(filter: .all, at: store.now, in: store.timeZone).accounts
        let rows = hasMoved ? glance.accounts : OverviewOrder.manual(startingOrder).applying(to: glance.accounts, id: \.id)
        let order = rows.map(\.id)
        let identities = OverviewProjection.sameProviderIdentities(in: entries)
        return List {
            ForEach(rows) { account in
                let id = account.id
                let identity = identities[id]?.overviewLabel ?? account.subtitle
                let provider = account.providerID.flatMap(ProviderID.init(rawValue:))
                let title = store.settings.showSubscriptionTier ? account.title : provider?.displayName ?? account.title
                let name = identity.map { String(localized: "\(title) · \($0)") } ?? title
                HStack(spacing: 12) {
                    if let provider { ProviderBadge(provider: provider).accessibilityHidden(true) }
                    Text(verbatim: name).usageFont(.bodyStrong).foregroundStyle(appearance.colors.ink)
                }
                .frame(minHeight: 44)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("overview-account-\(id)")
                .accessibilityActions {
                    if id != order.first {
                        Button("Move up") { move(id, by: -1, in: order) }
                    }
                    if id != order.last {
                        Button("Move down") { move(id, by: 1, in: order) }
                    }
                }
            }
            .onMove { offsets, destination in
                guard offsets.allSatisfy(order.indices.contains), (0...order.count).contains(destination) else { return }
                var changed = order
                changed.move(fromOffsets: offsets, toOffset: destination)
                if changed != order { save(changed) }
            }
            .listRowBackground(appearance.colors.surface)
            if glance.accountsManuallyOrdered {
                Button("Automatic order") {
                    store.saveOverviewOrder(.automatic)
                    finish()
                }
                .buttonStyle(TextActionStyle())
                .accessibilityIdentifier("overview-automatic-order")
                .listRowBackground(appearance.colors.surface)
            }
        }
        .environment(\.editMode, .constant(.active))
        .ledgerList()
        .readableWidth()
    }

    private func move(_ id: String, by step: Int, in order: [String]) {
        guard let index = order.firstIndex(of: id), order.indices.contains(index + step) else { return }
        var changed = order
        changed.swapAt(index, index + step)
        save(changed)
    }

    private func save(_ ids: [String]) {
        guard store.accounts.count >= 2 else { return }
        hasMoved = true
        store.saveOverviewOrder(.manual(ids))
    }
}
