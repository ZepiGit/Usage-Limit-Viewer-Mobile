import XCTest
@testable import UsageLimitsKit

/// The account rules of a CLIProxyAPI server, proven against the vector file Android reads too.
final class CliProxyAccountsVectorsTests: XCTestCase {

    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func load() throws -> VectorFile {
        try SharedVectors.parse(
            VectorFile.self, from: Data(contentsOf: SharedVectors.file("cliproxy-accounts.json")))
    }

    // MARK: - Vectors

    func testEveryIdentityCase() throws {
        for vector in try Self.load().identities {
            let ask = CliProxyAccounts.shouldAskIdentity(
                vector.credential, remembered: vector.remembered, now: Self.now)
            XCTAssertEqual(ask, vector.ask, "ask: \(vector.name)")

            let renewed = vector.answer.flatMap {
                CliProxyAccounts.remembering($0, for: vector.credential, previous: vector.remembered, now: Self.now)
            }
            // Null when no request was needed, so then there must be no answer to store either.
            XCTAssertEqual(vector.ask ? renewed != nil : nil, vector.stored, "stored: \(vector.name)")
            if let renewed { XCTAssertEqual(renewed.resolvedAt, Self.now, "time: \(vector.name)") }
            let identity = CliProxyAccounts.identity(of: vector.credential, remembered: renewed ?? vector.remembered)
            XCTAssertEqual(Values(identity), vector.identity, "identity: \(vector.name)")
            XCTAssertEqual(
                CliProxyAccounts.isUnresolved(vector.credential, remembered: renewed ?? vector.remembered),
                vector.unresolved, "unresolved: \(vector.name)")
            XCTAssertEqual(
                CliProxyAccounts.isUnconfirmed(vector.credential, remembered: renewed ?? vector.remembered),
                vector.unconfirmed, "unconfirmed: \(vector.name)")
        }
    }

    func testEveryReconcileCaseInAnyOrder() throws {
        let vectors = try Self.load().reconcile
        // These keys are optional, so losing them all would otherwise go unnoticed.
        XCTAssertTrue(vectors.contains { $0.server.contains(where: \.unresolved) })
        XCTAssertTrue(vectors.contains { $0.groups.contains { $0.identity != nil } })
        XCTAssertTrue(vectors.contains { $0.removedRecordsAfter != nil })
        XCTAssertTrue(vectors.contains { $0.groups.contains(where: \.match.unconfirmed) })
        XCTAssertTrue(vectors.contains { $0.groups.contains { $0.match.project != nil } })
        for vector in vectors {
            let plan = CliProxyAccounts.reconcile(
                accounts: vector.server, complete: vector.complete, rows: vector.rows, removals: vector.removed)
            XCTAssertEqual(plan.groups.map(Group.Match.init), vector.groups.map(\.match), "groups: \(vector.name)")
            for (group, expected) in zip(plan.groups, vector.groups) {
                guard let identity = expected.identity else { continue }
                XCTAssertEqual(Values(group.identity), identity, "identity of \(expected.match.use): \(vector.name)")
            }
            XCTAssertEqual(plan.hiddenRowIDs, vector.hidden, "hidden: \(vector.name)")
            XCTAssertEqual(plan.removals.map(\.id), vector.removedAfter, "removedAfter: \(vector.name)")
            if let records = vector.removedRecordsAfter {
                XCTAssertEqual(plan.removals.map(Record.init), records.map(Record.init), "records: \(vector.name)")
            }

            let orders: [([CliProxyServerAccount], [CliProxyRow])] = [
                (vector.server.reversed(), vector.rows),
                (vector.server, vector.rows.reversed()),
                (vector.server.reversed(), vector.rows.reversed()),
            ]
            for (server, rows) in orders {
                let reordered = CliProxyAccounts.reconcile(
                    accounts: server, complete: vector.complete, rows: rows, removals: vector.removed.reversed())
                // The description also covers the merged identities and the values of the records.
                XCTAssertEqual(String(describing: reordered), String(describing: plan), "reordered: \(vector.name)")
            }
        }
    }

