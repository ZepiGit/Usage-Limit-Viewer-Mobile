import Foundation

/// What the user chose, kept across launches.
///
/// In the shared container rather than `UserDefaults` for one reason that matters: a background
/// task and the widget's extension are separate processes, and the sync interval and the
/// staleness threshold derived from it have to mean the same thing in all three. A suite-scoped
/// `UserDefaults` would work too; a file keeps one storage story with the account cache beside
/// it rather than two.
///
/// Nothing here is a secret, so unlike the credential store this needs no protection class of
/// its own beyond the container's.
public actor SettingsStore {

    private let fileURL: URL
    private var current: AppSettings?
    /// Set while `current` holds a change of `update` that the file does not have.
    private var isUnsaved = false

    /// No I/O here, for the reason given on `AccountRepository.init`: this is constructed on the
    /// launch path, and an actor initialiser runs inline on the thread that built it.
    public init(directory: URL, fileName: String = "settings.json") {
        self.fileURL = directory.appendingPathComponent(fileName)
    }

    /// The stored settings, or the defaults while the file cannot be read.
    public func settings() -> AppSettings {
        (try? checkedSettings()) ?? AppSettings()
    }

    /// The stored settings. Throws `AccountStoreError.unreadable` while the file is there and cannot
    /// be opened, as before the first unlock; a later call reads again.
    public func checkedSettings() throws -> AppSettings {
        if let current { return current }
        let loaded = try Self.load(from: fileURL)
        current = loaded
        return loaded
    }

    /// Saves, and reports what was actually stored.
    ///
    /// The interval is normalised to the supported minimum, so the returned value may differ
    /// from the input. The settings screen uses the returned value.
    ///
    /// Throws while the stored file cannot be opened: replacing it would lose choices nobody has seen.
    @discardableResult
    public func save(_ settings: AppSettings) throws -> AppSettings {
        _ = try checkedSettings()
        // Copy-based normalization preserves every preference, including fields added later.
        let normalised = settings.normalised()

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(normalised).write(to: fileURL, options: ContainerFile.writingOptions)

        current = normalised
        isUnsaved = false
        return normalised
    }

    /// Changes the settings in use in one step, also when the file cannot be written, then saves.
    ///
    /// For what belongs to an account that is gone or was merged, so its pin no longer counts
    /// against the limit. Removal stays successful when this write fails; a stale pin on disk is
    /// harmless, because it names an instance that no longer exists. Throws the write error
    /// afterwards; the next call writes again, even if it changes nothing more.
    func update(_ change: @Sendable (inout AppSettings) -> Void) throws {
        let before = try checkedSettings()
        var changed = before
        change(&changed)
        guard changed != before || isUnsaved else { return }
        current = changed.normalised()
        isUnsaved = true
        try save(changed)
    }

    private static func load(from url: URL) throws -> AppSettings {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            if FileManager.default.fileExists(atPath: url.path) { throw AccountStoreError.unreadable }
            return AppSettings()
        }
        // Content that does not decode never will. These are preferences, so the user sets them
        // again rather than being unable to save any.
        guard let stored = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        // Normalised again, for the same reason as `save`.
        return stored.normalised()
    }
}
