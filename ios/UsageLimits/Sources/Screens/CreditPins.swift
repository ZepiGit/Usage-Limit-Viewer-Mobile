import SwiftUI
import UsageLimitsKit

struct CreditPins: View {
    @EnvironmentObject private var store: UsageStore
    @Environment(\.usageAppearance) private var appearance

    var body: some View {
        Section(header: LedgerHeader(String(localized: "Lock Screen credits"))) {
            Picker("Credit account", selection: $store.settings.lockScreenCreditKey) {
                Text("Off").tag(String?.none)
                if let key = store.settings.lockScreenCreditKey,
                   PinnedAccounts.resolveCredit(key: key, credits: store.credits) == nil {
                    Text("Unavailable").tag(Optional(key))
                }
                ForEach(store.credits.indices, id: \.self) { index in
                    let account = store.credits[index].account
                    let provider = account.provider.displayName
                    let name = account.label == provider ? provider : String(localized: "\(provider) · \(account.label)")
                    Text(verbatim: "\(index + 1). \(name)").tag(Optional(account.pinKey))
                }
            }
            .accessibilityIdentifier("settings-lock-screen-credit")
            if store.credits.isEmpty {
                NavigationLink("Manage credit accounts") { CreditsScreen() }
                    .frame(minHeight: 44)
            }
            Text("Add the Credits widget to your Lock Screen. Anyone who can see it may see the selected account name and balance.")
                .usageFont(.small)
                .foregroundStyle(appearance.colors.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .listRowBackground(appearance.colors.surface)
    }
}