    func testEveryOrganizationReadCase() throws {
        for vector in try Self.load().organizationReads {
            for (server, rows) in [(vector.server, vector.rows), (vector.server.reversed(), vector.rows.reversed())] {
                let read = CliProxyAccounts.claudeRowsToRead(accounts: server, rows: rows)
                XCTAssertEqual(read.sorted(by: CliProxyText.precedes), vector.read, vector.name)
            }
        }
    }

    func testEverySignInCase() throws {
        for vector in try Self.load().signIn {
            let placement = CliProxySignIn.place(vector.identity, externalID: vector.externalID, rows: vector.rows)
            XCTAssertEqual(placement == nil, vector.error, "error: \(vector.name)")
            XCTAssertEqual(placement?.rowID, vector.row, "row: \(vector.name)")
            XCTAssertEqual(placement?.externalID, vector.storedExternalID, "storedExternalId: \(vector.name)")
            XCTAssertEqual(placement.map { Values($0.identity) }, vector.stored, "identity: \(vector.name)")
            XCTAssertEqual(placement?.deletedRowIDs ?? [], vector.deleted, "deleted: \(vector.name)")
        }
    }

    func testEveryRestoreCase() throws {
        for vector in try Self.load().restore {
            XCTAssertEqual(
                CliProxySignIn.restoreTargets([vector.backup], rows: vector.rows), [vector.target], vector.name)
        }
    }

    func testEveryRestoreOfSeveralAccounts() throws {
        for vector in try Self.load().restoreAll {
            XCTAssertEqual(
                CliProxySignIn.restoreTargets(vector.backups, rows: vector.rows), vector.expected, vector.name)
        }
    }

    func testEveryNameCase() throws {
        for vector in try Self.load().names {
            let entries = CliProxyAccountEntry.distinguished(vector.entries.enumerated().map { index, entry in
                (entry: CliProxyAccountEntry(
                    id: String(index), provider: entry.identity.provider, maskedEmail: entry.maskedEmail, status: .synced),
                 identity: entry.identity)
            })
            XCTAssertEqual(entries.map(\.id), vector.entries.indices.map { String($0) }, vector.name)
            XCTAssertEqual(entries.map(\.distinction), vector.suffixes, vector.name)
            for (entry, suffix) in zip(entries, vector.suffixes) {
                let plain = [entry.provider.displayName, entry.maskedEmail].compactMap { $0 }.joined(separator: " · ")
                XCTAssertEqual(entry.name, suffix.map { plain + " · " + $0 } ?? plain, vector.name)
            }
        }
    }

    func testEveryPinCase() throws {
        for vector in try Self.load().pins {
            XCTAssertEqual(
                PinnedAccounts.storing(
                    pin: vector.pin, in: vector.stored, visible: vector.visible, hidden: vector.hidden),
                vector.expected, vector.name)
        }
    }

    func testMalformedFilesFailInsteadOfDroppingCases() throws {
        let data = try Data(contentsOf: SharedVectors.file("cliproxy-accounts.json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNoThrow(try SharedVectors.parse(
            VectorFile.self, from: JSONSerialization.data(withJSONObject: root)))
        for section in VectorFile.sections {
            var empty = root
            empty[section] = [Any]()
            XCTAssertThrowsError(try SharedVectors.parse(
                VectorFile.self, from: JSONSerialization.data(withJSONObject: empty)), "empty \(section)")

            var cases = try XCTUnwrap(root[section] as? [[String: Any]])
            cases[0]["title"] = cases[0].removeValue(forKey: "name")
            var renamed = root
            renamed[section] = cases
            XCTAssertThrowsError(try SharedVectors.parse(
                VectorFile.self, from: JSONSerialization.data(withJSONObject: renamed)), "renamed key in \(section)")
        }
    }

    // MARK: - What the vectors do not state

