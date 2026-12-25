import Foundation

/// Everything the app remembers about the configured server, without the management key.
struct CliProxyServerState: Codable, Sendable {
    struct Identity: Codable, Sendable {
        let credentialID: String
        let identity: CliProxyRememberedIdentity
    }

    struct Unsupported: Codable, Sendable {
        let type: String
        let count: Int
    }

    /// `CliProxyAddress.base`.
    var address: String
    /// New with every saved address or key. A pass writes nothing once it has changed.
    var generation: String
    var outcome: CliProxyOutcome?
    var checkedAt: Date?
    var removed: [CliProxyRemoval] = []
    /// A list and not a dictionary, whose keys would equate two spellings of one id.
    var identities: [Identity] = []

    // What the last readable list said. Rows are named by their local id.
    var directRowIDs: [String] = []
    var needsSignInRowIDs: [String] = []
    var unsupported: [Unsupported] = []
}

/// The file behind the server state, which only the app itself opens.
///
/// Not in the app settings and not in the shared container: it names credential files, and
/// neither a widget nor a backup may carry them.
actor CliProxyStateStore {
    static let fileName = "cliproxy.json"

    nonisolated let fileURL: URL
    private let directory: URL
    private let now: @Sendable () -> Date
    private var isLoaded = false
    private var current: CliProxyServerState?

    init(directory: URL, now: @Sendable @escaping () -> Date) {
        self.directory = directory
        fileURL = directory.appendingPathComponent(Self.fileName)
        self.now = now
    }

    /// Nil when no server is configured. Throws when that cannot be told; a later call reads again.
    func document() throws -> CliProxyServerState? {
        if isLoaded { return current }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            if FileManager.default.fileExists(atPath: fileURL.path) { throw AccountStoreError.unreadable }
            isLoaded = true
            return nil
        }
        guard let stored = try? JSONDecoder().decode(CliProxyServerState.self, from: data) else {
            throw AccountStoreError.corrupt
        }
        current = stored
        isLoaded = true
        return stored
    }

    /// Stores `state`, or forgets everything for nil. The old state stays when that fails.
    func replace(with state: CliProxyServerState?) throws {
        if let state {
            try write(state)
        } else if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
        current = state
        isLoaded = true
    }

    /// Changes the state of `generation` in one step. False when another server or key is
    /// configured by now, or none.
    @discardableResult
    func update(
        generation: String, _ change: @Sendable (inout CliProxyServerState) -> Void
    ) throws -> Bool {
        guard var state = try document(), state.generation == generation else { return false }
        change(&state)
        try write(state)
        current = state
        return true
    }

    // MARK: The gate

    func maySend(generation: String, trigger: CliProxyGate.Trigger) -> Bool {
        guard let state = try? document(), state.generation == generation else { return false }
        guard let checkedAt = state.checkedAt else { return true }
        return CliProxyGate.maySend(last: state.outcome, at: checkedAt, now: now(), trigger: trigger)
    }

    /// Applies the recording rule. An outcome of another generation is dropped.
    func record(_ outcome: CliProxyOutcome, generation: String) {
        guard var state = try? document(), state.generation == generation else { return }
        let time = now()
        if let checkedAt = state.checkedAt,
           !CliProxyGate.replaces(state.outcome, at: checkedAt, now: time, with: outcome) { return }
        state.outcome = outcome
        state.checkedAt = time
        // Counts even when the file cannot be written: a rejected key must not be sent again.
        current = state
        try? write(state)
    }

    private func write(_ state: CliProxyServerState) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if canImport(Darwin)
        // On the folder, because every atomic write makes a new file without the mark.
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        #endif
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(state).write(to: fileURL, options: ContainerFile.writingOptions)
    }
}

/// One change at a time to the server state, to synced accounts and to what a sign-in replaces.
/// Held only over storage, never over a request.
struct CliProxyChanges: Sendable {
    private let slot = CliProxySlots(1)

    /// Waits also in a cancelled task: a reading that has arrived is still stored.
    func acquire() async {
        let slot = self.slot
        _ = try? await Task { try await slot.acquire() }.value
    }

    func release() {
        slot.release()
    }
}
