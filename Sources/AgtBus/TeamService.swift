import AgtCore
import Foundation
import GRDB

/// The daemon's team module, "observe" stage: every minute, publishes to
/// the bucket the card of each eligible session (on change, at most once a minute, and every 6 h
/// to stay well clear of the TTL), removes those that should no longer be there, reads colleagues' cards every
/// two minutes, and records matches in `team_matches`. Nothing is displayed or notified.
///
/// Team space (`TeamSpace`): the description stored under `_espace` says which repositories the team follows; the daemon
/// maintains it (`TeamSpaceKeeper`) and publishes its presence (`_membre.<identité>`) while the team is enabled.
///
/// Safeguards: disabled by default (`team.enabled`); only followed repositories publish; a private session does not
/// publish; the bucket is never created automatically (space creation, on request); a member only removes
/// their own keys.
public final class TeamService: @unchecked Sendable {
    public static let defaultBucket = "agco-equipe"

    public struct Status: Codable, Sendable, Equatable {
        /// `desactive`, `sans_bus`, `seau_absent`, `injoignable`, `actif`.
        public var state: String
        public var detail: String?
        public var bus: String?
        public var bucket: String
        public var identity: String?
        public var published: Int
        public var colleagues: Int
        public var lastSync: Int64?
        /// Name of the space, if it is described in the bucket.
        public var space: String? = nil
        /// Rules followed: those of the space this Mac follows, plus its additions.
        public var rules: [String] = []
        /// Space rules waiting for approval on this Mac (`TeamSpaceAccepted`).
        public var pending: [String]? = nil
    }

    let db: DatabasePool
    let natsPath: String
    public let bucket: String
    /// Bus carrying the bucket, per the `team.bus` setting (nil: no usable bus).
    public var resolveBus: (TeamSettings) -> BusConfig? = { _ in nil }
    /// Encrypted channel of a space team bus (`BusConfig.space`).
    public var spaceChannel: (BusConfig) -> SpaceChannel? = { _ in nil }
    /// Card store of a peer-to-peer team bus (`BusConfig.peer`): snapshots exchanged through the node.
    public var peerStore: (BusConfig) -> (any TeamCardStore)? = { _ in nil }
    /// Repository of a folder; replaceable in tests.
    public var repoInfo: (String) -> TeamRepoInfo? = { TeamGit.info(cwd: $0) }
    public var onChange: ([String]) -> Void = { _ in }

    let q = DispatchQueue(label: "agco.team")
    private var timer: DispatchSourceTimer?
    private var repoCache: [String: (info: TeamRepoInfo?, at: Int64)] = [:]
    private var others: [TeamCard] = []
    private var lastFetch: Int64 = 0
    private var status: Status
    /// Read outside the service queue (`team.space` method): protected by a lock rather than by the queue, so as
    /// not to wait for a pass to finish.
    private let lock = NSLock()
    private var knownSpace: (bus: String, space: TeamSpace)?
    private var othersSnapshot: [TeamCard] = []
    static let repoCacheMs: Int64 = 10 * 60_000
    static let fetchEveryMs: Int64 = 2 * 60_000
    static let presenceKey = "team.presence"

    public init(db: DatabasePool, natsPath: String, bucket: String = TeamService.defaultBucket) {
        self.db = db
        self.natsPath = natsPath
        self.bucket = bucket
        status = Status(state: "desactive", bucket: bucket, published: 0, colleagues: 0)
    }