    /// `String` equality would call these two addresses the same.
    func testTwoSpellingsOfOneCharacterAreTwoAccounts() {
        let plan = CliProxyAccounts.reconcile(
            accounts: [
                account("a", .xai, email: "\u{E9}va@example.test"),
                account("b", .xai, email: "e\u{301}va@example.test"),
            ], complete: true, rows: [], removals: [])
        XCTAssertEqual(plan.groups.map(\.credentialIDs), [["a"], ["b"]])
    }

    /// A grapheme cluster would keep the accent and never equal the label.
    func testAMaskedAddressKeepsTheFirstCodePoint() {
        let row = CliProxyRow(
            id: "u", kind: .unsigned, externalID: "workspace-one", label: "e***@example.test",
            identity: CliProxyIdentity(provider: .codex, externalID: "workspace-one"), credentialIDs: [], hidden: false)
        let plan = CliProxyAccounts.reconcile(
            accounts: [account("a", .codex, email: "e\u{301}va@example.test", workspace: "workspace-one")],
            complete: true, rows: [row], removals: [])
        XCTAssertEqual(plan.groups.map(\.matchedID), ["u"])
    }

    func testAMatchedRowKeepsWhatTheServerDoesNotKnow() {
        let row = CliProxyRow(
            id: "r", kind: .synced, externalID: "cliproxy:r", label: nil,
            identity: CliProxyIdentity(
                provider: .claude, email: "ada@example.test", stableID: "uuid-one", workspace: "org-one"),
            credentialIDs: ["a"], hidden: false)
        let plan = CliProxyAccounts.reconcile(
            accounts: [account("a", .claude, email: "Ada@example.test")], complete: true, rows: [row], removals: [])
        XCTAssertEqual(
            plan.groups.map { Values($0.identity) },
            [Values(email: "Ada@example.test", stableID: "uuid-one", workspace: "org-one")])
    }

    func testARemovalRecordLearnsTheIDOfItsAccount() {
        let record = CliProxyRemoval(
            id: "x",
            identity: CliProxyIdentity(provider: .xai, email: "ada@example.test", stableID: nil, workspace: nil),
            credentialIDs: ["a"])
        let plan = CliProxyAccounts.reconcile(
            accounts: [account("z", .xai, email: "ada@example.test", stableID: "sub-a")],
            complete: true, rows: [], removals: [record])
        XCTAssertEqual(
            plan.removals.map { Values($0.identity) },
            [Values(email: "ada@example.test", stableID: "sub-a", workspace: nil)])
        XCTAssertEqual(plan.removals.map(\.credentialIDs), [["a", "z"]])
    }

    func testOnlyAGoodAnswerRenewsTheRememberedTime() throws {
        let listed = account("a", .claude, email: "ada@example.test")
        let previous = CliProxyRememberedIdentity(
            provider: .claude, listedEmail: "ada@example.test", listedWorkspace: nil, listedRevision: nil, email: "ada@example.test",
            stableID: "uuid-one", workspace: "org-one", resolvedAt: Self.now.addingTimeInterval(-100_000))
        func answer(_ stableID: String?) -> CliProxyIdentity {
            CliProxyIdentity(provider: .claude, email: nil, stableID: stableID, workspace: nil)
        }
        let renewed = try XCTUnwrap(
            CliProxyAccounts.remembering(answer("uuid-one"), for: listed, previous: previous, now: Self.now))
        XCTAssertEqual(renewed.resolvedAt, Self.now)
        XCTAssertEqual(renewed.workspace, "org-one")
        XCTAssertNil(CliProxyAccounts.remembering(answer(nil), for: listed, previous: previous, now: Self.now))
    }

    private func account(
        _ id: String, _ provider: ProviderID, email: String? = nil, stableID: String? = nil, workspace: String? = nil
    ) -> CliProxyServerAccount {
        CliProxyServerAccount(
            id: id, identity: CliProxyIdentity(provider: provider, email: email, stableID: stableID, workspace: workspace),
            enabled: true, needsSignIn: false)
    }
}

// MARK: - The file

