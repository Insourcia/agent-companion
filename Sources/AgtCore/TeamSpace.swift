import CryptoKit
import Foundation
import GRDB

/// Team space: the card bucket on a team bus, plus a description of the space stored in the bucket
/// itself (key `_espace`): its name and the repositories it tracks. A colleague who joins has nothing to type: they
/// pick the bus and tick "Participer", and the repository rules come from the bucket.
///
/// Reserved bucket keys, all prefixed with `_` (never cards, never matched):
/// - `_espace`: the description (`TeamSpace`), maintained by the active members;
/// - `_membre.<identity>`: the presence of each active member (`TeamPresence`);
/// - `_verif.<identity>`: the test key of "Vérifier l'accès", written, read back, then purged.
public enum TeamKeys {
    public static let space = "_espace"
    public static let presencePrefix = "_membre."
    public static let checkPrefix = "_verif."

    /// A reserved key is never a card: not read as one, not matched, not removed by another member.
    public static func isReserved(_ key: String) -> Bool { key.hasPrefix("_") }

    public static func presence(_ identity: String) -> String { presencePrefix + TeamCard.keyPart(identity) }
    public static func check(_ identity: String) -> String { checkPrefix + TeamCard.keyPart(identity) }

    /// Keys that belong to this member: their cards and their presence. The only ones they are allowed to remove.
    public static func isOwn(_ key: String, identity: String) -> Bool {
        let me = TeamCard.keyPart(identity)
        return key.hasPrefix(me + ".") || key == presence(identity) || key == check(identity)
    }

    /// Owner identity of a card key (`<identity>.<session>`), nil for a reserved key.
    public static func cardOwner(_ key: String) -> String? {
        guard !isReserved(key), let dot = key.firstIndex(of: ".") else { return nil }
        return String(key[..<dot])
    }
}

/// Repository rules: an exact repository URL (`gitlab.com/acme/app`), or a namespace
/// (`gitlab.com/acme`) that tracks every repository of the group, subgroups included.
public enum TeamRules {
    /// At most 200 rules per space: the description must fit in one bucket value.
    public static let maxRules = 200

    /// Rule normalized like a remote URL (`host/path`). nil if unreadable or reduced to the host.
    public static func normalize(_ raw: String) -> String? { TeamRepo.normalize(raw) }

    /// Is the repository covered by the rule? Equality, or a prefix that stops at a segment boundary:
    /// `gitlab.com/acme` covers `gitlab.com/acme/data/ingest`, not `gitlab.com/acme-perso/x`.
    /// Case-insensitive: GitLab and GitHub do not distinguish `Acme` from `acme`.
    public static func matches(_ remote: String, rule: String) -> Bool {
        let r = remote.lowercased(), p = rule.lowercased()
        return r == p || r.hasPrefix(p + "/")
    }

    public static func follows(_ remote: String, rules: [String]) -> Bool { rules.contains { matches(remote, rule: $0) } }

    /// Tracked rules: the space's, plus this Mac's local additions (`team.repos`), without duplicates.
    public static func effective(space: [String], local: [String]) -> [String] {
        var out: [String] = []
        for r in space + local where !out.contains(where: { $0.lowercased() == r.lowercased() }) { out.append(r) }
        return out
    }

    /// Entered rules: normalized, without duplicates. Rejects an unreadable rule or a list that is too long.
    public static func validate(_ raw: [String]) throws -> [String] {
        var out: [String] = []
        for r in raw {
            let t = r.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { continue }
            guard let n = normalize(t) else { throw AgtError.invalid(L(format: "unreadable repository rule: %@ (expected host/group or repository URL)", t)) }
            if !out.contains(where: { $0.lowercased() == n.lowercased() }) { out.append(n) }
        }
        guard out.count <= maxRules else { throw AgtError.invalid(L(format: "%lld rules: %lld at most", out.count, maxRules)) }
        return out
    }

    /// Namespace suggested from the user's known repositories.
    public struct Proposal: Codable, Sendable, Equatable, Identifiable {
        public var id: String { rule }
        /// `gitlab.com/acme/data`.
        public var rule: String
        public var host: String
        /// Path under the host: `acme/data`.
        public var path: String
        /// 1 for a top-level group, 2 for a subgroup…
        public var depth: Int
        /// Known repositories covered by this rule.
        public var repos: [String]
    }

