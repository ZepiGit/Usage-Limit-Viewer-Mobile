import Foundation
import SwiftUI
import UsageLimitsKit
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

struct BackupSettings: View {
    @Environment(\.usageAppearance) private var appearance
    @EnvironmentObject private var store: UsageStore
    @State private var password = ""
    @State private var confirmation = ""
    @State private var exporting = false
    @State private var importing = false
    @State private var busy = false
    @State private var document: BackupDocument?
    @State private var pending: BackupArchive?
    @State private var confirming = false
    @State private var message = ""
    @State private var showingMessage = false

    var body: some View {
        Section(header: LedgerHeader(String(localized: "Encrypted backup"))) {
            Text("For iOS only. Includes account details, settings, pins and custom layouts, not keys, tokens or history. Add widgets to the Home or Lock Screen yourself.")
                .usageFont(.small).foregroundStyle(appearance.colors.muted)
            SecureField("Backup password", text: $password)
                .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                .ledgerField()
                .accessibilityIdentifier("backup-password")
            SecureField("Confirm password for export", text: $confirmation)
                .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                .ledgerField()
            Text("Use 12 to 256 UTF-8 bytes. Keep the password safe. It cannot be recovered. To restore, enter it only once.")
                .usageFont(.small).foregroundStyle(appearance.colors.muted)
            if !confirmation.isEmpty && !password.utf8.elementsEqual(confirmation.utf8) {
                Text("Passwords do not match.")
                    .foregroundStyle(appearance.colors.negativeText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Export encrypted backup", action: export)
                .frame(minHeight: 44)
                .accessibilityIdentifier("backup-export")
                .disabled(!canProceed || !password.utf8.elementsEqual(confirmation.utf8))
            Button("Choose backup to restore") { importing = true }
                .frame(minHeight: 44)
                .accessibilityIdentifier("backup-import")
                .disabled(!canProceed)
            if busy { ProgressView().accessibilityLabel("Processing backup") }
        }
        .listRowBackground(appearance.colors.surface)
        .disabled(busy || store.isRestoringBackup || !store.settingsLoaded || store.container == nil)
        .fileExporter(isPresented: $exporting, document: document, contentType: .data,
                      defaultFilename: "UsageLimits-iOS.ulbackup") { result in
            document = nil
            switch result {
            case .success: report(String(localized: "Backup saved."))
            case .failure: report(String(localized: "Could not save this backup. Check the destination and try again."))
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): open(url)
            case .failure:
                clearPassword()
                report(String(localized: "Could not read this file. Choose an iOS backup you can access."))
            }
        }
        .alert("Restore this backup?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) { pending = nil }
            Button("Restore", role: .destructive, action: restore)
        } message: {
            if let pending {
                Text("Usage accounts: \(pending.usageCount). Credit accounts: \(pending.creditCount). Layouts: \(pending.layoutCount). Settings, including Lock Screen pins, and matching layouts will be replaced. Other accounts stay. Sign in again for added accounts.")
            }
        }
        .alert("Encrypted backup", isPresented: $showingMessage) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: message) }
        .onDisappear { clearPassword() }
    }

    private var canProceed: Bool { BackupArchive.validPassword(password) }

    private func clearPassword() {
        password = ""
        confirmation = ""
    }

    private func report(_ text: String) {
        message = text
        showingMessage = true
    }

    private func export() {
        let passphrase = password
        clearPassword()
        busy = true
        Task {
            defer { busy = false }
            do {
                document = BackupDocument(data: try await store.exportBackup(password: passphrase))
                exporting = true
            } catch {
                report(String(localized: "Could not create the backup. Check your accounts and layouts and try again."))
            }
        }
    }

    private func open(_ url: URL) {
        let passphrase = password
        clearPassword()
        busy = true
        Task {
            defer { busy = false }
            do {
                pending = try await Self.readBackup(url, password: passphrase)
                confirming = true
            } catch BackupError.authenticationFailed {
                report(String(localized: "Check the password. The backup may also be damaged."))
            } catch {
                report(String(localized: "Choose a complete, supported iOS backup. Nothing was changed."))
            }
        }
    }

    private nonisolated static func readBackup(_ url: URL, password: String) async throws -> BackupArchive {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        let limit = BackupArchive.maximumFileSize
        while let chunk = try handle.read(upToCount: min(65_536, limit + 1 - data.count)), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= limit else { throw BackupError.invalid }
        }
        return try BackupArchive.open(data, password: password)
    }

    private func restore() {
        guard let archive = pending else { return }
        pending = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                let leftOut = try await store.restoreBackup(archive)
                var text = String(localized: "Backup restored. Sign in again or re-enter the same keys for added accounts.")
                if leftOut > 0 {
                    text += " " + String(localized: "\(leftOut) accounts were not restored because another member of the same workspace is signed in here.")
                }
                report(text)
            } catch BackupError.restoreIncomplete {
                report(String(localized: "Restore was interrupted. Check accounts and layouts before trying again."))
            } catch {
                report(String(localized: "Could not restore the backup. Check available storage and try again."))
            }
        }
    }
}

private struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, data.count <= BackupArchive.maximumFileSize else {
            throw BackupError.invalid
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