private struct VectorFile: Decodable {
    static let sections = ["identities", "reconcile", "signIn", "restore", "restoreAll", "pins", "names", "organizationReads"]
    private static let texts = [
        "description", "identityRule", "keyRule", "conflictRule", "matchRule", "rowRule", "unsignedRule",
        "identitiesRule", "legacyClaudeRule", "groupRule", "reconcileRule", "unresolvedRule", "hidingRule", "removedRule",
        "signInRule", "externalIdRule", "restoreRule", "pinsRule", "namesRule", "schema",
    ]

    let identities: [IdentityVector]
    let reconcile: [ReconcileVector]
    let signIn: [SignInVector]
    let restore: [RestoreVector]
    let restoreAll: [RestoreAllVector]
    let pins: [PinVector]
    let names: [NameVector]
    let organizationReads: [OrganizationReadVector]

    init(from decoder: Decoder) throws {
        try requireExactKeys(decoder, Set(Self.texts + Self.sections))
        let c = try decoder.container(keyedBy: Keys.self)
        for text in Self.texts { _ = try c.decode(String.self, forKey: Keys(text)) }
        identities = try c.decode([IdentityVector].self, forKey: Keys("identities"))
        reconcile = try c.decode([ReconcileVector].self, forKey: Keys("reconcile"))
        signIn = try c.decode([SignInVector].self, forKey: Keys("signIn"))
        restore = try c.decode([RestoreVector].self, forKey: Keys("restore"))
        restoreAll = try c.decode([RestoreAllVector].self, forKey: Keys("restoreAll"))
        pins = try c.decode([PinVector].self, forKey: Keys("pins"))
        names = try c.decode([NameVector].self, forKey: Keys("names"))
        organizationReads = try c.decode([OrganizationReadVector].self, forKey: Keys("organizationReads"))
        for names in [
            identities.map(\.name), reconcile.map(\.name), signIn.map(\.name), restore.map(\.name),
            restoreAll.map(\.name), pins.map(\.name), names.map(\.name),
            organizationReads.map(\.name),
        ] where names.isEmpty || Set(names).count != names.count {
            throw VectorFileError(description: "every section must be nonempty and uniquely named")
        }
    }
}

/// The three values of an identity a vector states.
private struct Values: Decodable, Equatable {
    let email: String?
    let stableID: String?
    let workspace: String?

    init(email: String?, stableID: String?, workspace: String?) {
        self.email = email
        self.stableID = stableID
        self.workspace = workspace
    }

    init(_ identity: CliProxyIdentity) {
        self.init(email: identity.email, stableID: identity.stableID, workspace: identity.workspace)
    }

    init(from decoder: Decoder) throws {
        try requireExactKeys(decoder, ["email", "stableId", "workspace"])
        let c = try decoder.container(keyedBy: Keys.self)
        self.init(
            email: try c.decodeIfPresent(String.self, forKey: Keys("email")),
            stableID: try c.decodeIfPresent(String.self, forKey: Keys("stableId")),
            workspace: try c.decodeIfPresent(String.self, forKey: Keys("workspace")))
    }
}

/// Reads the identity an object spreads over its own keys.
private func decodeIdentity(_ c: KeyedDecodingContainer<Keys>) throws -> CliProxyIdentity {
    CliProxyIdentity(
        provider: try c.decode(ProviderID.self, forKey: Keys("provider")),
        email: try c.decodeIfPresent(String.self, forKey: Keys("email")),
        stableID: try c.decodeIfPresent(String.self, forKey: Keys("stableId")),
        workspace: try c.decodeIfPresent(String.self, forKey: Keys("workspace")))
}

private struct IdentityVector: Decodable {
    let name: String
    let credential: CliProxyServerAccount
    let remembered: CliProxyRememberedIdentity?
    let ask: Bool
    let answer: CliProxyIdentity?
    /// Whether the answer is remembered; nil when no request was needed.
    let stored: Bool?
    let identity: Values
    let unresolved: Bool
    let unconfirmed: Bool

