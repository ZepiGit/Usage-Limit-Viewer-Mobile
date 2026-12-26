import Foundation

// MARK: - Snapshot model

/// The provider ID selects the alert rule, not the wording. Only the already masked label
/// goes in a notification, never the credential reference or another account field.
public struct AccountSummary: Sendable, Equatable {
    public let accountId: String
    public let label: String
    public let snapshot: UsageSnapshot?
    public let providerID: String
    /// Whether a new sign-in happens on a CLIProxyAPI server and not in the app.
    public let signInOnServer: Bool

    public init(
        accountId: String, label: String, snapshot: UsageSnapshot?, providerID: String = "",
        signInOnServer: Bool = false
    ) {
        self.providerID = providerID
        self.signInOnServer = signInOnServer
        self.accountId = accountId
        self.label = label
        self.snapshot = snapshot
    }

    public init(_ usage: AccountUsage) {
        self.init(
            accountId: usage.account.id,
            label: usage.account.label,
            snapshot: usage.snapshot,
            providerID: usage.account.provider.rawValue,
            signInOnServer: usage.account.isCliProxy)
    }
}

public struct NotificationSettings: Equatable, Sendable, Codable {
    public var notifyBelow20Percent = true
    public var notifyBelow10Percent = true
    public var notifyOnExhausted = true
    public var notifyOnResetCreditAvailable = true
    public var notifyOnAuthExpired = true
    public var notifyOnResetApproaching = false
    public var notifyOnResetCreditExpiring = true
    public var resetApproachingMinutes = 30
    public var resetCreditExpiryLeadMinutes = 1440

    /// Accounts that should never notify, by local id.
    ///
    /// A preference about an account rather than a fact about it, so it lives here with the
    /// other notification choices instead of on the account record. Ids are
    /// `provider:externalAccountID`, so signing in to the same provider account again files it
    /// under the same id: `UsageLimitsContainer.remove(id:)` drops the id from here, or the
    /// account added back would stay silent without the user having muted it.
    public var mutedAccountIDs: Set<String> = []
    public var alertPolicy = AlertPolicy()

    public init() {}

    /// Decoded field by field, each falling back to its default.
    ///
    /// Swift's synthesised decoder ignores property defaults and requires every key, so adding
    /// one toggle in a later version would make every stored settings file undecodable — and the
    /// store treats an undecodable file as "use defaults", which silently resets every
    /// preference the user had set. A settings file is exactly the place where forward
    /// compatibility has to be deliberate rather than synthesised.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func flag(_ key: CodingKeys, _ fallback: Bool) throws -> Bool {
            try container.decodeIfPresent(Bool.self, forKey: key) ?? fallback
        }
        notifyBelow20Percent = try flag(.notifyBelow20Percent, true)
        notifyBelow10Percent = try flag(.notifyBelow10Percent, true)
        notifyOnExhausted = try flag(.notifyOnExhausted, true)
        notifyOnResetCreditAvailable = try flag(.notifyOnResetCreditAvailable, true)
        notifyOnAuthExpired = try flag(.notifyOnAuthExpired, true)
        notifyOnResetApproaching = try flag(.notifyOnResetApproaching, false)
        notifyOnResetCreditExpiring = try flag(.notifyOnResetCreditExpiring, true)
        resetApproachingMinutes =
            try container.decodeIfPresent(Int.self, forKey: .resetApproachingMinutes) ?? 30
        resetCreditExpiryLeadMinutes =
            try container.decodeIfPresent(Int.self, forKey: .resetCreditExpiryLeadMinutes) ?? 1440
        mutedAccountIDs =
            try container.decodeIfPresent(Set<String>.self, forKey: .mutedAccountIDs) ?? []
        alertPolicy = (try? container.decode(AlertPolicy.self, forKey: .alertPolicy)) ?? AlertPolicy()
    }
}

// MARK: - Evaluator

/// Derives edge-triggered notifications from usage snapshots.
///
/// A snapshot can only state what is true now; a notification must state what *became* true
/// since the last look. The evaluator therefore takes prior per-account state in and hands
/// the updated state back, so its caller persists the state between syncs and feeds it in
/// again. Every edge carries a stable key: the caller remembers the keys it has already
/// acted on and swallows repeats. That memory is what lets the evaluator re-state a
/// still-true condition without notifying twice, and what lets an intentionally blank line
/// consume a key so a threshold cannot re-fire later within the same episode.
public enum NotificationEvaluator {

