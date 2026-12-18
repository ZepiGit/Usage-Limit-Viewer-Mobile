import Foundation
import SwiftUI
import UsageLimitsKit

struct AlertPolicySettings: View {
    @EnvironmentObject private var store: UsageStore
    @Environment(\.usageAppearance) private var appearance
    private var colors: UsagePalette { appearance.colors }
    private var policy: Binding<AlertPolicy> { $store.settings.notifications.alertPolicy }

    var body: some View {
        Section {
            Toggle("Low prepaid balance", isOn: policy.notifyOnLowCredit)
                .accessibilityIdentifier("settings-low-prepaid-balance")
            Text("Warn once when a balance falls below its threshold. You can change the threshold in the credit account.")
                .usageFont(.small).foregroundStyle(colors.muted)
        }
        .listRowBackground(colors.surface)

        Section {
            Toggle("Quiet hours", isOn: policy.quietHoursEnabled)
                .accessibilityIdentifier("settings-quiet-hours")
            Text("Quiet hours use local time and can run overnight. Usage and balance threshold alerts are skipped, not sent later.")
                .usageFont(.small).foregroundStyle(colors.muted)
                .fixedSize(horizontal: false, vertical: true)
            if policy.wrappedValue.quietHoursEnabled {
                DatePicker("Quiet hours start", selection: clock(policy.quietStartMinute), displayedComponents: .hourAndMinute)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("settings-quiet-start")
                DatePicker("Quiet hours end", selection: clock(policy.quietEndMinute), displayedComponents: .hourAndMinute)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("settings-quiet-end")
                if policy.wrappedValue.quietStartMinute == policy.wrappedValue.quietEndMinute {
                    Text("The times match. Choose a different end time to pause alerts.")
                        .usageFont(.small).foregroundStyle(colors.muted)
                }
            }
        }
        .environment(\.timeZone, .gmt)
        .listRowBackground(colors.surface)

        Section {
            NavigationLink("Provider rules") { providerRules }
                .accessibilityIdentifier("settings-provider-rules")
            Text("Account rules override provider rules. Quiet hours and the alert types you selected still apply.")
                .usageFont(.small).foregroundStyle(colors.muted)
        }
        .listRowBackground(colors.surface)

        if !store.accounts.isEmpty {
            Section(header: LedgerHeader(String(localized: "Usage accounts"))) {
                ForEach(store.accounts, id: \.account.id) { usage in
                    let account = usage.account
                    rule(String(localized: "\(account.provider.displayName) · \(account.label)"),
                         id: account.id, in: policy.accountOverrides, inherited: String(localized: "Use provider rule"))
                    if !store.notificationsEnabled(accountID: account.id) {
                        Text("Muted in account details. Unmute there to apply this rule.")
                            .usageFont(.small).foregroundStyle(colors.muted)
                    }
                }
            }
            .listRowBackground(colors.surface)
        }
        if !store.credits.isEmpty {
            Section(header: LedgerHeader(String(localized: "Credit accounts"))) {
                ForEach(store.credits) { entry in
                    rule(String(localized: "\(entry.account.provider.displayName) · \(entry.account.label)"),
                         id: "credit:\(entry.id)", in: policy.accountOverrides, inherited: String(localized: "Use provider rule"))
                }
            }
            .listRowBackground(colors.surface)
        }
    }

    private var providerRules: some View {
        Form {
            Section(header: LedgerHeader(String(localized: "Usage providers"))) {
                ForEach(ProviderID.allCases, id: \.self) { provider in
                    rule(provider.displayName, id: provider.rawValue, in: policy.providerOverrides, inherited: String(localized: "Default"))
                }
            }
            .listRowBackground(colors.surface)
            Section(header: LedgerHeader(String(localized: "Credit providers"))) {
                ForEach(CreditProviderID.allCases, id: \.self) { provider in
                    rule(provider.displayName, id: "credit:\(provider.rawValue)", in: policy.providerOverrides, inherited: String(localized: "Default"))
                }
            }
            .listRowBackground(colors.surface)
        }
        .readableWidth()
        .usageFont(.body)
        .foregroundStyle(colors.ink)
        .ledgerList()
        .navigationTitle("Provider rules")
        .navigationBarTitleDisplayMode(.inline)
        .marketingDemoLabel()
    }

    private func rule(_ label: String, id: String, in rules: Binding<[String: Bool]>, inherited: String) -> some View {
        let selection = Binding<Bool?>(get: { rules.wrappedValue[id] }, set: { rules.wrappedValue[id] = $0 })
        return VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: label).accessibilityHidden(true)
            Picker(label, selection: selection) {
                Text(verbatim: inherited).tag(Bool?.none)
                Text("Allow alerts").tag(Bool?.some(true))
                Text("Block alerts").tag(Bool?.some(false))
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .accessibilityLabel(Text(verbatim: label))
            .frame(minHeight: 44)
        }
    }

    // A fixed zone and reference day keep a recurring wall time editable even on DST transition days.
    private func clock(_ minutes: Binding<Int>) -> Binding<Date> {
        Binding(
            get: { Date(timeIntervalSinceReferenceDate: TimeInterval(minutes.wrappedValue * 60)) },
            set: { date in
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = .gmt
                minutes.wrappedValue = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
            })
    }
}