    init(from decoder: Decoder) throws {
        try requireExactKeys(decoder, ["name", "credential", "remembered", "ask", "answer", "stored", "identity"],
                             optional: ["unresolved", "unconfirmed"])
        let c = try decoder.container(keyedBy: Keys.self)
        name = try c.decode(String.self, forKey: Keys("name"))
        let credential = try c.decode(Credential.self, forKey: Keys("credential")).account
        self.credential = credential
        remembered = try c.decodeIfPresent(Remembered.self, forKey: Keys("remembered"))?.identity
        ask = try c.decode(Bool.self, forKey: Keys("ask"))
        answer = try c.decodeIfPresent(Values.self, forKey: Keys("answer")).map {
            CliProxyIdentity(
                provider: credential.identity.provider, email: $0.email, stableID: $0.stableID, workspace: $0.workspace)
        }
        stored = try c.decodeIfPresent(Bool.self, forKey: Keys("stored"))
        identity = try c.decode(Values.self, forKey: Keys("identity"))
        unresolved = try c.decodeIfPresent(Bool.self, forKey: Keys("unresolved")) ?? false
        unconfirmed = try c.decodeIfPresent(Bool.self, forKey: Keys("unconfirmed")) ?? false
    }

    private struct Credential: Decodable {
        let account: CliProxyServerAccount

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["id", "provider", "email", "workspace", "needsSignIn", "revision"])
            let c = try decoder.container(keyedBy: Keys.self)
            account = CliProxyServerAccount(
                id: try c.decode(String.self, forKey: Keys("id")),
                identity: CliProxyIdentity(
                    provider: try c.decode(ProviderID.self, forKey: Keys("provider")),
                    email: try c.decodeIfPresent(String.self, forKey: Keys("email")),
                    stableID: nil,
                    workspace: try c.decodeIfPresent(String.self, forKey: Keys("workspace"))),
                enabled: true,
                needsSignIn: try c.decode(Bool.self, forKey: Keys("needsSignIn")),
                revision: try c.decodeIfPresent(String.self, forKey: Keys("revision")))
        }
    }

    private struct Remembered: Decodable {
        let identity: CliProxyRememberedIdentity

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, [
                "provider", "listedEmail", "listedWorkspace", "listedRevision", "email", "stableId", "workspace", "hoursAgo",
            ])
            let c = try decoder.container(keyedBy: Keys.self)
            let hoursAgo = try c.decode(Int.self, forKey: Keys("hoursAgo"))
            identity = CliProxyRememberedIdentity(
                provider: try c.decode(ProviderID.self, forKey: Keys("provider")),
                listedEmail: try c.decodeIfPresent(String.self, forKey: Keys("listedEmail")),
                listedWorkspace: try c.decodeIfPresent(String.self, forKey: Keys("listedWorkspace")),
                listedRevision: try c.decodeIfPresent(String.self, forKey: Keys("listedRevision")),
                email: try c.decodeIfPresent(String.self, forKey: Keys("email")),
                stableID: try c.decodeIfPresent(String.self, forKey: Keys("stableId")),
                workspace: try c.decodeIfPresent(String.self, forKey: Keys("workspace")),
                resolvedAt: Date(timeIntervalSince1970: 1_800_000_000 - TimeInterval(hoursAgo) * 3600))
        }
    }
}

private struct Row: Decodable {
    let row: CliProxyRow

    init(from decoder: Decoder) throws {
        try requireExactKeys(decoder, [
            "id", "kind", "provider", "email", "stableId", "workspace", "credentialIds", "hidden", "externalId", "label",
        ], optional: ["project"])
        let c = try decoder.container(keyedBy: Keys.self)
        let rawKind = try c.decode(String.self, forKey: Keys("kind"))
        guard let kind = CliProxyRowKind(rawValue: rawKind) else {
            throw VectorFileError(description: "unknown row kind \(rawKind)")
        }
        row = CliProxyRow(
            id: try c.decode(String.self, forKey: Keys("id")),
            kind: kind,
            externalID: try c.decode(String.self, forKey: Keys("externalId")),
            label: try c.decodeIfPresent(String.self, forKey: Keys("label")),
            identity: try decodeIdentity(c),
            credentialIDs: try c.decode([String].self, forKey: Keys("credentialIds")),
            hidden: try c.decode(Bool.self, forKey: Keys("hidden")),
            project: try c.decodeIfPresent(String.self, forKey: Keys("project")))
    }
}

