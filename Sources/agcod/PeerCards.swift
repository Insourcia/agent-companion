import AgtBus
import AgtCore
import Foundation

/// Team cards over a peer-to-peer team (`TeamCardsShare`): the store the team service writes to and reads from when
/// its bus is a peer-to-peer team, in place of a NATS bucket.
///
/// - Writing: the team service's `put`, `delete` and `purge` change this Mac's own entries; a snapshot of all of them
///   leaves 5 seconds later (several cards change in one pass), and again every 6 hours so a member who arrived
///   meanwhile gets it. The node keeps one per team in its queue: each send cancels the previous one.
/// - Reading: `all()` gives this Mac's entries and the colleagues' latest snapshots younger than the bucket TTL.
/// - No shared `_espace` description: the tracked repositories are this Mac's own (`agco team set --repo`).
final class PeerCards: @unchecked Sendable {
    static let sendDelay: TimeInterval = 5
    static let refreshMs: Int64 = TeamCards.refreshMs
    static let maxAgeMs: Int64 = Int64(TeamCards.bucketTTLHours) * 3_600_000
    /// A snapshot nobody could deliver is given up after three days, like a bucket entry.
    static let ttlSeconds = TeamCards.bucketTTLHours * 3600

    struct Saved: Codable {
        var v = 1
        /// Team → this Mac's own entries.
        var own: [String: [String: String]] = [:]
        var book = PeerCardBook()
    }

    let d: Daemon
    let node: NodeService
    let store: PeerStore
    let buses: PeerBuses
    let url: URL
    private let q = DispatchQueue(label: "agcod.pair.cards")
    private let lock = NSLock()
    private var saved: Saved
    /// Team → last snapshot handed to the node (`q` only).
    private var sent: [String: (id: String, signature: String, at: Int64)] = [:]
    private var scheduled: Set<String> = []

    init(_ d: Daemon, node: NodeService, store: PeerStore, buses: PeerBuses) {
        self.d = d; self.node = node; self.store = store; self.buses = buses
        url = d.paths.supportDir.appendingPathComponent("pair-a-pair/cards.json")
        saved = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
    }

    /// The card store of a peer-to-peer team bus, for the team service.
    func cardStore(_ c: BusConfig) -> (any TeamCardStore)? {
        guard let team = c.peer?.team else { return nil }
        return PeerCardStore(cards: self, team: team, identity: c.identity, ready: node.running && buses.channel(for: c) != nil)
    }

    // MARK: Own entries

    func own(team: String) -> [String: String] { lock.withLock { saved.own[team] ?? [:] } }

    func set(team: String, key: String, value: String?) {
        let changed: Bool = lock.withLock {
            var mine = saved.own[team] ?? [:]
            guard mine[key] != value else { return false }
            mine[key] = value
            saved.own[team] = mine
            return true
        }
        guard changed else { return }
        save()
        schedule(team: team)
    }

    /// Colleagues' entries plus this Mac's.
    func all(team: String, now: Int64 = nowMs()) -> [String: String] {
        lock.withLock {
            saved.book.entries(team: team, now: now, maxAgeMs: Self.maxAgeMs).merging(saved.own[team] ?? [:]) { _, mine in mine }
        }
    }

    // MARK: Sending

    private func schedule(team: String) {
        q.async {
            guard self.scheduled.insert(team).inserted else { return }
            self.q.asyncAfter(deadline: .now() + Self.sendDelay) {
                self.scheduled.remove(team)
                self.publish(team: team, force: false)
            }
        }
    }

    /// The team's registry changed (a member arrived): they get the snapshot without waiting for the refresh.
    func teamChanged(_ team: String) { q.async { if !self.own(team: team).isEmpty { self.publish(team: team, force: true) } } }

    private func publish(team: String, force: Bool) {
        let now = nowMs()
        let share = TeamCardsShare(at: now, entries: own(team: team))
        if !force, let last = sent[team], last.signature == share.signature, now - last.at < Self.refreshMs { return }
        // Nothing to say and nothing said before: no item.
        if share.entries.isEmpty, sent[team] == nil { return }
        send(team: team, share)
    }