    /// Groups and subgroups of the known repositories: every namespace that contains at least one repository, with its
    /// repositories, sorted by host then by path. A repository placed directly under the host has no namespace.
    public static func proposals(_ repos: [String]) -> [Proposal] {
        var byRule: [String: Proposal] = [:]
        for repo in Set(repos) {
            let parts = repo.split(separator: "/").map(String.init)
            guard parts.count >= 3 else { continue }
            for depth in 1..<(parts.count - 1) {
                let path = parts[1...depth].joined(separator: "/")
                let rule = "\(parts[0])/\(path)"
                byRule[rule, default: Proposal(rule: rule, host: parts[0], path: path, depth: depth, repos: [])].repos.append(repo)
            }
        }
        return byRule.values.map { var p = $0; p.repos.sort(); return p }
            .sorted { ($0.host, $0.path) < ($1.host, $1.path) }
    }
}

/// Description of the space, under the `_espace` key of the bucket.
public struct TeamSpace: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public var v: Int
    public var name: String
    /// Repository rules (`TeamRules`).
    public var repos: [String]
    /// Identities on the bus (`BUS_ID`): that is what signs a bus access; the app shows the member's display name.
    public var createdBy: String
    public var createdAt: Int64
    public var updatedBy: String
    public var updatedAt: Int64
    /// Edit number, +1 on each edit (never on maintenance). If the entry expired and was then recreated
    /// from an older copy, the member who has a newer edit of the same space puts it back.
    public var edition: Int

    enum CodingKeys: String, CodingKey {
        case v, name, repos, edition
        case createdBy = "created_by", createdAt = "created_at", updatedBy = "updated_by", updatedAt = "updated_at"
    }

    public init(name: String, repos: [String], by: String, at: Int64) {
        v = Self.currentVersion; self.name = name; self.repos = repos
        createdBy = by; createdAt = at; updatedBy = by; updatedAt = at; edition = 1
    }

    /// Same space (same creation), whatever the edit.
    public func sameSpace(_ o: TeamSpace) -> Bool { createdAt == o.createdAt && createdBy == o.createdBy }

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }

    /// Description read from the bucket; nil if it is not in a known format (future version, foreign value).
    public static func decode(_ data: Data) -> TeamSpace? {
        guard let s = try? JSONDecoder().decode(TeamSpace.self, from: data), s.v == currentVersion, !s.name.isEmpty else { return nil }
        return s
    }

    /// Entered name and rules: a one-line name (60 characters), at least one rule.
    public static func validate(name: String, repos: [String]) throws -> (name: String, repos: [String]) {
        let n = oneLine(name, max: 60)
        guard !n.isEmpty else { throw AgtError.invalid(L("space name expected")) }
        let r = try TeamRules.validate(repos)
        guard !r.isEmpty else { throw AgtError.invalid(L("at least one repository rule expected (host/group or repository URL)")) }
        return (n, r)
    }
}

/// Presence of an active member, under the key `_membre.<identity>`.
public struct TeamPresence: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public var v: Int
    public var person: String
    public var name: String
    /// The member's app version: tells who needs to update when the format changes.
    public var version: String
    public var cards: Int
    public var updatedAt: Int64

    enum CodingKeys: String, CodingKey { case v, person, name, version, cards, updatedAt = "updated_at" }

    public init(person: String, name: String, version: String, cards: Int, updatedAt: Int64) {
        v = Self.currentVersion; self.person = TeamCard.keyPart(person); self.name = name; self.version = version
        self.cards = cards; self.updatedAt = updatedAt
    }

    public var key: String { TeamKeys.presence(person) }

    /// Republished every 6 h (the bucket deletes after 72 h), on a name or version change, and when the
    /// number of cards changes, at most once every half hour.
    public static let refreshMs: Int64 = 6 * 3_600_000
    public static let cardsChangeMs: Int64 = 30 * 60_000

    /// Fingerprint without the date or the number of cards.
    public var identityHash: String {
        SHA256.hash(data: Data("\(v)|\(person)|\(name)|\(version)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func shouldPublish(_ p: TeamPresence, published: (hash: String, cards: Int, at: Int64)?, now: Int64) -> Bool {
        guard let pub = published else { return true }
        if pub.hash != p.identityHash || now - pub.at >= refreshMs { return true }
        return pub.cards != p.cards && now - pub.at >= cardsChangeMs
    }

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }

    public static func decode(_ data: Data) -> TeamPresence? {
        guard let p = try? JSONDecoder().decode(TeamPresence.self, from: data), p.v == currentVersion, !p.person.isEmpty else { return nil }
        return p
    }
}