private struct Group: Decodable {
    struct Match: Equatable {
        let credentials: [String]
        let use: String
        let result: String
        let row: String?
        let needsSignIn: Bool
        let unconfirmed: Bool
        let project: String?
    }

    let match: Match
    /// Nil where the vector does not state it.
    let identity: Values?

    init(from decoder: Decoder) throws {
        try requireExactKeys(
            decoder, ["credentials", "use", "result", "row", "needsSignIn"],
            optional: ["identity", "unconfirmed", "project"])
        let c = try decoder.container(keyedBy: Keys.self)
        match = Match(
            credentials: try c.decode([String].self, forKey: Keys("credentials")),
            use: try c.decode(String.self, forKey: Keys("use")),
            result: try c.decode(String.self, forKey: Keys("result")),
            row: try c.decodeIfPresent(String.self, forKey: Keys("row")),
            needsSignIn: try c.decode(Bool.self, forKey: Keys("needsSignIn")),
            unconfirmed: try c.decodeIfPresent(Bool.self, forKey: Keys("unconfirmed")) ?? false,
            project: try c.decodeIfPresent(String.self, forKey: Keys("project")))
        identity = try c.decodeIfPresent(Values.self, forKey: Keys("identity"))
    }
}

extension Group.Match {
    init(_ plan: CliProxyGroupPlan) {
        self.init(
            credentials: plan.credentialIDs, use: plan.useCredentialID, result: plan.result.rawValue,
            row: plan.matchedID, needsSignIn: plan.needsSignIn, unconfirmed: plan.unconfirmed, project: plan.project)
    }
}

/// A removal record as it is compared.
private struct Record: Equatable {
    let id: String
    let provider: ProviderID
    let values: Values
    let credentialIDs: [String]

    init(_ removal: CliProxyRemoval) {
        id = removal.id
        provider = removal.identity.provider
        values = Values(removal.identity)
        credentialIDs = removal.credentialIDs
    }
}

private struct ReconcileVector: Decodable {
    let name: String
    let complete: Bool
    let server: [CliProxyServerAccount]
    let rows: [CliProxyRow]
    let removed: [CliProxyRemoval]
    let groups: [Group]
    let hidden: [String]
    let removedAfter: [String]
    /// Nil where the vector does not state it.
    let removedRecordsAfter: [CliProxyRemoval]?

    init(from decoder: Decoder) throws {
        try requireExactKeys(decoder, [
            "name", "complete", "server", "rows", "removed", "groups", "hidden", "removedAfter",
        ], optional: ["removedRecordsAfter"])
        let c = try decoder.container(keyedBy: Keys.self)
        name = try c.decode(String.self, forKey: Keys("name"))
        complete = try c.decode(Bool.self, forKey: Keys("complete"))
        server = try c.decode([Server].self, forKey: Keys("server")).map(\.account)
        rows = try c.decode([Row].self, forKey: Keys("rows")).map(\.row)
        removed = try c.decode([Removed].self, forKey: Keys("removed")).map(\.removal)
        groups = try c.decode([Group].self, forKey: Keys("groups"))
        hidden = try c.decode([String].self, forKey: Keys("hidden"))
        removedAfter = try c.decode([String].self, forKey: Keys("removedAfter"))
        removedRecordsAfter = try c.decodeIfPresent([Removed].self, forKey: Keys("removedRecordsAfter"))?
            .map(\.removal)
    }

