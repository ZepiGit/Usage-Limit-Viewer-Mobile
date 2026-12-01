import Foundation

/// What has already been said, and what each account was last known to be doing.
///
/// The evaluator is edge-triggered: it decides that an account has *become* low, not that it
/// *is* low. That only works if two things outlive the process — the per-account state the
/// evaluator carries, and the set of edge keys already delivered. Without the second, a crash
/// between deciding and notifying, or two syncs racing, repeats an alert; without the first,
/// every launch looks like a fresh dip and every threshold fires again.
///
/// A key is claimed BEFORE the notification is posted, never after. A file write cannot commit
/// atomically with a notification being scheduled, so one of the two orders has to lose: losing
/// an alert to a crash in that window is a single missed message, where the other order repeats
/// an alert on every sync until the write lands — which is what makes people turn notifications
/// off altogether.
public actor NotificationLedger {

    /// How long a delivered key is remembered.
    ///
    /// Long enough that no real episode can outlive its own key — a monthly window's exhaustion
    /// must not be re-announced because the record aged out mid-month — and bounded so the file
    /// cannot grow without limit on an install that runs for years.
    public static let retention: TimeInterval = 90 * 24 * 60 * 60

    /// One delivered edge. The account id is stored beside the timestamp rather than parsed
    /// back out of the key: keys are built by joining fields with `|`, and an account id is a
    /// provider-supplied string, so recovering the id by matching a prefix is a decision about
    /// somebody else's identifier format. Recording the id is one field and cannot be wrong.
    struct Delivery: Codable, Sendable {
        let accountId: String
        let at: Date
    }

    /// A standing finding as it was last posted, kept so the next sync can tell whether it
    /// changed. The account id is stored for `forget(accountID:)`, as on `Delivery`.
    struct Standing: Codable, Sendable, Equatable {
        let accountId: String
        let line: String
    }

    /// Everything the ledger remembers. Internal rather than private so the evaluator tests can
    /// run `advance` on a value of it: the ledger's own rule, without the file.
    struct Stored: Codable, Sendable {
        var states: [NotificationEvaluator.AccountState]
        var delivered: [String: Delivery]
        /// The standing findings the system accepted and still true at the last evaluation, by
        /// `Event.key`.
        var standing: [String: Standing]

        init(
            states: [NotificationEvaluator.AccountState] = [],
            delivered: [String: Delivery] = [:],
            standing: [String: Standing] = [:]
        ) {
            self.states = states
            self.delivered = delivered
            self.standing = standing
        }

        private enum CodingKeys: String, CodingKey {
            case states, delivered, standing
        }

        /// Lenient on `standing`: a ledger written before it existed must keep its states and
        /// delivered keys, or every threshold would be announced again after the upgrade.
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            states = try c.decode([NotificationEvaluator.AccountState].self, forKey: .states)
            delivered = try c.decode([String: Delivery].self, forKey: .delivered)
            standing = try c.decodeIfPresent([String: Standing].self, forKey: .standing) ?? [:]
        }
    }

    private let fileURL: URL
    private let now: @Sendable () -> Date
    private var loaded: Stored?
    /// The standing findings the last evaluation handed out and no confirmation has recorded yet,
    /// key to account id. Only these can be confirmed, and `forget(accountID:)` drops an
    /// account's, so a post that returns after its account was removed records nothing.
    private var awaitingConfirmation: [String: String] = [:]
    private var stored: Stored {
        get {
            if let loaded { return loaded }
            let value = Self.load(from: fileURL)
            // A read that populates the cache: `stored` is only reached from this actor, so the
            // mutation cannot race.
            loaded = value
            return value
        }
        set { loaded = newValue }
    }

    /// No I/O here, for the reason given on `AccountRepository.init`: this is constructed on the
    /// launch path, and an actor initialiser runs inline on the thread that built it.
    ///
    /// `now` is read inside `evaluateAndClaim`, never by its caller; see there for why.
    public init(
        directory: URL,
        fileName: String = "notifications.json",
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileURL = directory.appendingPathComponent(fileName)
        self.now = now
    }

    // MARK: - Evaluator state

    public func states() -> [String: NotificationEvaluator.AccountState] {
        Dictionary(uniqueKeysWithValues: stored.states.map { ($0.accountId, $0) })
    }

    public func save(states: [NotificationEvaluator.AccountState]) throws {
        stored.states = states
        try persist()
    }

    // MARK: - Delivered keys

    /// Claims the events not yet delivered, and returns exactly those.
    ///
    /// One call rather than a check followed by a record, because the gap between them is where
    /// a duplicate is born. Claiming is idempotent: a key already present keeps its original
    /// timestamp, so re-claiming cannot extend its retention and quietly keep an ancient episode
    /// alive.
    ///
    /// The events themselves come back, not the keys, because the caller is about to post them:
    /// handing back keys would make it re-associate each one with its line.
    public func claim(
        _ events: [NotificationEvaluator.Event],
        at time: Date
    ) throws -> [NotificationEvaluator.Event] {
        var newlyClaimed: [NotificationEvaluator.Event] = []
        for event in events where stored.delivered[event.key] == nil {
            stored.delivered[event.key] = Delivery(accountId: event.accountId, at: time)
            newlyClaimed.append(event)
        }
        prune(before: time.addingTimeInterval(-Self.retention))

        // Persisted even when nothing was claimed, because pruning may still have changed the
        // file — and if it did not, an atomic rewrite of a few hundred bytes costs nothing worth
        // branching on.
        try persist()
        return newlyClaimed
    }

    /// One evaluation: state advanced, keys claimed, and both written — or none of it.
    ///
    /// `save(states:)` followed by `claim(_:at:)` was two writes with the cache updated before
    /// each. When the first write failed, the cached state had already advanced
    /// `lastProcessedFetchedAt`, so the retry read the same snapshot as a replay and skipped
    /// its quota edges: the transition was consumed and its notification never returned, with
    /// no crash and nothing posted. Here the cache changes only after the file is safely on
    /// disk, so a failed commit leaves the transition retryable. And because the whole step
    /// runs on this actor without suspending, no other evaluation can interleave between the
    /// state read and the write.
    ///
    /// The evaluation time is read here, inside that same step, not handed in. A caller that
    /// read the clock before awaiting the actor could arrive after a newer snapshot had been
    /// recorded, with a time earlier than that snapshot's stamp: the replay guard then took
    /// the stamp for one written while the clock ran ahead, ignored it, and evaluated the
    /// older snapshot, announcing a dip the newer reading had already ended. Read here, the
    /// time is never earlier than any stamp this ledger has recorded from the same clock.
    ///
    /// What comes back is all a caller posts: the claimed events with something to say, then
    /// the standing findings that `advance` lets through. Those count as shown only once the
    /// caller hands the accepted ones to `confirm(_:)`.
    ///
    /// A cancelled caller claims nothing. Checked here, in the same isolated step as the claim,
    /// because every wait before it (the account read, the settings read, the hop to this actor)
    /// is a moment a background refresh can be told to stop.
    public func evaluateAndClaim(
        accounts: [AccountSummary],
        settings: NotificationSettings,
        percentDisplay: PercentDisplay,
        texts: any NotificationTexts = EnglishNotificationTexts()
    ) throws -> [NotificationEvaluator.Event] {
        try Task.checkCancellation()
        let time = now()
        let outcome = NotificationEvaluator.evaluate(
            accounts: accounts, settings: settings, states: states(), now: time,
            percentDisplay: percentDisplay, texts: texts)

        var candidate = stored
        let posts = Self.advance(&candidate, with: outcome, at: time)

        try write(candidate)
        stored = candidate
        awaitingConfirmation = Dictionary(
            posts.filter(\.isStanding).map { ($0.key, $0.accountId) }, uniquingKeysWith: { first, _ in first })
        return posts
    }

    /// One evaluation applied to `memory`, returning what the caller posts.
    ///
    /// Edges are claimed once by key. A standing finding ("needs to be reconnected", "2 reset
    /// credits available") is posted when its key first appears and again when its sentence
    /// changes, and not while it stays the same, so a notification the user dismissed does not
    /// come back unchanged on every sync. A key the evaluation no longer states is forgotten:
    /// the condition cleared, and if it returns it is news again. Same rule as Android's
    /// `NotificationPublisher.shouldPost`, per finding instead of per set.
    ///
    /// Edges are claimed here, before the post. A new or reworded standing finding is not
    /// recorded here: it counts as shown once `record(_:in:)` has it from a post the system
    /// accepted, so a refused one is offered again.
    ///
    /// iOS dropped the standing findings here, so an expired sign-in and available reset
    /// credits were never posted at all.
    static func advance(
        _ memory: inout Stored,
        with outcome: NotificationEvaluator.Outcome,
        at time: Date
    ) -> [NotificationEvaluator.Event] {
        memory.states = outcome.states
        var claimed: [NotificationEvaluator.Event] = []
        for event in outcome.events where memory.delivered[event.key] == nil {
            memory.delivered[event.key] = Delivery(accountId: event.accountId, at: time)
            claimed.append(event)
        }
        let cutoff = time.addingTimeInterval(-retention)
        memory.delivered = memory.delivered.filter { $0.value.at >= cutoff }

        var shown: [String: Standing] = [:]
        var seen = Set<String>()
        var changed: [NotificationEvaluator.Event] = []
        for finding in outcome.standing where seen.insert(finding.key).inserted {
            if let posted = memory.standing[finding.key], posted.line == finding.line {
                shown[finding.key] = posted
            } else {
                changed.append(finding)
            }
        }
        memory.standing = shown

        return claimed.filter { !$0.line.isEmpty } + changed
    }

    /// Records the standing findings among `accepted` as shown. Edges are ignored: they were
    /// claimed before the post.
    static func record(_ accepted: [NotificationEvaluator.Event], in memory: inout Stored) {
        for event in accepted where event.isStanding {
            memory.standing[event.key] = Standing(accountId: event.accountId, line: event.line)
        }
    }

    /// Records the standing findings the system accepted, so an unchanged one is not posted again.
    ///
    /// After the post rather than before it, unlike an edge. Recorded first and erased again when
    /// the system refused it (notifications off), a failed second write left it recorded: the
    /// notice had never been shown, and the next sync skipped it as unchanged. A failed write
    /// here costs one repeat of a notice under its own identifier, which replaces it silently.
    ///
    /// Only findings the last evaluation handed out and whose account has not been forgotten
    /// since: a post still in flight when its account was removed must not put back the record
    /// the removal cleared, or the account signed in again under the same id would have its
    /// unchanged notice suppressed as already shown.
    public func confirm(_ accepted: [NotificationEvaluator.Event]) throws {
        let confirmable = accepted.filter { awaitingConfirmation[$0.key] == $0.accountId }
        guard confirmable.contains(where: \.isStanding) else { return }
        var candidate = stored
        Self.record(confirmable, in: &candidate)
        try write(candidate)
        stored = candidate
        confirmable.forEach { awaitingConfirmation[$0.key] = nil }
    }

    public func hasDelivered(_ key: String) -> Bool {
        stored.delivered[key] != nil
    }

    /// Forgets an account's state and every key it minted.
    ///
    /// Called when an account is removed. Leaving the keys behind would mean a user who removed
    /// an account and added it back heard nothing about a limit that was already low: the keys
    /// embed the account id, so a re-added account under the same id inherits records saying
    /// every one of its edges has already been announced.
    public func forget(accountID: String) throws {
        stored.states.removeAll { $0.accountId == accountID }
        stored.delivered = stored.delivered.filter { $0.value.accountId != accountID }
        stored.standing = stored.standing.filter { $0.value.accountId != accountID }
        awaitingConfirmation = awaitingConfirmation.filter { $0.value != accountID }
        try persist()
    }

    // MARK: - Persistence

    private func prune(before cutoff: Date) {
        stored.delivered = stored.delivered.filter { $0.value.at >= cutoff }
    }

    private func persist() throws { try write(stored) }

    /// Encodes and atomically replaces the file with `value`, touching no cache.
    private func write(_ value: Stored) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(value).write(to: fileURL, options: ContainerFile.writingOptions)
    }

    private static func load(from url: URL) -> Stored {
        let empty = Stored()
        guard let data = try? Data(contentsOf: url) else { return empty }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        // An unreadable ledger is treated as empty. That risks re-announcing an edge already
        // delivered, which is a repeated message; refusing to run risks announcing nothing at
        // all, which is the failure the user cannot detect.
        return (try? decoder.decode(Stored.self, from: data)) ?? empty
    }
}
