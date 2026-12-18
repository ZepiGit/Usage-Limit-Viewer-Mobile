import SwiftUI
import UsageLimitsKit

struct SyncStatusSettings: View {
    @EnvironmentObject private var store: UsageStore
    @Environment(\.usageAppearance) private var appearance

    var body: some View {
        if !store.accounts.isEmpty || !store.credits.isEmpty {
            Section(header: LedgerHeader(String(localized: "Refresh by account"))) {
                ForEach(store.accounts, id: \.account.id) { usage in
                    row(provider: usage.account.provider.displayName,
                        label: usage.account.maskedEmail ?? usage.account.label,
                        status: SyncStatus(usage: usage, store: store))
                }
                ForEach(store.credits) { entry in
                    row(provider: entry.account.provider.displayName, label: entry.account.label,
                        status: SyncStatus(credit: entry, store: store))
                }
                Text("Estimates use the last attempt and your refresh interval. iOS decides when background refreshes run.")
                    .usageFont(.small).foregroundStyle(appearance.colors.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .listRowBackground(appearance.colors.surface)
        }
    }

    private func row(provider: String, label: String, status: SyncStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: provider == label ? provider : String(localized: "\(provider) · \(label)"))
                .usageFont(.bodyStrong).foregroundStyle(appearance.colors.ink)
                .fixedSize(horizontal: false, vertical: true)
            status
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }
}

struct CreditSyncStatus: View {
    @EnvironmentObject private var store: UsageStore
    let entry: CreditEntry

    var body: some View { SyncStatus(credit: entry, store: store) }
}

struct SyncStatus: View {
    @Environment(\.usageAppearance) private var appearance
    let text: String
    let paused: Bool

    init(usage: AccountUsage, store: UsageStore) {
        self.init(success: usage.measurementAt, attempt: usage.snapshot?.lastAttemptAt,
            notBefore: usage.automaticSyncNotBefore, status: usage.snapshot?.status, store: store)
    }

    init(credit: CreditEntry, store: UsageStore) {
        self.init(success: credit.lastSuccessfulSync, attempt: credit.lastAttemptAt,
            notBefore: credit.automaticSyncNotBefore, status: credit.snapshot?.status == .failed ? .failed : nil, store: store)
    }

    private init(success: Date?, attempt: Date?, notBefore: TimeInterval?, status: SnapshotStatus?, store: UsageStore) {
        let now = store.now
        let calendar = store.presentationCalendar
        let estimate = RefreshEstimate(lastAttemptAt: attempt, intervalMinutes: store.settings.syncIntervalMinutes,
            notBefore: notBefore, now: now)
        func stamp(_ time: Date?) -> String {
            guard let time else { return String(localized: "Never") }
            return Countdown.absolute(time, now: now, calendar: calendar)
        }
        let updated = stamp(success)
        let tried = attempt == success ? updated : stamp(attempt)
        let attemptLine: String
        switch status {
        case .failed: attemptLine = String(localized: "Last attempt: \(tried) (failed)")
        case .partial: attemptLine = String(localized: "Last attempt: \(tried) (partial)")
        case .ok, nil: attemptLine = String(localized: "Last attempt: \(tried)")
        }
        let next: String
        if let date = estimate.nextAt {
            next = String(localized: "Next refresh: around \(stamp(date))")
        } else {
            next = attempt == nil ? String(localized: "Next refresh: time unknown") : String(localized: "Next refresh: due")
        }
        paused = estimate.cooldownUntil != nil
        let pause = estimate.cooldownUntil.map { String(localized: "Rate limit: automatic refresh paused until \(stamp($0))") }
        text = String(localized: "Last successful update: \(updated)") + "\n" + attemptLine + "\n" + next
            + (pause.map { "\n" + $0 } ?? "")
    }

    var body: some View {
        Text(verbatim: text)
            .usageFont(.small)
            .foregroundStyle(appearance.colors.muted)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// A stored rate-limit failure survives its deadline, including any trailing window warnings.
private func previousRateLimit(_ message: String, paused: Bool) -> String? {
    guard !paused, case .rateLimited(let trailing)? = StoredMessage.classify(message) else { return nil }
    let previous = String(localized: "The provider limited the last request.")
    return trailing.map { String(localized: "\(previous) · \(DisplayText.stored($0))") } ?? previous
}

func creditStatusMessage(_ entry: CreditEntry, now: Date) -> String? {
    guard let message = entry.snapshot?.error else { return nil }
    let paused = RefreshEstimate.activeCooldown(until: entry.automaticSyncNotBefore, now: now) != nil
    return previousRateLimit(message, paused: paused) ?? signInMessage(entry.account.provider, message)
}

func usageStatusMessage(_ account: GlanceAccount, paused: Bool) -> String? {
    guard let message = account.statusMessage else { return nil }
    let provider = account.providerID.flatMap(ProviderID.init(rawValue:))
    return usageStatusMessage(message, provider: provider, paused: paused)
}

func usageStatusMessage(_ message: String, provider: ProviderID?, paused: Bool) -> String {
    previousRateLimit(message, paused: paused) ?? signInMessage(provider, message)
}