/// A member as the app shows them: name, last seen, current cards.
public struct TeamMember: Codable, Sendable, Equatable, Identifiable {
    public var id: String { person }
    public var person: String
    public var name: String
    /// Last trace (presence or card), rounded to five minutes: the current state, not a timesheet.
    public var lastSeen: Int64?
    public var cards: Int
    public var version: String?
    public var me: Bool

    enum CodingKeys: String, CodingKey { case person, name, cards, version, me, lastSeen = "last_seen" }

    public init(person: String, name: String, lastSeen: Int64?, cards: Int, version: String?, me: Bool) {
        self.person = person; self.name = name; self.lastSeen = lastSeen; self.cards = cards; self.version = version; self.me = me
    }

    /// Members according to the bucket keys: those with a presence, plus those publishing cards without a presence
    /// (an app version from before spaces). The number of cards comes from the keys, the last trace from the
    /// presence and the known cards. Self first, then by name.
    public static func list(keys: [String], presence: [TeamPresence], cards: [TeamCard], me: String) -> [TeamMember] {
        let meKey = TeamCard.keyPart(me)
        var counts: [String: Int] = [:]
        for k in keys { if let o = TeamKeys.cardOwner(k) { counts[o, default: 0] += 1 } }
        var seen: [String: Int64] = [:], names: [String: String] = [:]
        for c in cards {
            seen[c.person] = max(seen[c.person] ?? 0, c.updatedAt)
            if names[c.person] == nil, !c.name.isEmpty { names[c.person] = c.name }
        }
        var out: [String: TeamMember] = [:]
        for p in presence {
            let last = max(p.updatedAt, seen[p.person] ?? 0)
            out[p.person] = TeamMember(person: p.person, name: p.name.isEmpty ? p.person : p.name, lastSeen: round5(last),
                                       cards: counts[p.person] ?? 0, version: p.version, me: p.person == meKey)
        }
        for (person, n) in counts where out[person] == nil {
            out[person] = TeamMember(person: person, name: names[person] ?? person, lastSeen: seen[person].map(round5),
                                     cards: n, version: nil, me: person == meKey)
        }
        return out.values.sorted { ($0.me ? 0 : 1, $0.name.lowercased()) < ($1.me ? 0 : 1, $1.name.lowercased()) }
    }

    static func round5(_ ms: Int64) -> Int64 { ms - ms % 300_000 }
}

/// The space as the app and `agco team space` show it (the daemon's `team.space` method).
public struct TeamSpaceView: Codable, Sendable, Equatable {
    /// `sans_bus`, `seau_absent`, `sans_espace`, `illisible`, `pret`, `injoignable`.
    public var state: String
    public var detail: String?
    public var bus: String?
    public var bucket: String
    public var identity: String?
    public var space: TeamSpace?
    public var revision: UInt64?
    public var writtenAt: Int64?
    public var members: [TeamMember]
    public var me: Me

    public struct Me: Codable, Sendable, Equatable {
        public var enabled: Bool
        public var name: String
        /// Publication status (`desactive`, `sans_bus`, `seau_absent`, `injoignable`, `actif`).
        public var status: String
        public var published: Int
        /// This Mac's additions (`team.repos`).
        public var localRules: [String]
        /// All tracked rules: the space's rules that this Mac tracks, plus the additions.
        public var rules: [String]
        /// Space rules this Mac does not track yet: added by someone else, they await approval here.
        public var pendingRules: [String]?

        enum CodingKeys: String, CodingKey {
            case enabled, name, status, published, rules, localRules = "local_rules", pendingRules = "pending_rules"
        }

        public init(enabled: Bool, name: String, status: String, published: Int, localRules: [String], rules: [String]) {
            self.enabled = enabled; self.name = name; self.status = status; self.published = published
            self.localRules = localRules; self.rules = rules
        }
    }

    enum CodingKeys: String, CodingKey {
        case state, detail, bus, bucket, identity, space, revision, members, me, writtenAt = "written_at"
    }

    public init(state: String, bucket: String, me: Me) {
        self.state = state; self.bucket = bucket; self.me = me; members = []
    }

    /// Display name of an identity, according to the members (otherwise the identity itself).
    public func displayName(_ identity: String) -> String {
        members.first { $0.person == TeamCard.keyPart(identity) }?.name ?? identity
    }
}