    public func start() {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 20, repeating: 60)
        t.setEventHandler { [weak self] in self?.tickLogged() }
        t.resume()
        timer = t
    }

    /// Settings changed: run a pass right away (enabling, removing a repository, session made private).
    public func refresh() { q.async { self.lastFetch = 0; self.tickLogged() } }

    public func currentStatus() -> Status { q.sync { status } }

    private func tickLogged() {
        do { try tick(now: nowMs()) } catch {
            AgtLog.shared.error("équipe : \(error)")
        }
    }

    /// Card bus: the chosen bus if it is active, otherwise the first space team, otherwise the first active
    /// team bus, otherwise the first peer-to-peer team (its cards go Mac to Mac, `peerStore`). Never the local bus
    /// unless chosen.
    public static func pickBus(_ active: [BusConfig], chosen: String?) -> BusConfig? {
        if let name = chosen, let c = active.first(where: { $0.name == name }) { return c }
        return active.first { $0.space != nil } ?? active.first { !$0.local && $0.peer == nil } ?? active.first { $0.peer != nil }
    }

    /// State of the card feature when a peer-to-peer team has no card store (node not started).
    public static let peerOnlyState = "peer_only"

    static func peerOnlyDetail(_ c: BusConfig) -> String {
        L(format: "team %@ is peer to peer and its node is not running: cards are exchanged once it starts", c.peer?.teamName ?? c.label)
    }

    /// Card bucket of a bus: plaintext for a team bus, encrypted for a space team. Never a
    /// plaintext fallback on a space team's bucket.
    func kv(_ c: BusConfig) throws -> any TeamCardStore {
        if c.peer != nil {
            guard let s = peerStore(c) else { throw AgtError.refused(Self.peerOnlyDetail(c)) }
            return s
        }
        guard c.space != nil else { return TeamKV(nats: natsPath, conn: c.conn, bucket: bucket) }
        guard let ch = spaceChannel(c) else { throw AgtError.refused(L(format: "space team %@: encrypted channel unavailable", c.label)) }
        return SpaceKV(nats: natsPath, conn: c.conn, channel: ch)
    }

    func bucketName(_ c: BusConfig) -> String { c.peer != nil ? "pair-a-pair" : c.space != nil ? SpaceChannel.cardsBucket : bucket }

    private func setStatus(_ s: Status) {
        if s.state != status.state { AgtLog.shared.info("équipe : \(s.state)\(s.detail.map { " (\($0))" } ?? "")") }
        status = s
    }

    // MARK: Passage

    /// One full pass. Called on the service queue (or directly by tests).
    public func tick(now: Int64) throws {
        let settings = try db.read { try TeamSettings.load($0) }
        var st = Status(state: "actif", bucket: bucket, published: 0, colleagues: 0, lastSync: status.lastSync)
        guard settings.enabled else {
            try withdrawAll(settings: settings)
            st.state = "desactive"
            setStatus(st)
            return
        }
        guard let c = resolveBus(settings) else {
            st.state = "sans_bus"
            st.detail = settings.bus.map { L(format: "bus %@ not found or inactive", $0) } ?? L("no team bus enabled")
            setStatus(st)
            return
        }
        st.bus = c.name; st.identity = c.identity; st.bucket = bucketName(c)
        guard c.peer == nil || peerStore(c) != nil else {
            st.state = Self.peerOnlyState
            st.detail = Self.peerOnlyDetail(c)
            setStatus(st)
            return
        }
        let store = try kv(c)
        let (exists, err) = store.bucketState()
        guard exists else {
            st.state = err == nil ? "seau_absent" : "injoignable"
            st.detail = err ?? L(format: "bucket %@ missing from bus %@: choose the tracked repositories (Settings › Team, Features tab)", store.bucket, c.name)
            setStatus(st)
            return
        }

        // The space first: a member who just joined publishes the space's repositories in this very pass.
        let fetchDue = now - lastFetch >= Self.fetchEveryMs
        if fetchDue { maintainSpace(store, bus: c, now: now, status: &st) }
        let space = try spaceRules(bus: c)
        st.space = space?.name
        let fromSpace = try followedRules(space, bus: c, signed: store.spaceSignedByAdmin, adopt: true)
        st.rules = TeamRules.effective(space: fromSpace.followed, local: settings.repos)
        st.pending = fromSpace.pending.isEmpty ? nil : fromSpace.pending

        let mine = try publish(settings: settings, rules: st.rules, bus: c, store: store, now: now, status: &st)
        if fetchDue {
            do {
                others = try fetchOthers(store, me: c.identity, now: now)
                lastFetch = now
                lock.withLock { othersSnapshot = others }
            } catch {
                st.state = "injoignable"; st.detail = "\(error)"
            }
        }
        publishPresence(settings: settings, bus: c, store: store, cards: st.published, now: now, status: &st)
        st.colleagues = Set(others.map(\.person)).count
        let matches = TeamMatcher.matchAll(mine: mine, others: others)
        try db.write { db in
            try TeamMatchStore.record(db, matches, now: now)
            try TeamMatchStore.prune(db, now: now)
        }
        if st.state == "actif" { st.lastSync = now }
        setStatus(st)
        if !matches.isEmpty { onChange(["team_matches"]) }
    }

    /// Maintenance of `_espace` (`TeamSpaceKeeper`) and an up-to-date local copy.
    private func maintainSpace(_ store: any TeamCardStore, bus c: BusConfig, now: Int64, status st: inout Status) {
        do {
            let cached = try db.read { try TeamSpaceCache.load($0, bus: c.name, bucket: bucketName(c)) }
            let o = try TeamSpaceKeeper.maintain(store, cached: cached.map { Data($0.value.utf8) }, now: now)
            if o.action != .none { AgtLog.shared.info("équipe : description de l'espace \(o.action.rawValue) (bus \(c.name))") }
            // A description in an unknown format (future version) does not overwrite the local copy.
            if let e = o.entry, o.space != nil { try remember(e, bus: c) }
        } catch {
            st.state = "injoignable"; st.detail = (error as? AgtError)?.message ?? "\(error)"
        }
    }

    /// Keeps the last description read: in memory for the rules, and as a local copy to recreate it.
    private func remember(_ e: TeamKVEntry, bus c: BusConfig) throws {
        guard let space = TeamSpace.decode(e.value) else { return }
        let cache = TeamSpaceCache(bus: c.name, bucket: bucketName(c), value: String(decoding: e.value, as: UTF8.self), revision: e.revision)
        // Written only when it changes: the read comes back every two minutes.
        if try db.read({ try TeamSpaceCache.load($0, bus: c.name, bucket: bucketName(c)) }) != cache {
            try db.write { try cache.save($0) }
        }
        lock.withLock { knownSpace = (c.name, space) }
    }

    /// Space rules this Mac follows, and those waiting for its approval. A description signed by an admin
    /// (space team) is followed as is. On a plaintext bus, where anyone writing to the bucket can
    /// change it, this Mac follows the rules it accepted (`TeamSpaceAccepted`). `adopt`: on first encountering
    /// a space (this Mac just joined it), its current rules are accepted.
    func followedRules(_ space: TeamSpace?, bus c: BusConfig, signed: Bool, adopt: Bool) throws -> (followed: [String], pending: [String]) {
        guard let space else { return ([], []) }
        if signed { return (space.repos, []) }
        if let a = try db.read({ try TeamSpaceAccepted.load($0, bus: c.name, bucket: bucketName(c)) }) {
            return TeamSpaceAccepted.split(space.repos, accepted: a.rules)
        }
        if adopt { try accept(space.repos, bus: c) }
        return (space.repos, [])
    }

    private func accept(_ rules: [String], bus c: BusConfig) throws {
        let a = TeamSpaceAccepted(bus: c.name, bucket: bucketName(c), rules: rules)
        try db.write { try a.save($0) }
    }

    /// Agrees to follow the space's current rules (settings button, after someone else added some).
    @discardableResult
    public func acceptSpaceRules() throws -> [String] {
        let (c, store) = try target()
        guard let e = try store.entry(TeamKeys.space), let s = TeamSpace.decode(e.value) else {
            throw AgtError.notFound(L(format: "no readable space in bucket %@ of bus %@", store.bucket, c.name))
        }
        try accept(s.repos, bus: c)
        try remember(e, bus: c)
        AgtLog.shared.info("équipe : règles de l'espace acceptées sur ce Mac (\(s.repos.count))")
        return s.repos
    }

    /// Known description for this bus: the last one read, otherwise the local copy (bus unreachable, daemon restarted).
    func spaceRules(bus c: BusConfig) throws -> TeamSpace? {
        if let k = lock.withLock({ knownSpace }), k.bus == c.name { return k.space }
        return try db.read { try TeamSpaceCache.load($0, bus: c.name, bucket: bucketName(c)) }?.space
    }

    // MARK: Cartes

    /// Cards of its eligible sessions, in followed repositories (`rules`), excluding private sessions.
    public func cards(settings: TeamSettings, rules: [String], identity: String, now: Int64, inputs: [TeamCardInput]) -> [String: TeamCard] {
        var out: [String: TeamCard] = [:]
        let discreet = Set(settings.discreet)
        for i in inputs where TeamCards.eligible(i, now: now) && !discreet.contains(i.session) {
            guard let repo = repo(for: i, now: now), TeamRules.follows(repo.remote, rules: rules) else { continue }
            out[i.session] = TeamCards.build(i, repo: repo, person: identity, name: settings.name, now: now)
        }
        return out
    }

    /// Repository of a session: the first of its folders (live process, session, project) that is in a repository.
    func repo(for i: TeamCardInput, now: Int64) -> TeamRepoInfo? {
        for cwd in i.cwds { if let r = repo(cwd, now: now) { return r } }
        return nil
    }

    func repo(_ cwd: String, now: Int64) -> TeamRepoInfo? {
        if let c = repoCache[cwd], now - c.at < Self.repoCacheMs { return c.info }
        let info = repoInfo(cwd)
        repoCache[cwd] = (info, now)
        return info
    }

    private func publish(settings: TeamSettings, rules: [String], bus c: BusConfig, store: any TeamCardStore, now: Int64,
                         status st: inout Status) throws -> [TeamCard] {
        let published = try db.read { db in
            try Row.fetchAll(db, sql: "SELECT session_id, bus, key, hash, published_at FROM team_published").map {
                (session: $0["session_id"] as String, bus: $0["bus"] as String, key: $0["key"] as String,
                 hash: $0["hash"] as String, at: $0["published_at"] as Int64)
            }
        }
        let bySession = Dictionary(published.map { ($0.session, $0) }, uniquingKeysWith: { a, _ in a })
        let inputs = try db.read { try TeamCards.inputs($0, now: now, alsoSessions: published.map(\.session)) }
        let cards = cards(settings: settings, rules: rules, identity: c.identity, now: now, inputs: inputs)
        for i in inputs {
            // A card published on another bus (setting changed) is no longer tracked here: the TTL erases it there.
            let prev = bySession[i.session].flatMap { $0.bus == c.name ? $0 : nil }
            let card = cards[i.session]
            switch TeamPublish.decide(card: card, publishedHash: prev?.hash, publishedAt: prev?.at, now: now) {
            case .keep: break
            case .put:
                guard let card else { break }
                do {
                    try store.put(card.key, try card.encoded())
                    // Identity changed on the bus: this card's old key is no longer used.
                    if let old = prev?.key, old != card.key, !TeamKeys.isReserved(old) { try? store.delete(old) }
                    try db.write { db in
                        try db.execute(sql: """
                            INSERT INTO team_published(session_id, bus, key, hash, published_at) VALUES(?,?,?,?,?)
                            ON CONFLICT(session_id) DO UPDATE SET bus=excluded.bus, key=excluded.key, hash=excluded.hash, published_at=excluded.published_at
                            """, arguments: [i.session, c.name, card.key, card.contentHash, now])
                    }
                } catch {
                    st.state = "injoignable"; st.detail = "\(error)"
                }
            case .delete:
                guard let prev else { break }
                do {
                    if !TeamKeys.isReserved(prev.key) { try store.delete(prev.key) }
                    try db.write { try $0.execute(sql: "DELETE FROM team_published WHERE session_id=?", arguments: [i.session]) }
                } catch {
                    st.state = "injoignable"; st.detail = "\(error)"
                }
            }
        }
        // Rows from another bus: forgotten, their card expires on its own.
        try db.write { try $0.execute(sql: "DELETE FROM team_published WHERE bus != ?", arguments: [c.name]) }
        st.published = try db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM team_published") ?? 0 }
        return Array(cards.values)
    }

    /// Colleagues' cards: every key in the bucket that is neither one's own nor reserved (`_espace`,
    /// `_membre.…`, `_verif.…`), still being refreshed.
    func fetchOthers(_ store: any TeamCardStore, me: String, now: Int64) throws -> [TeamCard] {
        let prefix = TeamCard.keyPart(me) + "."
        var out: [TeamCard] = []
        for (k, text) in try store.all() where !k.hasPrefix(prefix) && !TeamKeys.isReserved(k) {
            guard let card = TeamCard.decode(text), card.key == k,
                  now - card.updatedAt < TeamCards.staleMs else { continue }
            out.append(card)
        }
        return out
    }

    // MARK: Presence

    struct PresenceRecord: Codable {
        var bus: String
        var key: String
        var hash: String
        var cards: Int
        var at: Int64
    }

    private func presenceRecord() throws -> PresenceRecord? {
        try db.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [Self.presenceKey])
                .flatMap { try? JSONDecoder().decode(PresenceRecord.self, from: Data($0.utf8)) }
        }
    }

    private func savePresenceRecord(_ r: PresenceRecord?) throws {
        try db.write { db in
            if let r {
                let v = String(decoding: try JSONEncoder().encode(r), as: UTF8.self)
                try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                               arguments: [Self.presenceKey, v])
            } else {
                try db.execute(sql: "DELETE FROM settings WHERE key=?", arguments: [Self.presenceKey])
            }
        }
    }

    /// `_membre.<identité>` presence: on enabling, every 6 h, on a name or version change, and when
    /// the number of cards changes (at most once every half hour).
    private func publishPresence(settings: TeamSettings, bus c: BusConfig, store: any TeamCardStore, cards: Int, now: Int64, status st: inout Status) {
        let p = TeamPresence(person: c.identity, name: settings.name.isEmpty ? c.identity : settings.name,
                             version: AgtIdentity.version, cards: cards, updatedAt: now)
        do {
            let rec = try presenceRecord()
            let prev = rec.flatMap { $0.bus == c.name && $0.key == p.key ? (hash: $0.hash, cards: $0.cards, at: $0.at) : nil }
            guard TeamPresence.shouldPublish(p, published: prev, now: now) else { return }
            try store.put(p.key, try p.encoded())
            try savePresenceRecord(PresenceRecord(bus: c.name, key: p.key, hash: p.identityHash, cards: cards, at: now))
        } catch {
            st.state = "injoignable"; st.detail = (error as? AgtError)?.message ?? "\(error)"
        }
    }

    /// Team disabled: its cards and presence leave the bucket (best effort; the TTL does the rest if the bus does not
    /// respond). Only its own keys: never `_espace`, never another member's key.
    private func withdrawAll(settings: TeamSettings) throws {
        let rows = try db.read { try Row.fetchAll($0, sql: "SELECT session_id, bus, key FROM team_published") }
        let presence = try presenceRecord()
        guard !rows.isEmpty || presence != nil else { return }
        let c = resolveBus(settings)
        if let c, let store = try? kv(c) {
            for r in rows {
                let bus: String = r["bus"], key: String = r["key"]
                if c.name == bus, TeamKeys.isOwn(key, identity: c.identity), !TeamKeys.isReserved(key) { try? store.delete(key) }
            }
            if let p = presence, p.bus == c.name, p.key == TeamKeys.presence(c.identity) { try? store.delete(p.key) }
        }
        try db.write { try $0.execute(sql: "DELETE FROM team_published") }
        try savePresenceRecord(nil)
        others = []
        lock.withLock { othersSnapshot = [] }
        AgtLog.shared.info("équipe désactivée : \(rows.count) carte(s) et la présence retirées du seau")
    }

    // MARK: Daemon methods

    /// What a session's card would be, and why it would not be sent: to review before the first send.
    public func preview(session id: String, now: Int64 = nowMs()) throws -> (card: TeamCard?, reasons: [String]) {
        let settings = try db.read { try TeamSettings.load($0) }
        guard let i = try db.read({ try TeamCards.inputs($0, now: now, alsoSessions: [id]) }).first(where: { $0.session == id }) else {
            throw AgtError.notFound(L(format: "unknown session %@", id))
        }
        let c = resolveBus(settings)
        let identity = c?.identity ?? BusService.defaultIdentity
        var reasons: [String] = []
        if !settings.enabled { reasons.append(L("the team is turned off")) }
        if settings.discreet.contains(id) { reasons.append(L("discreet session")) }
        if !TeamCards.eligible(i, now: now) { reasons.append(L("session neither live nor active in the last 12 h")) }
        guard let repo = q.sync(execute: { self.repo(for: i, now: now) }) else {
            let dirs = i.cwds.isEmpty ? L("no known folder") : i.cwds.joined(separator: ", ")
            return (nil, reasons + [L(format: "folder outside a git repository with a remote (%@)", dirs)])
        }
        let fromSpace = try c.map { try followedRules(try spaceRules(bus: $0), bus: $0, signed: $0.space != nil, adopt: false).followed } ?? []
        let rules = TeamRules.effective(space: fromSpace, local: settings.repos)
        if !TeamRules.follows(repo.remote, rules: rules) { reasons.append(L(format: "repository %@ not tracked", repo.remote)) }
        return (TeamCards.build(i, repo: repo, person: identity, name: settings.name, now: now), reasons)
    }

    /// Repositories of recent projects (30 days), to suggest the space's rules or additional ones to follow.
    public func knownRepos(now: Int64 = nowMs()) throws -> [String] {
        let cwds = try db.read { db in
            try String.fetchAll(db, sql: """
                SELECT p.cwd FROM sessions s JOIN projects p ON p.id=s.project_id
                WHERE s.deleted_at IS NULL AND s.last_message_at >= ? GROUP BY p.cwd ORDER BY max(s.last_message_at) DESC LIMIT 60
                """, arguments: [now - 30 * 86_400_000])
        }
        var out: [String] = []
        for cwd in cwds {
            if let r = q.sync(execute: { self.repo(cwd, now: now) })?.remote, !out.contains(r) { out.append(r) }
        }
        return out.sorted()
    }

    /// Bus and bucket usable for an action on the space.
    private func target() throws -> (BusConfig, any TeamCardStore) {
        let settings = try db.read { try TeamSettings.load($0) }
        guard let c = resolveBus(settings) else {
            throw AgtError.refused(L("no active team bus: turn on the bus in the Threads view, then come back here"))
        }
        return (c, try kv(c))
    }

    /// Creates the bucket on the chosen bus (explicit user request).
    public func createBucket() throws -> BusConfig {
        let (c, store) = try target()
        let (exists, err) = store.bucketState()
        if exists { return c }
        if let err { throw AgtError.refused(L(format: "bus %@ unreachable: %@", c.name, err)) }
        try store.createBucket()
        AgtLog.shared.info("équipe : seau \(store.bucket) créé sur le bus \(c.name)")
        return c
    }

    /// State of the space, read live from the bucket: description, members, and where this Mac stands.
    public func spaceView(now: Int64 = nowMs()) throws -> TeamSpaceView {
        let settings = try db.read { try TeamSettings.load($0) }
        let st = currentStatus()
        var v = TeamSpaceView(state: "sans_bus", bucket: bucket,
                              me: .init(enabled: settings.enabled, name: settings.name, status: st.state, published: st.published,
                                        localRules: settings.repos, rules: settings.repos))
        guard let c = resolveBus(settings) else {
            v.detail = settings.bus.map { L(format: "bus %@ not found or inactive", $0) } ?? L("no team bus enabled")
            return v
        }
        v.bus = c.name; v.identity = c.identity; v.bucket = bucketName(c)
        guard c.peer == nil || peerStore(c) != nil else {
            v.state = Self.peerOnlyState
            v.detail = Self.peerOnlyDetail(c)
            return v
        }
        let store = try kv(c)
        let (exists, err) = store.bucketState()
        guard exists else {
            v.state = err == nil ? "seau_absent" : "injoignable"
            v.detail = err
            return v
        }
        do {
            if let e = try store.entry(TeamKeys.space) {
                v.revision = e.revision; v.writtenAt = e.writtenAt
                if let s = TeamSpace.decode(e.value) {
                    v.state = "pret"; v.space = s
                } else {
                    v.state = "illisible"
                    v.detail = L("space description in an unknown format (newer version of the app?)")
                }
            } else {
                v.state = "sans_espace"
                if settings.enabled, try db.read({ try TeamSpaceCache.load($0, bus: c.name, bucket: bucketName(c)) }) != nil {
                    // It expired: the next pass recreates it from this Mac's copy (`team.space` triggers it).
                    v.detail = L("description expired, recreated on the next pass from this Mac's copy")
                }
            }
            let entries = try store.all()
            let keys = entries.map(\.key)
            var presence: [TeamPresence] = []
            for (k, text) in entries where k.hasPrefix(TeamKeys.presencePrefix) {
                guard let p = TeamPresence.decode(Data(text.utf8)), p.key == k else { continue }
                presence.append(p)
            }
            v.members = TeamMember.list(keys: keys, presence: presence, cards: lock.withLock { othersSnapshot }, me: c.identity)
        } catch {
            v.state = "injoignable"; v.detail = (error as? AgtError)?.message ?? "\(error)"
        }
        let space = try v.space ?? spaceRules(bus: c)
        let fromSpace = try followedRules(space, bus: c, signed: store.spaceSignedByAdmin, adopt: false)
        v.me.rules = TeamRules.effective(space: fromSpace.followed, local: settings.repos)
        v.me.pendingRules = fromSpace.pending.isEmpty ? nil : fromSpace.pending
        return v
    }

    /// Creates the space: the bucket if missing, then its description, through a conditional create (refused if a
    /// description already exists: edit it instead).
    public func createSpace(name: String, repos: [String], now: Int64 = nowMs()) throws -> (bus: BusConfig, entry: TeamKVEntry) {
        let (n, r) = try TeamSpace.validate(name: name, repos: repos)
        let (c, store) = try target()
        let (exists, err) = store.bucketState()
        if !exists {
            if let err { throw AgtError.refused(L(format: "bus %@ unreachable: %@", c.name, err)) }
            try store.createBucket()
            AgtLog.shared.info("équipe : seau \(store.bucket) créé sur le bus \(c.name)")
        }
        let space = TeamSpace(name: n, repos: r, by: c.identity, at: now)
        do {
            try store.create(TeamKeys.space, try space.encoded())
        } catch TeamKVError.conflict {
            throw AgtError.refused(L(format: "a space is already described in bucket %@ of bus %@: edit it instead", store.bucket, c.name))
        }
        guard let e = try store.entry(TeamKeys.space) else { throw AgtError.internalError(L("space description not found right after it was created")) }
        try remember(e, bus: c)
        try accept(r, bus: c)
        AgtLog.shared.info("équipe : espace « \(n) » créé sur le bus \(c.name), \(r.count) règle(s)")
        return (c, e)
    }

    /// Edits the name or the rules, through a conditional write on the revision read. `edition`: the one
    /// the user had in front of them; if the space was modified since, the edit is refused.
    public func updateSpace(name: String?, repos: [String]?, edition: Int?, now: Int64 = nowMs()) throws -> (bus: BusConfig, entry: TeamKVEntry) {
        let (c, store) = try target()
        guard let e = try store.entry(TeamKeys.space) else {
            throw AgtError.notFound(L(format: "no space described in bucket %@ of bus %@: create it first", store.bucket, c.name))
        }
        guard var s = TeamSpace.decode(e.value) else {
            throw AgtError.refused(L("space description in an unknown format (newer version of the app?): nothing is changed"))
        }
        if let edition, edition != s.edition { throw Self.conflict(s) }
        let (n, r) = try TeamSpace.validate(name: name ?? s.name, repos: repos ?? s.repos)
        guard n != s.name || r != s.repos else { return (c, e) }
        s.name = n; s.repos = r; s.updatedBy = c.identity; s.updatedAt = now; s.edition += 1
        do {
            try store.update(TeamKeys.space, try s.encoded(), revision: e.revision)
        } catch TeamKVError.conflict {
            throw Self.conflict(try store.entry(TeamKeys.space).flatMap { TeamSpace.decode($0.value) })
        }
        guard let ne = try store.entry(TeamKeys.space) else { throw AgtError.internalError(L("space description not found right after it was changed")) }
        try remember(ne, bus: c)
        try accept(r, bus: c)
        AgtLog.shared.info("équipe : espace « \(n) » modifié (édition \(s.edition)), \(r.count) règle(s)")
        return (c, ne)
    }

    static func conflict(_ latest: TeamSpace?) -> AgtError {
        guard let s = latest else { return AgtError("conflict", L("the space changed in the meantime: reread it and try again")) }
        return AgtError("conflict", L(format: "the space was changed in the meantime by %@ (edition %lld): reread it and try again", s.updatedBy, s.edition))
    }

    /// "Check access": write, read back and purge `_verif.<identité>`, and bucket configuration.
    public func checkAccess() throws -> (bus: BusConfig, check: TeamAccessCheck) {
        let (c, store) = try target()
        let (exists, err) = store.bucketState()
        guard exists else { throw AgtError.refused(err.map { L(format: "bus %@ unreachable: %@", c.name, $0) } ?? L(format: "bucket %@ missing from bus %@", store.bucket, c.name)) }
        return (c, store.checkAccess(identity: c.identity))
    }
}
