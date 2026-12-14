import Foundation

/// A pending announcement, not a preference: restoring a backup must not replay it.
/// The marker is local to this app-group container and is intentionally excluded from backups.
public struct WhatsNew: Sendable {
    public let version: String
    private let build: Int
    private let marker: URL

    /// Run before even a background launch can create the install marker. Only a fresh
    /// install takes its baseline here; an update stays pending until it appears on screen.
    public init?(container: UsageLimitsContainer, version: String, build: Int) throws {
        self.version = version
        self.build = build
        let directory = container.containerDirectory
        marker = directory.appendingPathComponent("whats-new-build.json")
        do {
            let previous = try JSONDecoder().decode(Int.self, from: Data(contentsOf: marker))
            guard build > previous else { return nil }
        } catch {
            let fileManager = FileManager.default
            let installed = directory.appendingPathComponent(UsageLimitsContainer.installMarkerName)
            let legacyAccounts = directory.appendingPathComponent(AccountRepository.fileName)
            let legacySettings = directory.appendingPathComponent("settings.json")
            guard fileManager.fileExists(atPath: installed.path)
                || fileManager.fileExists(atPath: legacyAccounts.path)
                || fileManager.fileExists(atPath: legacySettings.path) else {
                try write(build)
                return nil
            }
        }
    }

    public func recordBuild() throws {
        let previous = (try? JSONDecoder().decode(Int.self, from: Data(contentsOf: marker))) ?? 0
        try write(max(previous, build))
    }

    private func write(_ build: Int) throws {
        try JSONEncoder().encode(build).write(to: marker, options: [.atomic])
    }
}
