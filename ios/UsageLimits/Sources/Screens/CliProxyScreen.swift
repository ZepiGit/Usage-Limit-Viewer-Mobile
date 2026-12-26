import SwiftUI
import UIKit
import UsageLimitsKit

/// Connects one CLIProxyAPI server and shows what the app reads through it.
///
/// The management key exists here only as the text of the field: it is handed over once and
/// cleared before the request starts, and again when the page goes away. An address that cannot be
/// used keeps it, because nothing is sent then.
struct CliProxyScreen: View {
    @Environment(\.usageAppearance) private var appearance
    private var colors: UsagePalette { appearance.colors }
    @EnvironmentObject private var store: UsageStore

    @State private var address = ""
    @State private var key = ""
    @State private var isEditing = false
    @State private var isConfirmingRemove = false
    @State private var failure: String?
    /// Something to know that is no failure.
    @State private var notice: String?
    /// False in a tab that is not selected and under an account opened from a notification, for
    /// which the page itself need not disappear.
    @Environment(\.claudeAnimationVisible) private var isInFront
    @State private var visibility = Visibility()

    /// A reference, because an action reads it after the page is gone.
    private final class Visibility { var isShown = false }

    private var isWorking: Bool { store.isCliProxyBusy }

    var body: some View {
        Form {
            if let state = store.cliProxyState {
                if let current = state.address {
                    server(current, state)
                    if isEditing { credentials(isChange: true) }
                    accounts(state)
                    removal
                } else {
                    introduction
                    credentials(isChange: false)
                }
            } else {
                ProgressView().accessibilityLabel("Loading CLIProxyAPI settings")
                    .listRowBackground(colors.surface)
            }
        }
        .accessibilityIdentifier("settings-detail-form")
        .scrollDismissesKeyboard(.interactively)
        .readableWidth()
        .usageFont(.body)
        .foregroundStyle(colors.ink)
        .ledgerList()
        .navigationTitle("CLIProxyAPI")
        .navigationBarTitleDisplayMode(.inline)
        .marketingDemoLabel()
        .task {
            await store.reloadCliProxy()
            offerFieldsIfKeyIsLost()
        }
        .onChange(of: store.cliProxyState?.keyUnavailable) { _ in offerFieldsIfKeyIsLost() }
        .onAppear { visibility.isShown = isInFront }
        .onChange(of: isInFront) { visibility.isShown = $0 }
        .onDisappear {
            visibility.isShown = false
            key = ""
        }
        .confirmationDialog(
            "Remove this server?", isPresented: $isConfirmingRemove, titleVisibility: .visible
        ) {
            Button("Remove server", role: .destructive, action: remove)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes the key and all accounts that came from the server from this device. Nothing changes on the server.")
        }
    }

    // MARK: - Sections