    /// The exact sentence a rejected credential produces.
    ///
    /// Owned here, by the code that has to RECOGNISE it, and used by the producer — rather than
    /// each end spelling its own and the evaluator guessing with a substring.
    ///
    /// It guessed with `contains("expired")`, and on iOS nothing ever said "expired": a revoked
    /// grant produced "This account needs signing in again.", so the predicate was false for
    /// every account that had one and `notifyOnAuthExpired` was DEAD — the user whose sign-in
    /// had lapsed was simply never told, while their numbers quietly stopped moving. The tests
    /// missed it because they fed hand-written strings the real producer never emits.
    ///
    /// Matching one constant instead means a reword cannot silently kill the notification: it
    /// breaks `testTheMessageAFailedSignInProducesIsTheOneTheEvaluatorLooksFor` first.
    ///
    /// English on purpose and never routed through `NotificationTexts`: it is stored in
    /// snapshots and compared as data, so translating it here would stop it matching every
    /// snapshot written in another language. The display translates it (`StoredMessage`).
    public static let signInExpiredMessage = "Sign-in expired — reconnect this account"

    /// Whether this failure is one the user has to fix by signing in again.
    ///
    /// The canonical sentence, or — for a snapshot written by an earlier build, which is cached
    /// and outlives the upgrade — the old wording it may still hold.
    public static func meansSignInExpired(_ message: String?) -> Bool {
        guard let message else { return false }
        if message == signInExpiredMessage { return true }
        return message.lowercased().contains("expired")
            || message == "This account needs signing in again."
    }

    /// Remaining percentage strictly below which the warning tier applies.
    public static let warningPercent = 20.0

    /// Remaining percentage strictly below which the critical tier applies.
    public static let criticalPercent = 10.0

    /// What the evaluator remembers between syncs — deliberately minimal, since anything
    /// richer drifts out of step with the snapshot history it summarises.
    /// `Codable` because it is the whole point of the evaluator that this survives between
    /// syncs: an episode counter that resets when the process does would mint fresh keys every
    /// launch, and every threshold would re-fire.
    public struct AccountState: Sendable, Equatable, Codable {
        public let accountId: String

        /// Numbers each dip below the warning threshold. Quota keys embed it, so a fresh
        /// episode mints fresh keys whose tiers may fairly re-fire, whilst a continuing
        /// episode reuses its keys and the caller's key memory keeps it quiet.
        public var lowQuotaEpisode: Int = 0

        /// True from the first below-threshold snapshot until a fully healthy one arrives.
        /// Without it the episode counter would advance on every sync whilst low, and every
        /// sync would look like a brand-new dip.
        public var lowQuotaActive: Bool = false

        /// The `fetchedAt` of the newest snapshot whose edges have fired, so a re-delivered or
        /// out-of-order snapshot is recognisable and cannot re-fire its edges.
        ///
        /// Local receive time from the device clock, not server time: `SyncEngine` stamps the
        /// outcome with its own `now()` and the repository stores that as `fetchedAt`. A stamp
        /// later than the evaluation's `now` was therefore written while the clock ran ahead,
        /// and `evaluate` does not hold a reading taken since against it; see the guard there.
        /// It never moves back.
        public var lastProcessedFetchedAt: Date? = nil

        /// The episode each WINDOW is in, keyed by `windowKey`.
        ///
        /// Per window, not per account, because the episode is the unit of deduplication and
        /// an account has several windows that run out independently. With one episode per
        /// account, the five-hour window running out claimed every tier — and the weekly
        /// window then crossing 20 %, 10 % and 0 % said nothing, because every key was
        /// already spent and the episode only ended when EVERY window had recovered. The
        /// account-level fields above are kept as a summary: any window active, highest
        /// episode reached.
        public var windows: [String: WindowState] = [:]

        public init(
            accountId: String,
            lowQuotaEpisode: Int = 0,
            lowQuotaActive: Bool = false,
            lastProcessedFetchedAt: Date? = nil,
            windows: [String: WindowState] = [:]
        ) {
            self.accountId = accountId
            self.lowQuotaEpisode = lowQuotaEpisode
            self.lowQuotaActive = lowQuotaActive
            self.lastProcessedFetchedAt = lastProcessedFetchedAt
            self.windows = windows
        }