    private func send(team: String, _ share: TeamCardsShare) {
        guard node.running, let id = Services.peerIdentity(d), let t = store.load().first(where: { $0.id == team }),
              let c = buses.configs().first(where: { $0.peer?.team == team }), let ch = buses.channel(for: c) else { return }
        let peers = PeerTeam.peers(t, identity: id)
        guard !peers.isEmpty else { return }
        do {
            let item = TeamCardsShare.idPrefix + SpaceCode.randomID()
            _ = try buses.callForTeam("send", ["id": item, "team": team, "kind": TeamCardsShare.kind, "to": peers,
                                       "payload": try PeerCardsItem.seal(share, channel: ch).encoded().base64EncodedString(),
                                       "ttl_seconds": Self.ttlSeconds], timeout: 10)
            if let old = sent[team]?.id { _ = try? node.call("unsend", ["id": old], timeout: 5) }
            sent[team] = (item, share.signature, share.at)
        } catch {
            AgtLog.shared.error("pair à pair : fiches non transmises au nœud pour \(team) : \(error)")
        }
    }

    // MARK: Receiving

    /// A colleague's snapshot from the node. Always acknowledged: an unreadable or refused one will not become readable.
    func receive(team: String, payload: Data, from: String) {
        guard let item = PeerCardsItem.decode(payload) else {
            AgtLog.shared.info("pair à pair : fiches illisibles de \(from.suffix(8)), ignorées")
            return
        }
        guard let c = buses.configs().first(where: { $0.peer?.team == team }), let ch = buses.channel(for: c) else { return }
        do {
            let entry = try item.open(channel: ch)
            guard entry.device != ch.device else { return }
            let changed = lock.withLock { saved.book.apply(team: team, entry) }
            if changed {
                save()
                Services.team?.refresh()
            }
        } catch {
            AgtLog.shared.info("pair à pair : fiches de \(from.suffix(8)) refusées : \(error)")
        }
    }

    private func save() {
        let data: Data? = lock.withLock {
            let ids = Set(store.load().map(\.id))
            saved.book.keep(teams: ids)
            saved.own = saved.own.filter { ids.contains($0.key) }
            return try? JSONEncoder().encode(saved)
        }
        guard let data else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            AgtLog.shared.error("pair à pair : \(url.lastPathComponent) non enregistré : \(error)")
        }
    }
}

/// `TeamCardStore` over `PeerCards`, for one peer-to-peer team. Writes only this member's own keys; the space
/// description (`_espace`) does not exist here.
struct PeerCardStore: TeamCardStore, @unchecked Sendable {
    let cards: PeerCards
    let team: String
    let identity: String
    /// Node running and team channel open: otherwise the state says why nothing is exchanged.
    let ready: Bool

    var bucket: String { "pair-a-pair" }

    func bucketState() -> (exists: Bool, error: String?) {
        ready ? (true, nil) : (false, L("peer-to-peer node stopped or team channel unavailable"))
    }

    func createBucket(ttl: String) throws {}

    func checkOwn(_ key: String) throws {
        guard TeamKeys.isOwn(key, identity: identity) else {
            throw AgtError.refused(L("on a peer-to-peer team, a member only writes their own cards"))
        }
    }

    func put(_ key: String, _ value: Data) throws {
        try checkOwn(key)
        cards.set(team: team, key: key, value: String(decoding: value, as: UTF8.self))
    }

    func delete(_ key: String) throws {
        guard TeamKeys.isOwn(key, identity: identity) else { return }
        cards.set(team: team, key: key, value: nil)
    }

    func purge(_ key: String) throws { try delete(key) }

    func get(_ key: String) throws -> String? { cards.all(team: team)[key] }

    func all() throws -> [(key: String, value: String)] { cards.all(team: team).sorted { $0.key < $1.key }.map { ($0.key, $0.value) } }

    func info() throws -> (ttlHours: Double?, history: Int?) { (Double(TeamCards.bucketTTLHours), 1) }

    // No `_espace` on a peer-to-peer team: reads find nothing, writes are refused.
    func entry(_ key: String) throws -> TeamKVEntry? {
        guard key != TeamKeys.space, let v = cards.all(team: team)[key] else { return nil }
        return TeamKVEntry(key: key, value: Data(v.utf8), revision: 1, writtenAt: nowMs())
    }

    func create(_ key: String, _ value: Data) throws {
        guard key != TeamKeys.space else { throw AgtError.refused(Self.noSpace) }
        try put(key, value)
    }

    func update(_ key: String, _ value: Data, revision: UInt64) throws {
        guard key != TeamKeys.space else { throw AgtError.refused(Self.noSpace) }
        try put(key, value)
    }

    var writesSpace: Bool { false }

    static var noSpace: String {
        L("a peer-to-peer team has no shared space description: each Mac chooses its tracked repositories (agco team set --add-repo)")
    }
}