    private var introduction: some View {
        Section {
            Text("Shows the limits of the Claude, Codex, Grok and Antigravity accounts on your CLIProxyAPI server. The management key gives full control of the server. It is stored only in the keychain on this device and sent only to this server.")
                .usageFont(.small).foregroundStyle(colors.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .listRowBackground(colors.surface)
    }

    private func credentials(isChange: Bool) -> some View {
        Section(header: LedgerHeader(isChange ? String(localized: "Change address or key") : String(localized: "Server"))) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Server address").usageFont(.small).foregroundStyle(colors.muted).accessibilityHidden(true)
                TextField("Server address", text: $address)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .ledgerField()
                    .accessibilityIdentifier("cliproxy-address")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Management key").usageFont(.small).foregroundStyle(colors.muted).accessibilityHidden(true)
                SecureField("Management key", text: $key)
                    // iOS offers saved passwords for a secure field of any other type.
                    .textContentType(.oneTimeCode)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                    .ledgerField()
                    .accessibilityIdentifier("cliproxy-key")
            }
            if isChange {
                Text("A new address always needs the key.")
                    .usageFont(.small).foregroundStyle(colors.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Connect", action: connect)
                .frame(minHeight: 44)
                .disabled(isWorking)
                .accessibilityIdentifier("cliproxy-connect")
            progress
        }
        .listRowBackground(colors.surface)
    }

    private func server(_ current: String, _ state: CliProxyState) -> some View {
        Section(header: LedgerHeader(String(localized: "Server"))) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: current)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("cliproxy-server")
                Text(verbatim: state.keyUnavailable ? lostKeyText : outcomeText(state.outcome))
                    .usageFont(.small)
                    .foregroundStyle(
                        state.keyUnavailable || state.outcome?.message != nil ? colors.negativeText : colors.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("cliproxy-outcome")
                if state.held, state.outcome == .keyRejected {
                    Text("Nothing is sent until you enter the key again or test the connection.")
                        .usageFont(.small).foregroundStyle(colors.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let checkedAt = state.checkedAt {
                    Text("Last check: \(Countdown.absolute(checkedAt, now: store.now, calendar: store.presentationCalendar))")
                        .usageFont(.small).foregroundStyle(colors.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // While the fields are open, the progress is shown beside their button.
            if !isEditing { progress }
            Button("Test connection", action: test)
                .frame(minHeight: 44)
                // It tests the stored server, not what is being typed; Connect is the test of that.
                .disabled(isWorking || isEditing)
                .accessibilityIdentifier("cliproxy-test")
            Button(isEditing ? String(localized: "Keep the current server") : String(localized: "Change address or key")) {
                key = ""
                clearResult()
                address = current
                isEditing.toggle()
            }
            .frame(minHeight: 44)
            .disabled(isWorking)
            .accessibilityIdentifier("cliproxy-change")
        }
        .listRowBackground(colors.surface)
    }

    @ViewBuilder
    private func accounts(_ state: CliProxyState) -> some View {
        let listed = state.accounts.filter { $0.status != .removed }
        let removed = state.accounts.filter { $0.status == .removed }
        Section(header: LedgerHeader(String(localized: "Accounts on the server"))) {
            if listed.isEmpty {
                Text("No supported accounts").foregroundStyle(colors.muted)
            }
            ForEach(listed) { entry in
                accountText(entry).accessibilityElement(children: .combine)
            }
            if !state.unsupported.isEmpty {
                Text("Not supported: \(unsupportedText(state.unsupported))")
                    .usageFont(.small).foregroundStyle(colors.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("cliproxy-unsupported")
            }
        }
        .listRowBackground(colors.surface)
        if !removed.isEmpty {
            Section(header: LedgerHeader(String(localized: "Removed accounts"))) {
                ForEach(removed) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        accountText(entry).accessibilityElement(children: .combine)
                        Button("Restore") { restore(entry) }
                            .buttonStyle(TextActionStyle())
                            .disabled(isWorking)
                            .accessibilityLabel("Restore \(entry.name)")
                            .accessibilityIdentifier("cliproxy-restore-\(entry.id)")
                    }
                }
            }
            .listRowBackground(colors.surface)
        }
    }

    private var removal: some View {
        Section {
            Button("Remove server", role: .destructive) { isConfirmingRemove = true }
                .frame(minHeight: 44)
                .disabled(isWorking)
                .accessibilityIdentifier("cliproxy-remove")
        }
        .listRowBackground(colors.surface)
    }

    @ViewBuilder
    private var progress: some View {
        if isWorking {
            HStack(spacing: 8) {
                ActivityMark(still: .dots)
                Text("Working…").foregroundStyle(colors.muted)
            }
            // Stopping a removal halfway would leave accounts without their server.
            if !store.isCliProxyRemoving {
                Button("Cancel") { store.cancelCliProxyAction() }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("cliproxy-cancel")
            }
        } else if let failure {
            NoticeLine(message: failure, dot: colors.negative)
                .accessibilityIdentifier("cliproxy-failure")
        } else if let notice {
            NoticeLine(message: notice)
                .accessibilityIdentifier("cliproxy-notice")
        }
    }

    private func accountText(_ entry: CliProxyAccountEntry) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: entry.name).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: statusText(entry.status))
                .usageFont(.small).foregroundStyle(colors.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Words

    private func statusText(_ status: CliProxyAccountEntry.Status) -> String {
        switch status {
        case .synced: return String(localized: "Synced")
        case .needsSignIn: return String(localized: "Sign in to this account again in CLIProxyAPI.")
        case .direct: return String(localized: "Already connected in the app")
        case .hidden: return String(localized: "Disabled or no longer on the server")
        case .removed: return String(localized: "Removed in the app")
        }
    }

    private var lostKeyText: String { String(localized: "The stored key could not be read. Enter it again.") }

    private func outcomeText(_ outcome: CliProxyOutcome?) -> String {
        guard let outcome else { return String(localized: "Not checked yet") }
        guard let message = outcome.message else { return String(localized: "Connected") }
        let text = DisplayText.cliProxy(message)
        return outcome == .banned
            ? text + " " + String(localized: "Wait about 30 minutes, then test the connection.") : text
    }

    private func addressText(_ error: CliProxyAddressError) -> String {
        switch error {
        case .empty: return String(localized: "Enter the address of the server.")
        case .invalid: return String(localized: "This address is not valid. Example: https://proxy.example.com")
        case .insecure: return String(localized: "The address must use https. The app does not send the key over http.")
        case .credentials: return String(localized: "Remove the user name and password from the address.")
        }
    }

    private func unsupportedText(_ types: [CliProxyUnsupportedType]) -> String {
        types.map { $0.count > 1 ? "\($0.type) × \($0.count)" : $0.type }.joined(separator: ", ")
    }

    // MARK: - Actions

    private func clearResult() {
        failure = nil
        notice = nil
    }

    /// Shows a failure and speaks it, because VoiceOver stays on the button.
    private func report(_ text: String) {
        failure = text
        announce(text)
    }

    /// Silent after the page was left: the action goes on, but its result says nothing about the
    /// screen the user is on by then.
    private func announce(_ text: String) {
        guard visibility.isShown else { return }
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    private func offerFieldsIfKeyIsLost() {
        guard let state = store.cliProxyState, state.keyUnavailable, let current = state.address, !isEditing else { return }
        address = current
        isEditing = true
    }

    private func connect() {
        clearResult()
        // Checked here first, so that a mistyped address does not cost the user the key.
        if case .failure(let error) = CliProxyAddress.parse(address) {
            report(addressText(error))
            return
        }
        let entered = key
        key = ""
        Task {
            do {
                switch try await store.connectCliProxy(address: address, key: entered) {
                case .invalidAddress(let error):
                    report(addressText(error))
                case .keyMissing:
                    report(String(localized: "Enter the management key."))
                case .keyInvalid:
                    report(String(localized: "The key contains characters that are not allowed. Copy it again."))
                case .storageFailed:
                    report(String(localized: "The server accepted the key, but this device could not save it. Nothing was changed."))
                case .answered(let outcome) where outcome == .complete || outcome == .incomplete:
                    isEditing = false
                    announce(outcomeText(outcome))
                case .answered(let outcome):
                    report(outcomeText(outcome))
                }
            } catch is CancellationError {
                // The user stopped it; the page shows what is stored.
            } catch let error as CliProxyAccountsNotStored {
                // The server is connected all the same.
                isEditing = false
                report(DisplayText.stored(error.localizedDescription))
            } catch {
                report(String(localized: "The check could not be finished. Try again."))
            }
        }
    }

    private func test() {
        clearResult()
        Task {
            do {
                guard let outcome = try await store.testCliProxy() else {
                    // The section already says so where the key is lost for good.
                    if store.cliProxyState?.keyUnavailable == true { announce(lostKeyText) } else { report(lostKeyText) }
                    return
                }
                // The section shows the stored outcome. A rejected key or a ban stays stored when
                // a later test ends differently, so that answer is shown beside it.
                if outcome == store.cliProxyState?.outcome {
                    announce(outcomeText(outcome))
                } else {
                    report(outcomeText(outcome))
                }
            } catch is CancellationError {
            } catch let error as CliProxyAccountsNotStored {
                report(DisplayText.stored(error.localizedDescription))
            } catch {
                report(String(localized: "The check could not be finished. Try again."))
            }
        }
    }

    private func restore(_ entry: CliProxyAccountEntry) {
        clearResult()
        let before = store.cliProxyState
        Task {
            do {
                try await store.restoreCliProxyAccount(id: entry.id)
            } catch is CancellationError {
                // The record can be gone already, so the check below still applies.
            } catch let error as CliProxyAccountsNotStored {
                report(DisplayText.stored(error.localizedDescription))
                return
            } catch {
                report(String(localized: "The account could not be restored. Try again."))
                return
            }
            if let before, let after = store.cliProxyState, after.awaitsReturn(of: entry, since: before) {
                let text = String(localized: "The account comes back with the next successful sync.")
                notice = text
                announce(text)
            }
        }
    }

    private func remove() {
        key = ""
        clearResult()
        isEditing = false
        Task {
            do {
                try await store.removeCliProxyServer()
                address = ""
            } catch is CancellationError {
            } catch {
                report(String(localized: "The server could not be removed completely. Try again."))
            }
        }
    }
}
