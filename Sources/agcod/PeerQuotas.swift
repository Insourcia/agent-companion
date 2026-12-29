import AgtBus
import AgtCore
import AgtQuota
import Foundation

/// Claude quotas shared with peer-to-peer teams (`TeamQuotaShare`), Mac to Mac through the node, like bus messages.
///
/// - Sending: only for the teams where this Mac shares (`peer.quota_share` setting: team identifiers, off by
///   default). A snapshot goes after a quota reading that changes what colleagues see (at most one a minute), and
///   every 30 minutes otherwise, so a member who arrived meanwhile gets it. The node keeps one per team in its
///   queue: each send cancels the previous one, so a colleague who was away gets only the latest.
/// - Receiving: a colleague's snapshot is opened like a card (team key, signature checked against the registry),
///   must be about the Mac that signed it, and replaces an older one of that Mac. Kept in `pair-a-pair/quotas.json`.
final class PeerQuotas: @unchecked Sendable {
    static let shareKey = "peer.quota_share"
    static let minGapMs: Int64 = 60_000
    static let refreshMs: Int64 = 30 * 60_000
    /// A snapshot nobody could deliver is given up after three days: it would say little about the week by then.
    static let ttlSeconds = 3 * 86_400

    let d: Daemon
    let node: NodeService
    let store: PeerStore
    let buses: PeerBuses
    let url: URL
    private let q = DispatchQueue(label: "agcod.pair.quotas")
    private let lock = NSLock()
    private var book: TeamQuotaBook
    /// Team → last snapshot handed to the node (`q` only). Lost on restart: a stale queued snapshot then stays in
    /// the queue next to the new one, and colleagues keep the newest.
    private var sent: [String: (id: String, signature: String, at: Int64)] = [:]
    private var passScheduled = false
    /// Plan per profile folder, read again after 10 minutes: its file weighs a few hundred KB.
    private var plans: [String: (at: Int64, name: String?)] = [:]
    private var deferred: Set<String> = []