    struct Server: Decodable {
        let account: CliProxyServerAccount

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, [
                "id", "provider", "email", "stableId", "workspace", "enabled", "needsSignIn",
            ], optional: ["unresolved", "unconfirmed", "project"])
            let c = try decoder.container(keyedBy: Keys.self)
            account = CliProxyServerAccount(
                id: try c.decode(String.self, forKey: Keys("id")),
                identity: try decodeIdentity(c),
                enabled: try c.decode(Bool.self, forKey: Keys("enabled")),
                needsSignIn: try c.decode(Bool.self, forKey: Keys("needsSignIn")),
                unresolved: try c.decodeIfPresent(Bool.self, forKey: Keys("unresolved")) ?? false,
                unconfirmed: try c.decodeIfPresent(Bool.self, forKey: Keys("unconfirmed")) ?? false,
                project: try c.decodeIfPresent(String.self, forKey: Keys("project")))
        }
    }

    private struct Removed: Decodable {
        let removal: CliProxyRemoval

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["id", "provider", "email", "stableId", "workspace", "credentialIds"])
            let c = try decoder.container(keyedBy: Keys.self)
            removal = CliProxyRemoval(
                id: try c.decode(String.self, forKey: Keys("id")),
                identity: try decodeIdentity(c),
                credentialIDs: try c.decode([String].self, forKey: Keys("credentialIds")))
        }
    }
}

private struct OrganizationReadVector: Decodable {
    let name: String
    let server: [CliProxyServerAccount]
    let rows: [CliProxyRow]
    let read: [String]

    init(from decoder: Decoder) throws {
        try requireExactKeys(decoder, ["name", "server", "rows", "read"])
        let c = try decoder.container(keyedBy: Keys.self)
        name = try c.decode(String.self, forKey: Keys("name"))
        server = try c.decode([ReconcileVector.Server].self, forKey: Keys("server")).map(\.account)
        rows = try c.decode([Row].self, forKey: Keys("rows")).map(\.row)
        read = try c.decode([String].self, forKey: Keys("read"))
    }
}

private struct SignInVector: Decodable {
    let name: String
    let identity: CliProxyIdentity
    let externalID: String
    let rows: [CliProxyRow]
    let row: String?
    let storedExternalID: String?
    let stored: Values?
    let deleted: [String]
    let error: Bool

    init(from decoder: Decoder) throws {
        try requireExactKeys(decoder, [
            "name", "provider", "externalId", "email", "stableId", "workspace", "rows", "row", "storedExternalId",
            "kind", "hidden", "identity", "deleted", "error",
        ])
        let c = try decoder.container(keyedBy: Keys.self)
        name = try c.decode(String.self, forKey: Keys("name"))
        identity = try decodeIdentity(c)
        externalID = try c.decode(String.self, forKey: Keys("externalId"))
        rows = try c.decode([Row].self, forKey: Keys("rows")).map(\.row)
        row = try c.decodeIfPresent(String.self, forKey: Keys("row"))
        storedExternalID = try c.decodeIfPresent(String.self, forKey: Keys("storedExternalId"))
        stored = try c.decodeIfPresent(Values.self, forKey: Keys("identity"))
        deleted = try c.decode([String].self, forKey: Keys("deleted"))
        error = try c.decode(Bool.self, forKey: Keys("error"))
        // Decoded but not compared: the plan has no field for either, storing it does.
        _ = try c.decodeIfPresent(String.self, forKey: Keys("kind"))
        _ = try c.decodeIfPresent(Bool.self, forKey: Keys("hidden"))
    }
}

private struct RestoreVector: Decodable {
    let name: String
    let backup: CliProxyBackupAccount
    let rows: [CliProxyRow]
    let target: CliProxyRestoreTarget

    init(from decoder: Decoder) throws {
        try requireExactKeys(decoder, ["name", "backup", "rows", "row", "leftOut"])
        let c = try decoder.container(keyedBy: Keys.self)
        name = try c.decode(String.self, forKey: Keys("name"))
        backup = try c.decode(Backup.self, forKey: Keys("backup")).account
        rows = try c.decode([Row].self, forKey: Keys("rows")).map(\.row)
        target = CliProxyRestoreTarget(
            row: try c.decodeIfPresent(String.self, forKey: Keys("row")),
            isLeftOut: try c.decode(Bool.self, forKey: Keys("leftOut")))
    }
}