/// Bucket entry: exact value, revision (stream sequence) and write date, from which the maximum age is counted.
public struct TeamKVEntry: Sendable, Equatable {
    public var key: String
    public var value: Data
    public var revision: UInt64
    public var writtenAt: Int64
    public init(key: String, value: Data, revision: UInt64, writtenAt: Int64) {
        self.key = key; self.value = value; self.revision = revision; self.writtenAt = writtenAt
    }
}

public enum TeamKVError: Error, Equatable, CustomStringConvertible {
    /// Conditional write refused: the key already exists (create) or has changed since the revision read (update).
    case conflict(String)
    public var description: String {
        switch self { case .conflict(let k): return L(format: "%@ changed between the read and the write", k) }
    }
}

/// What space maintenance needs from a bucket; `TeamKV` (`nats` client) implements it, the tests simulate it.
public protocol TeamKVStore {
    /// Latest value of a key, nil if it is absent, expired or deleted.
    func entry(_ key: String) throws -> TeamKVEntry?
    /// Writes only if the key does not exist; `TeamKVError.conflict` otherwise.
    func create(_ key: String, _ value: Data) throws
    /// Writes only if the latest revision is still `revision`; `TeamKVError.conflict` otherwise.
    func update(_ key: String, _ value: Data, revision: UInt64) throws
    /// Is this Mac allowed to write the `_espace` description? On a space team, only an admin.
    var writesSpace: Bool { get }
}

public extension TeamKVStore {
    var writesSpace: Bool { true }
}

/// Maintenance of `_espace` by each active member, during the daemon's read pass (every two minutes).
///
/// The bucket deletes every entry after 72 h, the description included. When it is more than 24 h old, a member
/// rewrites it identically, byte for byte, with a conditional write on the revision read: if another
/// member modified (or already refreshed) it in the meantime, the write is refused and the bucket's version stays.
/// A member who is behind can therefore never undo a change.
///
/// If it has disappeared (nobody online for 72 h), the first member to come back recreates it from their local
/// copy, with a conditional create: only one succeeds. If the recreated copy was older than another
/// member's (same space, lower edit), that member puts theirs back, again with a conditional write.
public enum TeamSpaceKeeper {
    public static let refreshAfterMs: Int64 = 24 * 3_600_000

    public enum Action: String, Sendable, Equatable {
        /// Nothing to do, or nothing in the bucket nor in a local copy.
        case none
        /// Rewritten identically (more than 24 h old).
        case refreshed
        /// Recreated from the local copy (it had expired).
        case recreated
        /// Replaced with the local copy, a newer edit of the same space.
        case restored
        /// Another member wrote first: their version is kept.
        case lostRace
    }

    public struct Outcome: Sendable, Equatable {
        /// Latest known bucket entry after maintenance.
        public var entry: TeamKVEntry?
        public var space: TeamSpace?
        public var action: Action
    }

    public static func maintain(_ store: TeamKVStore, cached: Data?, now: Int64) throws -> Outcome {
        let key = TeamKeys.space
        // Without the right to write it, this Mac only reads it: those who have that right maintain it.
        guard store.writesSpace else {
            let e = try store.entry(key)
            return Outcome(entry: e, space: e.flatMap { TeamSpace.decode($0.value) }, action: .none)
        }
        let local = cached.flatMap(TeamSpace.decode)
        if let e = try store.entry(key) {
            let remote = TeamSpace.decode(e.value)
            if let local, let remote, local.sameSpace(remote), local.edition > remote.edition, let cached {
                return try write(store, cached, revision: e.revision, action: .restored)
            }
            if now - e.writtenAt >= refreshAfterMs {
                return try write(store, e.value, revision: e.revision, action: .refreshed)
            }
            return Outcome(entry: e, space: remote, action: .none)
        }
        guard let cached, local != nil else { return Outcome(entry: nil, space: nil, action: .none) }
        do {
            try store.create(key, cached)
        } catch TeamKVError.conflict {
            return try reread(store, action: .lostRace)
        }
        return try reread(store, action: .recreated)
    }

    static func write(_ store: TeamKVStore, _ value: Data, revision: UInt64, action: Action) throws -> Outcome {
        do {
            try store.update(TeamKeys.space, value, revision: revision)
        } catch TeamKVError.conflict {
            return try reread(store, action: .lostRace)
        }
        return try reread(store, action: action)
    }