    init(_ d: Daemon, node: NodeService, store: PeerStore, buses: PeerBuses) {
        self.d = d; self.node = node; self.store = store; self.buses = buses
        url = d.paths.supportDir.appendingPathComponent("pair-a-pair/quotas.json")
        book = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(TeamQuotaBook.self, from: $0) } ?? TeamQuotaBook()
    }

    // MARK: Setting

    func sharing() -> Set<String> { Set(d.setting(Self.shareKey, as: [String].self) ?? []) }

    func setSharing(team: String, on: Bool) throws {
        var s = sharing()
        guard s.contains(team) != on else { return }
        if on { s.insert(team) } else { s.remove(team) }
        try Services.setSetting(d, Self.shareKey, .array(s.sorted().map { .string($0) }))
        AgtLog.shared.info("pair à pair : partage des quotas \(on ? "activé" : "coupé") pour \(team)")
        q.async { on ? self.publish(team: team, force: true) : self.send(team: team, .withdrawn(at: nowMs())) }
    }

    // MARK: Sending

    /// A quota reading was stored (every 5 minutes per profile, and at each Claude Code reply through the
    /// statusline). One pass 15 seconds later: the readings of several profiles and sessions come together.
    func readingChanged() {
        q.async {
            guard !self.passScheduled, !self.sharing().isEmpty else { return }
            self.passScheduled = true
            self.q.asyncAfter(deadline: .now() + 15) {
                self.passScheduled = false
                for team in self.sharing() { self.publish(team: team, force: false) }
            }
        }
    }

    /// The team's registry changed (a member arrived): they get the snapshot without waiting for the refresh.
    func teamChanged(_ team: String) {
        q.async { if self.sharing().contains(team) { self.publish(team: team, force: true) } }
    }

    private func publish(team: String, force: Bool) {
        let now = nowMs()
        if !force, let last = sent[team], now - last.at < Self.minGapMs {
            guard deferred.insert(team).inserted else { return }
            q.asyncAfter(deadline: .now() + .milliseconds(Int(Self.minGapMs - (now - last.at)))) {
                self.deferred.remove(team)
                if self.sharing().contains(team) { self.publish(team: team, force: false) }
            }
            return
        }
        let share = snapshot(team: team, now: now)
        if !force, let last = sent[team], last.signature == share.signature, now - last.at < Self.refreshMs { return }
        send(team: team, share)
    }

    /// This Mac's snapshot for a team: one entry per Claude account (two profiles of the same account give one), with
    /// its most recent reading. A profile never read is left out.
    func snapshot(team: String, now: Int64 = nowMs()) -> TeamQuotaShare {
        let profiles = Services.quotaProfiles(d)
        let current = (try? d.db.read { try QuotaQueries.current($0) }) ?? []
        let device = Services.peerIdentity(d)?.device ?? ""
        var accounts: [TeamQuotaShare.Account] = []
        for p in profiles {
            guard let c = current.first(where: { $0.profileID == p.id }), !c.windows.isEmpty else { continue }
            let id = TeamQuotaShare.accountID(p.accountUUID ?? "profile:\(device):\(p.id)", team: team)
            let windows = c.windows.map { TeamQuotaShare.Window(window: $0.window, used: Int($0.utilization.rounded()), resetsAt: $0.resetsAt) }
                .sorted { Self.order($0.window) < Self.order($1.window) }
            let a = TeamQuotaShare.Account(id: id, label: p.label, plan: plan(p.configDir, now: now), readAt: c.readAt, windows: windows)
            if let i = accounts.firstIndex(where: { $0.id == id }) {
                if a.readAt > accounts[i].readAt { accounts[i] = a }
            } else {
                accounts.append(a)
            }
        }
        return TeamQuotaShare(at: now, shared: true, accounts: accounts)
    }

    private func plan(_ dir: String, now: Int64) -> String? {
        if let c = plans[dir], now - c.at < 10 * 60_000 { return c.name }
        let name = ClaudePlan.detect(configDir: dir)?.name
        plans[dir] = (now, name)
        return name
    }

    static func order(_ w: String) -> String { w == "five_hour" ? "0" : w == "seven_day" ? "1" : "2" + w }

    /// Seals the snapshot for the team and hands it to the node for every other Mac of the team, then cancels the
    /// previous one still in the queue.
    private func send(team: String, _ share: TeamQuotaShare) {
        guard node.running, let id = Services.peerIdentity(d), let t = store.load().first(where: { $0.id == team }),
              let c = buses.configs().first(where: { $0.peer?.team == team }), let ch = buses.channel(for: c) else { return }
        let peers = PeerTeam.peers(t, identity: id)
        guard !peers.isEmpty else { return }
        do {
            let item = TeamQuotaShare.idPrefix + SpaceCode.randomID()
            _ = try buses.callForTeam("send", ["id": item, "team": team, "kind": TeamQuotaShare.kind, "to": peers,
                                       "payload": try PeerQuotaItem.seal(share, channel: ch).encoded().base64EncodedString(),
                                       "ttl_seconds": Self.ttlSeconds], timeout: 10)
            if let old = sent[team]?.id { _ = try? node.call("unsend", ["id": old], timeout: 5) }
            sent[team] = (item, share.signature, share.at)
        } catch {
            AgtLog.shared.error("pair à pair : quotas non transmis au nœud pour \(team) : \(error)")
        }
    }

    // MARK: Receiving

    /// A colleague's snapshot from the node. Always acknowledged: an unreadable or refused one will not become readable.
    func receive(team: String, payload: Data, from: String) {
        guard let item = PeerQuotaItem.decode(payload) else {
            AgtLog.shared.info("pair à pair : quotas illisibles de \(from.suffix(8)), ignorés")
            return
        }
        guard let c = buses.configs().first(where: { $0.peer?.team == team }), let ch = buses.channel(for: c) else { return }
        do {
            let entry = try item.open(channel: ch)
            let changed: TeamQuotaBook? = lock.withLock { book.apply(team: team, entry) ? book : nil }
            if let changed {
                save(changed)
                d.server.notifyChanged(["team_quotas"])
            }
        } catch {
            AgtLog.shared.info("pair à pair : quotas de \(from.suffix(8)) refusés : \(error)")
        }
    }

    private func save(_ b: TeamQuotaBook) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(b).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            AgtLog.shared.error("pair à pair : \(url.lastPathComponent) non enregistré : \(error)")
        }
    }

    // MARK: View

    /// Per peer-to-peer team this Mac is active in: whether it shares, how many colleagues it has, and those who
    /// share with their accounts.
    func view(now: Int64 = nowMs()) -> JSONValue {
        guard let me = Services.peerIdentity(d) else { return ["teams": .array([])] }
        let shared = sharing()
        let teams = store.load()
        let snapshot: TeamQuotaBook = lock.withLock {
            let ids = Set(teams.map(\.id))
            guard book.teams.keys.contains(where: { !ids.contains($0) }) else { return book }
            book.keep(teams: ids)
            save(book)
            return book
        }
        var out: [JSONValue] = []
        for t in teams {
            guard let st = try? PeerTeam.state(t), st.devices[me.device]?.active == true else { continue }
            var members: [String: String] = [:]
            for dev in st.activeDevices {
                members[dev.account] = st.label(account: dev.account) ?? st.handles[dev.account] ?? String(dev.account.prefix(8))
            }
            let people = snapshot.people(team: t.id, members: members, me: me.account, now: now).map { p -> JSONValue in
                ["account": .string(p.account), "name": .string(p.name), "updated_at": .int(p.updatedAt),
                 "accounts": .array(p.accounts.map { a in
                     var o: [String: JSONValue] = ["id": .string(a.id), "label": .string(a.label), "read_at": .int(a.readAt),
                                                   "windows": .array(a.windows.map { w in
                                                       var x: [String: JSONValue] = ["window": .string(w.window), "used": .int(Int64(w.used))]
                                                       if let r = w.resetsAt { x["resets_at"] = .int(r) }
                                                       return .object(x)
                                                   })]
                     if let plan = a.plan { o["plan"] = .string(plan) }
                     return .object(o)
                 })]
            }
            out.append(["team": .string(t.id), "name": .string(t.name), "sharing": .bool(shared.contains(t.id)),
                        "colleagues": .int(Int64(members.keys.filter { $0 != me.account }.count)), "people": .array(people)])
        }
        return ["teams": .array(out)]
    }

    // MARK: Methods

    func register() {
        d.server.register("peer.quotas") { _ in self.view() }
        d.server.register("peer.quotas.share") { p in
            let team = try Services.string(p, "team")
            guard let on = p?["share"]?.boolValue else { throw AgtError.invalid(L("share expected (true or false)")) }
            guard self.store.load().contains(where: { $0.id == team }) else { throw AgtError.invalid(L("unknown peer-to-peer team on this Mac")) }
            try self.setSharing(team: team, on: on)
            return ["team": .string(team), "sharing": .bool(on)]
        }
    }
}