        private enum CodingKeys: String, CodingKey {
            case accountId, lowQuotaEpisode, lowQuotaActive, lastProcessedFetchedAt, windows
        }

        /// Lenient on the new key: a ledger written before per-window state has no `windows`
        /// and must still load, or every account would restart from nothing on upgrade.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            accountId = try c.decode(String.self, forKey: .accountId)
            lowQuotaEpisode = try c.decodeIfPresent(Int.self, forKey: .lowQuotaEpisode) ?? 0
            lowQuotaActive = try c.decodeIfPresent(Bool.self, forKey: .lowQuotaActive) ?? false
            lastProcessedFetchedAt = try c.decodeIfPresent(Date.self, forKey: .lastProcessedFetchedAt)
            windows = try c.decodeIfPresent([String: WindowState].self, forKey: .windows) ?? [:]
        }
    }

    /// One window's place in the dedup cycle.
    public struct WindowState: Sendable, Equatable, Codable {
        public var episode: Int
        public var active: Bool
        public init(episode: Int = 0, active: Bool = false) {
            self.episode = episode
            self.active = active
        }
    }

    /// One edge that became true during this evaluation.
    ///
    /// `key` is the caller's de-duplication handle. `line` is empty when the key must still
    /// be consumed — a superseded tier, a disabled setting, or a credit already counted — so
    /// that nothing is said now and nothing can be said later for the same key. `accountId`
    /// is carried separately so consumers never have to parse it back out of the key.
    ///
    /// A standing finding travels in the same shape. Its key names the account and the finding
    /// (`acct|needs-reconnect`, `acct|credits-available`) and stays the same while the condition
    /// holds, so a changed sentence replaces the notification posted under that key.
    public struct Event: Sendable, Equatable {
        public let accountId: String
        public let key: String
        public let line: String

        /// True for a standing finding. Its notification is posted without sound: it restates a
        /// condition rather than announcing a change, as on Android, where a post that carries
        /// only standing findings is silent and one with an edge sounds.
        public let isStanding: Bool

        public var isCredit: Bool { accountId.hasPrefix("credit:") }
        public var creditAccountID: String? { isCredit ? String(accountId.dropFirst("credit:".count)) : nil }

        public init(accountId: String, key: String, line: String, isStanding: Bool = false) {
            self.accountId = accountId
            self.key = key
            self.line = line
            self.isStanding = isStanding
        }
    }

    /// The result of one pass: updated state to persist, edges to consider, and still-true
    /// facts to display.
    ///
    /// `states` covers every account processed this pass plus any carried over from before,
    /// sorted by account id because dictionary order is unstable. `events` follow the
    /// supplied account order, each account contributing its quota tiers, then
    /// reset-approaching, then credit-expiring edges. `standing` states levels, not
    /// transitions: `NotificationLedger` posts each one when it first appears or its sentence
    /// changes, never on every sync.
    public struct Outcome: Sendable, Equatable {
        public let states: [AccountState]
        public let events: [Event]
        public let standing: [Event]
        let quiet: Bool

        /// The sentences of `standing`, in order.
        public var standingFindings: [String] { standing.map(\.line) }

        public init(states: [AccountState], events: [Event], standing: [Event], quiet: Bool = false) {
            self.quiet = quiet
            self.states = states
            self.events = events
            self.standing = standing
        }
    }

    /// Evaluates one sync.
    ///
    /// Failed and missing snapshots are transparent: state rides through untouched and no
    /// events fire, so a network blip can neither end a low-quota episode nor manufacture an
    /// edge. A snapshot no newer than the last one processed is a replay and is equally
    /// silent. Standing findings survive both guards because they state present facts, not
    /// transitions, and a fact half-mentioned looks like it stopped being true.
    public static func evaluate(
        accounts: [AccountSummary],
        settings: NotificationSettings,
        states: [String: AccountState],
        now: Date,
        percentDisplay: PercentDisplay = .left,
        texts: any NotificationTexts = EnglishNotificationTexts(),
        calendar: Calendar = .autoupdatingCurrent
    ) -> Outcome {
        let quiet = settings.alertPolicy.isQuiet(at: now, calendar: calendar)
        var suppressed = settings.mutedAccountIDs
        var carried = states
        var events: [Event] = []
        var findings: [Event] = []

        for account in accounts {
            let id = account.accountId
            var state = carried[id] ?? AccountState(accountId: id)
            // Computed once per account and consulted at each place that would SAY something.
            // Deliberately not a `continue` at the top of the loop: a muted account still has
            // its episodes and its last-processed instant advanced, so unmuting it resumes from
            // where it is now rather than replaying every edge it passed while silent.
            if quiet || !settings.alertPolicy.allows(provider: account.providerID, account: id) {
                suppressed.insert(id)
            }
            let muted = suppressed.contains(id)

            guard let snapshot = account.snapshot else {
                // No data at all, so no conclusions: the account is neither better nor worse.
                continue
            }

            if snapshot.failed {
                // A failed fetch has no new quota reading, but it carries forward
                // reconnect status and reset credits.
                if !muted,
                    settings.notifyOnAuthExpired,
                    (snapshot.connectionStatus == .reconnectRequired
                        || meansSignInExpired(snapshot.errorMessage))
                {
                    // No separator, unlike every other line: this one reads as a sentence, and
                    // it is worded identically on Android. Two platforms phrasing the same
                    // condition differently is the divergence this shared kit exists to stop.
                    findings.append(Event(
                        accountId: id, key: "\(id)|needs-reconnect",
                        line: account.signInOnServer
                            ? texts.needsServerSignIn(name: account.label)
                            : texts.needsReconnect(name: account.label),
                        isStanding: true))
                }
                if !muted {
                    appendCreditsAvailableFinding(
                        accountId: id,
                        accountLabel: account.label,
                        settings: settings,
                        snapshot: snapshot,
                        now: now,
                        texts: texts,
                        into: &findings)
                }
                continue
            }

            // A stamp later than `now` came from a clock that has since moved back. Trusted, it
            // made every reading taken since a "replay" until the clock caught up, and quota
            // alerts stayed silent for that long. So a reading taken at or before `now` is not
            // judged against it; `RateLimitCooldown` likewise distrusts a deadline too far ahead.
            // A true replay survives that: the same snapshot again opens no new episode, and its
            // keys are already claimed. A reading itself later than `now` was taken before the
            // clock moved back and is judged against the stamp as usual, so a copy of it that
            // arrives after a newer reading has been processed is still a replay.
            if let lastProcessed = state.lastProcessedFetchedAt,
               snapshot.fetchedAt <= lastProcessed,
               !(lastProcessed > now && snapshot.fetchedAt <= now) {
                // Already fired once: re-delivering the same snapshot must not repeat its
                // QUOTA edges, but the facts it states are as true as they were — and its
                // deadlines are a property of the clock, not of the fetch. A reset two hours
                // away at fetch time with a thirty-minute lead was never announced when the
                // next fetch came three hours later. The keys carry the instant, so this
                // cannot say anything twice. Same rule as Android.
                if !muted {
                    appendCreditsAvailableFinding(
                        accountId: id,
                        accountLabel: account.label,
                        settings: settings,
                        snapshot: snapshot,
                        now: now,
                        texts: texts,
                        into: &findings
                    )
                }
                appendResetApproachingEvents(
                    accountId: id, accountLabel: account.label, windows: snapshot.windows,
                    settings: settings, now: now, texts: texts, into: &events)
                appendCreditExpiringEvents(
                    accountId: id, accountLabel: account.label, snapshot: snapshot,
                    settings: settings, now: now, texts: texts, into: &events)
                continue
            }

            // Each window decides for itself — see `AccountState.windows` for what judging the
            // account by its worst window cost.
            let keys = windowKeys(snapshot.windows)
            for window in snapshot.windows {
                guard let id = keys[window.id] else { continue }
                var windowState = state.windows[id] ?? WindowState()
                let remaining = window.remainingPercent
                // The window's own severity, which counts a known 0 % as exhausted whether or
                // not the provider also set its flag. Reading the flag alone reached only the
                // warning and critical tiers for a window at 0 %, so a user with just the
                // exhausted alert switched on heard nothing when a limit ran out. Android reads
                // the severity, and both must say the same thing about the same payload.
                let exhausted = window.severity == .exhausted

                // An unknown measurement proves neither recovery nor a new low-quota episode.
                guard exhausted || remaining != nil else { continue }
                let recovered = !exhausted && (remaining ?? 0) >= warningPercent
                if recovered {
                    if windowState.active {
                        windowState.active = false
                        state.windows[id] = windowState
                    }
                    continue
                }

                let reached: [Tier]
                if exhausted {
                    reached = [.warning, .critical, .exhausted]
                } else if let remaining, remaining < criticalPercent {
                    reached = [.warning, .critical]
                } else if let remaining, remaining < warningPercent {
                    reached = [.warning]
                } else {
                    continue
                }

                // An episode is the unit of deduplication. Starting one here — rather than at
                // the first notification — keeps the keys stable even while every setting is off.
                if !windowState.active {
                    windowState = WindowState(episode: windowState.episode + 1, active: true)
                }
                state.windows[id] = windowState

                appendQuotaEvents(
                    accountId: account.accountId,
                    accountLabel: account.label,
                    windowKey: id,
                    windowLabel: texts.windowLabel(window.label, category: window.category, scope: window.scope),
                    episode: windowState.episode,
                    reached: reached,
                    settings: settings,
                    percentDisplay: percentDisplay,
                    texts: texts,
                    into: &events
                )
            }
            state.lowQuotaActive = state.windows.values.contains { $0.active }
            state.lowQuotaEpisode = max(state.lowQuotaEpisode, state.windows.values.map(\.episode).max() ?? 0)

            appendResetApproachingEvents(
                accountId: id,
                accountLabel: account.label,
                windows: snapshot.windows,
                settings: settings,
                now: now,
                texts: texts,
                into: &events
            )
            appendCreditExpiringEvents(
                accountId: id,
                accountLabel: account.label,
                snapshot: snapshot,
                settings: settings,
                now: now,
                texts: texts,
                into: &events
            )
            if !muted {
                appendCreditsAvailableFinding(
                    accountId: id,
                    accountLabel: account.label,
                    settings: settings,
                    snapshot: snapshot,
                    now: now,
                    texts: texts,
                    into: &findings
                )
            }

            // Never moved back: after the clock moves back, the stamp has to keep recognising the
            // readings taken before. Readings taken since pass the guard above until the clock
            // catches up, also one arriving out of order among them.
            state.lastProcessedFetchedAt = max(state.lastProcessedFetchedAt ?? snapshot.fetchedAt, snapshot.fetchedAt)
            carried[id] = state
        }

        let orderedStates = carried.values.sorted { $0.accountId < $1.accountId }
        return Outcome(
            states: orderedStates,
            // Silenced here rather than at each `append`, as on Android: an emit site added
            // later is covered by this without anyone remembering to guard it.
            //
            // Silenced by BLANKING the line, not by dropping the event. A mute is a disabled
            // setting scoped to one account, and it follows the rule every disabled setting
            // here follows: the key is still claimed, so switching back on delivers what
            // happens NEXT rather than a threshold crossed while the user had asked not to
            // hear about it. Dropping the events left those keys unclaimed; the first sync
            // after unmuting then found them, with text, and announced a dip from days ago.
            events: suppressed.isEmpty ? events : events.map { event in
                suppressed.contains(event.accountId)
                    ? Event(accountId: event.accountId, key: event.key, line: "")
                    : event
            },
            standing: findings, quiet: quiet)
    }

    // MARK: Quota tiers

    /// The three low-quota tiers.
    ///
    /// A tier is a deduplication key, not a message. Whether the user hears anything depends
    /// on their settings; *what* they hear describes the condition actually reached, so an
    /// exhausted limit is never announced as "less than 20 % remaining".
    private enum Tier: CaseIterable {
        case warning, critical, exhausted

        var key: String {
            switch self {
            case .warning: return "warning"
            case .critical: return "critical"
            case .exhausted: return "exhausted"
            }
        }

        func enabled(_ settings: NotificationSettings) -> Bool {
            switch self {
            case .warning: return settings.notifyBelow20Percent
            case .critical: return settings.notifyBelow10Percent
            case .exhausted: return settings.notifyOnExhausted
            }
        }

        /// The wording follows the display mode while the threshold stays on remaining:
        /// "less than 20% remaining" and "more than 80% used" are the same crossing, so the
        /// tiers, settings and dedup keys are untouched. The exhausted line names no figure.
        func message(
            _ texts: any NotificationTexts, _ name: String, _ label: String, _ mode: PercentDisplay
        ) -> String {
            switch self {
            case .warning: return texts.warning(name: name, label: label, mode: mode)
            case .critical: return texts.critical(name: name, label: label, mode: mode)
            case .exhausted: return texts.exhausted(name: name, label: label)
            }
        }
    }

    /// Emits the quota-tier edges for one active episode.
    ///
    /// Reaching a tier consumes every weaker one too, so a fast burn produces one line rather
    /// than a stack of them, and a later partial recovery cannot warn about a limit the user
    /// has already watched run out.
    ///
    /// Two rules here exist because getting them wrong produced silence, which is the worst
    /// failure a quota alert can have. Both were found by auditing the Kotlin original against
    /// settings combinations rather than the happy path.
    ///
    /// The message describes the strongest tier REACHED and is spoken if ANY reached tier is
    /// enabled. Routing each message to its own tier's setting instead meant a user with only
    /// the 20 % alert on heard nothing when quota crashed straight past 10 % — the urgent case
    /// was the silent one — and a user with the exhausted alert off heard nothing at all when
    /// a limit ran out.
    ///
    /// Every reached tier is always claimed, even when nothing is spoken. Dropping the claim
    /// would deliver a stale alert the moment the setting was switched on, which is the
    /// backlog this design exists to prevent.
    private static func appendQuotaEvents(
        accountId: String,
        accountLabel: String,
        windowKey: String,
        windowLabel: String,
        episode: Int,
        reached: [Tier],
        settings: NotificationSettings,
        percentDisplay: PercentDisplay,
        texts: any NotificationTexts,
        into events: inout [Event]
    ) {
        guard let condition = reached.last else { return }

        let line = reached.contains(where: { $0.enabled(settings) })
            ? condition.message(texts, accountLabel, windowLabel, percentDisplay)
            : ""

        for tier in reached {
            events.append(Event(
                accountId: accountId,
                // The window's identity is part of the key, as it is on Android:
                // "<account>|<category>:<label>|<episode>|<tier>".
                key: "\(accountId)|\(windowKey)|\(episode)|\(tier.key)",
                // Only the strongest reached tier carries the text: the weaker ones exist to be
                // consumed so a later dip cannot re-announce a threshold already passed.
                line: tier == condition ? line : ""))
        }
    }

    /// Identities for every window in one snapshot, keyed by the window's own id.
    ///
    /// Category and label together, as on Android, because ids are provider-assigned and a
    /// provider that renumbers them would re-arm every reset alert it has already sent.
    ///
    /// That pair is not guaranteed unique, though, and nothing upstream promises it is. Two
    /// windows of one account sharing a category and a label collapsed to ONE identity, so
    /// they shared an episode and its tier keys — the bug per-window episodes exist to fix,
    /// reappearing inside an aliasing group: the exhausted window claimed the warning key
    /// silently, and the other window's real warning had nothing left to say.
    ///
    /// So the id is used, but only where it must be. A pair naming exactly one window keeps
    /// the stable spelling; only a colliding group appends the id. Aliased windows may re-arm
    /// if the provider renumbers them, which is a repeated notification — where not
    /// disambiguating them is silence about an exhausted limit.
    private static func windowKeys(_ windows: [UsageWindow]) -> [String: String] {
        var counts: [String: Int] = [:]
        for window in windows {
            counts["\(window.category.rawValue):\(window.label.canonical)", default: 0] += 1
        }
        var keys: [String: String] = [:]
        for window in windows {
            let base = "\(window.category.rawValue):\(window.label.canonical)"
            keys[window.id] = counts[base] == 1 ? base : "\(base)#\(window.id)"
        }
        return keys
    }

    // MARK: Resets and credits

    /// Emits reset-approaching edges.
    ///
    /// Keyed on the reset timestamp, because that is the only cycle identifier the providers
    /// give. A provider correcting the timestamp therefore looks like a new cycle and can
    /// notify twice — the honest limit of what these payloads support, and better than keying
    /// on the window alone, which would go silent for every later reset.
    ///
    /// Claimed even while the setting is off, so switching it on delivers what happens next
    /// rather than a heads-up for a reset that has been approaching since the last sync. Only
    /// the text is withheld.
    ///
    /// The lead interval is measured against `now`, not the snapshot's own `fetchedAt`. When
    /// evaluation runs late those diverge, and reading from `fetchedAt` would announce "resets
    /// in about 20 minutes" for a reset that happened an hour ago. A heads-up that arrives
    /// late and wrong is worse than one that does not arrive.
    private static func appendResetApproachingEvents(
        accountId: String,
        accountLabel: String,
        windows: [UsageWindow],
        settings: NotificationSettings,
        now: Date,
        texts: any NotificationTexts,
        into events: inout [Event]
    ) {
        let lead = TimeInterval(settings.resetApproachingMinutes) * 60
        let keys = windowKeys(windows)

        for window in windows {
            guard let resetAt = window.resetAt else { continue }
            let remaining = resetAt.timeIntervalSince(now)
            guard remaining > 0, remaining <= lead else { continue }

            let minutes = Int(ceil(remaining / 60))
            events.append(Event(
                accountId: accountId,
                // Use integer epoch milliseconds to match Kotlin resetAt and keep ledger keys comparable.
                key: "\(accountId)|\(keys[window.id] ?? "")"
                    + "|reset-approaching|\(Int((resetAt.timeIntervalSince1970 * 1000).rounded()))",
                line: settings.notifyOnResetApproaching
                    ? texts.resetApproaching(
                        name: accountLabel,
                        label: texts.windowLabel(window.label, category: window.category, scope: window.scope),
                        minutes: minutes)
                    : ""))
        }
    }

    /// Emits one edge per reset credit about to lapse, each naming its own deadline.
    ///
    /// A counted summary cannot be made exactly-once by a pure evaluator. Hanging it on the
    /// first expiring credit meant a second credit entering the window later found that key
    /// already claimed, so the only line carrying text was discarded and the new credit lapsed
    /// in silence. Keying it by the whole set instead re-announces the moment the set shrinks.
    /// A credit's own id is the only key meaning exactly "this credit, once".
    ///
    /// The cost is two lines when two credits lapse together, and they are not redundant: they
    /// carry different deadlines, which is the fact the user needs in order to act.
    ///
    /// Only credits with a real expiry and an available status qualify. A count without rows
    /// cannot support this at all — a number says nothing about when anything expires, and
    /// guessing would put a deadline on screen the provider never stated.
    private static func appendCreditExpiringEvents(
        accountId: String,
        accountLabel: String,
        snapshot: UsageSnapshot,
        settings: NotificationSettings,
        now: Date,
        texts: any NotificationTexts,
        into events: inout [Event]
    ) {
        let lead = TimeInterval(settings.resetCreditExpiryLeadMinutes) * 60

        let expiring = snapshot.resetCredits.filter { credit in
            guard let expiresAt = credit.expiresAt else { return false }
            let remaining = expiresAt.timeIntervalSince(now)
            guard remaining > 0, remaining <= lead else { return false }
            guard credit.status.meansAvailable else { return false }
            if let grantedAt = credit.grantedAt, grantedAt > now { return false }
            return true
        }

        for credit in expiring.sorted(by: { ($0.expiresAt ?? now) < ($1.expiresAt ?? now) }) {
            let remaining = (credit.expiresAt ?? now).timeIntervalSince(now)
            events.append(Event(
                accountId: accountId,
                key: "\(accountId)|\(credit.id)|credit-expiring",
                line: settings.notifyOnResetCreditExpiring
                    ? texts.creditExpiring(
                        name: accountLabel,
                        duration: Countdown.format(seconds: Int(remaining), texts: texts.countdown))
                    : ""))
        }
    }

    /// A still-true fact rather than an edge.
    ///
    /// Stated on every sync by design: "you hold two credits" stays true until one is spent.
    /// `NotificationLedger` posts it only when it first appears or its count changes, under
    /// one key per account, so a dismissed one does not come back unchanged.
    private static func appendCreditsAvailableFinding(
        accountId: String,
        accountLabel: String,
        settings: NotificationSettings,
        snapshot: UsageSnapshot,
        now: Date,
        texts: any NotificationTexts,
        into findings: inout [Event]
    ) {
        guard settings.notifyOnResetCreditAvailable else { return }

        // The snapshot's own spendable figure, not a count of rows re-judged here.
        //
        // Two reasons, and each one alone is sufficient. Codex reports a COUNT and no rows —
        // that is the shape of the copy embedded in its usage payload — so counting rows told a
        // user holding two credits that they had none. And "spendable" already encodes which
        // credits actually apply to the limit in force; re-deciding it at this call site with a
        // cruder predicate meant announcing credits the provider would refuse to apply.
        let count = snapshot.spendableResetCredits(at: now)
        guard count > 0 else { return }

        findings.append(Event(
            accountId: accountId, key: "\(accountId)|credits-available",
            line: texts.creditsAvailable(name: accountLabel, count: count), isStanding: true))
    }
}