    static func reread(_ store: TeamKVStore, action: Action) throws -> Outcome {
        let e = try store.entry(TeamKeys.space)
        return Outcome(entry: e, space: e.flatMap { TeamSpace.decode($0.value) }, action: action)
    }
}

/// Local copy of the description, per bus and per bucket (`team.space.cache` setting): the description is
/// recreated from it if it expired from the bucket, and the rules come from it while the bus does not answer.
/// Never reused on another bus or another bucket.
public struct TeamSpaceCache: Codable, Sendable, Equatable {
    public static let settingKey = "team.space.cache"
    public var bus: String
    public var bucket: String
    /// Exact value, as read from the bucket.
    public var value: String
    public var revision: UInt64

    public init(bus: String, bucket: String, value: String, revision: UInt64) {
        self.bus = bus; self.bucket = bucket; self.value = value; self.revision = revision
    }

    public var space: TeamSpace? { TeamSpace.decode(Data(value.utf8)) }

    public static func load(_ db: Database, bus: String, bucket: String) throws -> TeamSpaceCache? {
        guard let raw = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [settingKey]),
              let c = try? JSONDecoder().decode(TeamSpaceCache.self, from: Data(raw.utf8)), c.bus == bus, c.bucket == bucket else { return nil }
        return c
    }

    public func save(_ db: Database) throws {
        let data = try JSONEncoder().encode(self)
        try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       arguments: [Self.settingKey, String(decoding: data, as: UTF8.self)])
    }
}

/// Space rules this Mac has agreed to track (`team.space.accepted` setting), per bus and per bucket.
///
/// On a plaintext team bus, anyone who writes to the bucket can change `_espace`. Rules someone else adds there
/// are therefore not tracked automatically: otherwise, a colleague could make this Mac publish cards for repositories
/// outside the team. This Mac tracks the rules of the space as it joined, created or modified it itself, and those
/// accepted since in the settings. On a space team, the description is only read when signed by an admin: it
/// is tracked as is, and this setting is not used.
public struct TeamSpaceAccepted: Codable, Sendable, Equatable {
    public static let settingKey = "team.space.accepted"
    public var bus: String
    public var bucket: String
    public var rules: [String]

    public init(bus: String, bucket: String, rules: [String]) {
        self.bus = bus; self.bucket = bucket; self.rules = rules
    }

    public static func load(_ db: Database, bus: String, bucket: String) throws -> TeamSpaceAccepted? {
        guard let raw = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [settingKey]),
              let a = try? JSONDecoder().decode(TeamSpaceAccepted.self, from: Data(raw.utf8)), a.bus == bus, a.bucket == bucket else { return nil }
        return a
    }

    public func save(_ db: Database) throws {
        let data = try JSONEncoder().encode(self)
        try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       arguments: [Self.settingKey, String(decoding: data, as: UTF8.self)])
    }

    /// Splits the space's rules into those this Mac tracks and those awaiting its approval. A rule is
    /// tracked if it was accepted, or if a broader accepted rule covers it: narrowing widens nothing.
    public static func split(_ space: [String], accepted: [String]) -> (followed: [String], pending: [String]) {
        var followed: [String] = [], pending: [String] = []
        for r in space {
            if accepted.contains(where: { TeamRules.matches(r, rule: $0) }) { followed.append(r) } else { pending.append(r) }
        }
        return (followed, pending)
    }
}

/// Result of "Vérifier l'accès" (check access): write, read back and purge of a test key, plus the bucket configuration.
public struct TeamAccessCheck: Codable, Sendable, Equatable {
    public var write: Bool
    public var read: Bool
    public var cleaned: Bool
    /// Write-then-read round trip, in milliseconds.
    public var latencyMs: Int?
    public var error: String?
    public var ttlHours: Double?
    public var history: Int?

    enum CodingKeys: String, CodingKey {
        case write, read, cleaned, error, history
        case latencyMs = "latency_ms", ttlHours = "ttl_hours"
    }

    public init(write: Bool, read: Bool, cleaned: Bool, latencyMs: Int?, error: String?, ttlHours: Double?, history: Int?) {
        self.write = write; self.read = read; self.cleaned = cleaned; self.latencyMs = latencyMs; self.error = error
        self.ttlHours = ttlHours; self.history = history
    }

    public var ok: Bool { write && read && error == nil }
}