private extension CliProxyRestoreTarget {
    init(row: String?, isLeftOut: Bool) {
        if isLeftOut { self = .leftOut } else { self = row.map { .row($0) } ?? .new }
    }
}

private struct RestoreAllVector: Decodable {
    let name: String
    let backups: [CliProxyBackupAccount]
    let rows: [CliProxyRow]
    let expected: [CliProxyRestoreTarget]

    init(from decoder: Decoder) throws {
        try requireExactKeys(decoder, ["name", "backups", "rows", "expected", "leftOut"])
        let c = try decoder.container(keyedBy: Keys.self)
        name = try c.decode(String.self, forKey: Keys("name"))
        backups = try c.decode([Backup].self, forKey: Keys("backups")).map(\.account)
        rows = try c.decode([Row].self, forKey: Keys("rows")).map(\.row)
        let leftOut = try c.decode([Int].self, forKey: Keys("leftOut"))
        expected = try c.decode([String?].self, forKey: Keys("expected")).enumerated().map { index, row in
            CliProxyRestoreTarget(row: row, isLeftOut: leftOut.contains(index))
        }
    }
}

private struct Backup: Decodable {
    let account: CliProxyBackupAccount

    init(from decoder: Decoder) throws {
        try requireExactKeys(decoder, ["provider", "externalId", "label"])
        let c = try decoder.container(keyedBy: Keys.self)
        account = CliProxyBackupAccount(
            provider: try c.decode(ProviderID.self, forKey: Keys("provider")),
            externalID: try c.decode(String.self, forKey: Keys("externalId")),
            label: try c.decodeIfPresent(String.self, forKey: Keys("label")))
    }
}

private struct PinVector: Decodable {
    let name: String
    let stored: [String]
    let visible: [String]
    let hidden: [String]
    let pin: String?
    let expected: [String]?

    init(from decoder: Decoder) throws {
        try requireExactKeys(decoder, ["name", "stored", "visible", "hidden", "pin", "expected"])
        let c = try decoder.container(keyedBy: Keys.self)
        name = try c.decode(String.self, forKey: Keys("name"))
        stored = try c.decode([String].self, forKey: Keys("stored"))
        visible = try c.decode([String].self, forKey: Keys("visible"))
        hidden = try c.decode([String].self, forKey: Keys("hidden"))
        pin = try c.decodeIfPresent(String.self, forKey: Keys("pin"))
        expected = try c.decodeIfPresent([String].self, forKey: Keys("expected"))
    }
}

private struct NameVector: Decodable {
    struct Entry: Decodable {
        let maskedEmail: String?
        let identity: CliProxyIdentity

        init(from decoder: Decoder) throws {
            try requireExactKeys(decoder, ["provider", "maskedEmail", "workspace", "stableId"])
            let c = try decoder.container(keyedBy: Keys.self)
            maskedEmail = try c.decodeIfPresent(String.self, forKey: Keys("maskedEmail"))
            identity = CliProxyIdentity(
                provider: try c.decode(ProviderID.self, forKey: Keys("provider")), email: nil,
                stableID: try c.decodeIfPresent(String.self, forKey: Keys("stableId")),
                workspace: try c.decodeIfPresent(String.self, forKey: Keys("workspace")))
        }
    }

    let name: String
    let entries: [Entry]
    let suffixes: [String?]

    init(from decoder: Decoder) throws {
        try requireExactKeys(decoder, ["name", "entries", "suffixes"])
        let c = try decoder.container(keyedBy: Keys.self)
        name = try c.decode(String.self, forKey: Keys("name"))
        entries = try c.decode([Entry].self, forKey: Keys("entries"))
        suffixes = try c.decode([String?].self, forKey: Keys("suffixes"))
    }
}
