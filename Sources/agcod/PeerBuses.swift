import AgtBus
import AgtCore
import Foundation

/// Peer-to-peer teams seen as buses, and what links them to the node:
///
/// - one `BusConfig` per team (`peer-<team>`), with the same encrypted channel as a space team (`SpaceChannel`), loaded
///   from the registry this Mac keeps (`equipes.json`) instead of a server;
/// - the teams handed to the node (`teams`): each member's peer and this Mac's copy of the team (`PeerTeamSync`), which
///   the node pushes to every member on contact and on change;
/// - the pump: a long wait on the node's events. A message goes to the bus (`BusService.receivePeer`), a copy of the
///   team is merged into the registry (`PeerTeam.merge`), a receipt or a give-up is logged and notified. An event is
///   acknowledged once handled, so nothing is lost if the daemon stops in between.
final class PeerBuses: @unchecked Sendable {
    let d: Daemon
    let node: NodeService
    let store: PeerStore
    private let lock = NSLock()
    private var channels: [String: SpaceChannel] = [:]
    private var relayCache: (at: Date, lost: Date?)?
    private var keys: DeviceKeys?
    private let signal = DispatchSemaphore(value: 0)
    /// Teams the node accepted at the last hand-over, nil before the first one. The node keeps no team across a
    /// restart: on 2026-12-11 the hand-over after an update found the node not answering yet, nothing retried, and
    /// every send failed with "unknown team" for 25 minutes while the bus read as connected.
    private var teamsOnNode: Set<String>?
    private var pushRetry: (scheduled: Bool, attempt: Int) = (false, 0)
    private let retryQueue = DispatchQueue(label: "agcod.pair.teams.retry", qos: .utility)

    init(_ d: Daemon, node: NodeService, store: PeerStore) { self.d = d; self.node = node; self.store = store }

    // MARK: Buses

    private func deviceKeys() -> DeviceKeys? {
        if let k = lock.withLock({ keys }) { return k }
        guard let s = SpaceSecrets().get(SpaceSecrets.keysAccount(PeerTeam.server)), let k = try? DeviceKeys(serialized: s) else { return nil }
        lock.withLock { keys = k }
        return k
    }

    func configs() -> [BusConfig] {
        guard let id = Services.peerIdentity(d) else { return [] }
        return store.load().compactMap { t -> BusConfig? in
            guard let st = try? PeerTeam.state(t), st.devices[id.device]?.active == true else { return nil }
            let name = BusConfig.peerName(team: t.id)
            let dir = d.paths.supportDir.appendingPathComponent("pair-a-pair/bus/\(t.id)", isDirectory: true)
            let handle = st.handles[id.account] ?? SpaceHandles.base(id.name)
            return BusConfig(name: name, identity: handle, url: "", stream: BusConfig.peerStream, marker: "", dir: dir, home: dir,
                             local: false, peer: PeerLink(team: t.id, teamName: t.name))
        }
    }

    func channel(for c: BusConfig) -> SpaceChannel? {
        guard let p = c.peer, let id = Services.peerIdentity(d), let keys = deviceKeys() else { return nil }
        return lock.withLock {
            if let ch = channels[c.name] { return ch }
            let store = self.store, team = p.team
            let ch = SpaceChannel(team: team, account: id.account, device: id.device, keys: keys) {
                guard let t = store.load().first(where: { $0.id == team }) else { throw SpaceCryptoError.registry(L("unknown peer-to-peer team on this Mac")) }
                let st = try PeerTeam.state(t)
                return (st, try PeerTeam.keyring(t, state: st, identity: id, keys: keys), st.handles)
            }
            channels[c.name] = ch
            return ch
        }
    }

    /// The registry changed on this Mac or came from a member: the channel reads it again.
    func invalidate(team: String) {
        lock.withLock { channels[BusConfig.peerName(team: team)] }?.invalidate()
    }

    func state(_ c: BusConfig) -> (status: String, detail: String?) {
        let st = node.status
        guard st.running else { return ("injoignable", st.error ?? L("peer-to-peer node stopped")) }
        if let team = c.peer?.team, lock.withLock({ teamsOnNode.map { !$0.contains(team) } ?? false }) {
            return ("team_not_on_node", L("the peer-to-peer node does not know this team yet: nothing can be sent until it is handed over again (retrying)"))
        }
        if let since = relayLostSince() {
            let f = DateFormatter()
            f.dateStyle = Calendar.current.isDateInToday(since) ? .none : .short
            f.timeStyle = .short
            return ("relay_lost", L(format: "no slot on the relay since %@: colleagues cannot reach this Mac until it gets one back", f.string(from: since)))
        }
        return ("connecte", nil)
    }

    /// Since when the node holds no slot on any relay, nil while it holds one (or does not answer). Cached for a
    /// few seconds: the bus state is read often, the node's status is a socket round trip.
    private func relayLostSince() -> Date? {
        if let c = lock.withLock({ relayCache }), Date().timeIntervalSince(c.at) < 10 { return c.lost }
        var lost: Date?
        if let r = try? node.call("status", timeout: 1), let relays = r["relays"] as? [[String: Any]], !relays.isEmpty,
           !relays.contains(where: { $0["reserved"] as? Bool == true }) {
            // No date yet: the node is still getting its first slot, which is not a loss.
            let ms = relays.compactMap { ($0["lost_since"] as? NSNumber)?.int64Value }.min()
            lost = ms.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
        }
        lock.withLock { relayCache = (Date(), lost) }
        return lost
    }

    /// Hands the sealed message to the node's queue for each recipient Mac, and waits a little for the first receipts.
    func send(_ c: BusConfig, _ m: PeerBusMessage, _ devices: [RegistryDevice]) throws -> BusService.PeerSendStatus {
        guard let team = c.peer?.team else { throw AgtError.invalid(L("not a peer-to-peer team")) }
        let byPeer = Dictionary(devices.compactMap { d in d.peer.map { ($0, d) } }, uniquingKeysWith: { a, _ in a })
        guard !byPeer.isEmpty else { return .init(delivered: [], pending: []) }
        guard node.running else { throw AgtError.refused(node.status.error ?? L("peer-to-peer node stopped")) }
        let r = try callForTeam("send", ["team": team, "kind": PeerBusMessage.kind, "to": Array(byPeer.keys).sorted(),
                                         "payload": try m.encoded().base64EncodedString(), "wait_ms": 8000], timeout: 25)
        let delivered = (r["delivered"] as? [String] ?? []).compactMap { byPeer[$0] }
        let pending = (r["pending"] as? [String] ?? []).compactMap { byPeer[$0] }
        // Older nodes do not report failures: their pending recipients read as late, not unreachable.
        let failures = r["unreachable"] as? [String: String] ?? [:]
        let unreachable = failures.keys.sorted().compactMap { byPeer[$0] }
        return .init(delivered: delivered, pending: pending, unreachable: unreachable, reason: failures.keys.sorted().first.flatMap { failures[$0] })
    }

    /// Items of a team still waiting in the node's queue, with the recipients' names.
    func queue(_ c: BusConfig) throws -> JSONValue {
        guard let team = c.peer?.team else { throw AgtError.invalid(L("not a peer-to-peer team")) }
        guard node.running else { return ["items": .array([])] }
        let r = try node.call("queue", ["team": team])
        let snap = try? channel(for: c)?.snapshot()
        func name(_ peer: String) -> String {
            guard let s = snap, let dev = s.state.activeDevices.first(where: { $0.peer == peer }) else { return String(peer.suffix(8)) }
            return s.handle(of: dev.account) ?? String(peer.suffix(8))
        }
        // Only bus messages: shared quotas (`TeamQuotaShare`) also wait in the queue, they are not threads.
        let messages = (r["items"] as? [[String: Any]] ?? []).filter { (($0["item"] as? [String: Any])?["kind"] as? String ?? PeerBusMessage.kind) == PeerBusMessage.kind }
        let items = messages.map { o -> JSONValue in
            let item = o["item"] as? [String: Any] ?? [:]
            let delivered = Set((o["delivered"] as? [String: Any] ?? [:]).keys)
            let dropped = Set((o["dropped"] as? [String: Any] ?? [:]).keys)
            let waiting = (o["to"] as? [String] ?? []).filter { !delivered.contains($0) && !dropped.contains($0) }
            return ["id": .string(item["id"] as? String ?? ""), "created": .int((item["created"] as? NSNumber)?.int64Value ?? 0),
                    "expires": .int((o["expires"] as? NSNumber)?.int64Value ?? 0),
                    "waiting": .array(Array(Set(waiting.map(name))).sorted().map { .string($0) }),
                    "delivered": .array(Array(Set(delivered.map(name))).sorted().map { .string($0) })]
        }
        return ["items": .array(items)]
    }

    // MARK: Teams on the node

    /// Gives the node this Mac's teams: members' peers (the only ones it admits) and the copy to push to them.
    func pushTeams() {
        guard node.running, let id = Services.peerIdentity(d) else { return }
        var teams: [[String: Any]] = []
        for t in store.load() {
            guard let st = try? PeerTeam.state(t), st.devices[id.device]?.active == true else { continue }
            var o: [String: Any] = ["id": t.id, "peers": PeerTeam.peers(t, identity: id)]
            if let copy = try? PeerTeam.sync(t, identity: id).encoded() { o["registry"] = copy.base64EncodedString() }
            teams.append(o)
        }
        do {
            _ = try node.call("teams", ["teams": teams])
            let ids = Set(teams.compactMap { $0["id"] as? String })
            let retried = lock.withLock { () -> Bool in
                teamsOnNode = ids
                defer { pushRetry.attempt = 0 }
                return pushRetry.attempt > 0
            }
            if retried { AgtLog.shared.info("pair à pair : équipes transmises au nœud (\(ids.count))") }
        } catch {
            AgtLog.shared.error("pair à pair : équipes non transmises au nœud : \(error)")
            lock.withLock { teamsOnNode = [] }
            schedulePushRetry()
        }
    }

    /// Hands the teams over again after a failure: 2 s, 5 s, 15 s, 30 s, then every minute while the node runs.
    private func schedulePushRetry() {
        let delay: Double? = lock.withLock {
            guard !pushRetry.scheduled else { return nil }
            pushRetry.scheduled = true
            pushRetry.attempt += 1
            return [2, 5, 15, 30][min(pushRetry.attempt - 1, 3)] * (pushRetry.attempt > 4 ? 2 : 1)
        }
        guard let delay else { return }
        retryQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.pushRetry.scheduled = false }
            self.pushTeams()
        }
    }

    /// A node call about a team. A node that does not know the team (restarted, or a hand-over that failed) gets the
    /// teams again, then the call is made once more.
    func callForTeam(_ method: String, _ params: [String: Any], timeout: TimeInterval = 20) throws -> [String: Any] {
        do {
            return try node.call(method, params, timeout: timeout)
        } catch NodeService.Failure.remote(let e) where e.hasPrefix("unknown team") {
            AgtLog.shared.info("pair à pair : le nœud ne connaissait pas l'équipe, équipes transmises à nouveau")
            pushTeams()
            return try node.call(method, params, timeout: timeout)
        }
    }

    // MARK: Pump

    func start() {
        let t = Thread { [weak self] in self?.loop() }
        t.name = "agcod.pair.bus"
        t.qualityOfService = .utility
        t.start()
    }

    func wake() { signal.signal() }

    private func loop() {
        while true {
            guard node.running, !store.load().isEmpty else { _ = signal.wait(timeout: .now() + 5); continue }
            do {
                let r = try node.call("events", ["wait_seconds": 60], timeout: 75)
                let events = r["events"] as? [[String: Any]] ?? []
                var done: [Int64] = []
                for e in events {
                    guard let seq = (e["seq"] as? NSNumber)?.int64Value else { continue }
                    if handle(e) { done.append(seq) }
                }
                if !done.isEmpty { _ = try node.call("ack", ["seqs": done]) }
            } catch NodeService.Failure.unreachable(let why) where why == NodeService.timeoutMessage("events") {
                continue
            } catch {
                Thread.sleep(forTimeInterval: 2)
            }
        }
    }

    /// Handles one event. False: to read again later (the registry could not be saved).
    func handle(_ e: [String: Any]) -> Bool {
        let type = e["type"] as? String ?? ""
        switch type {
        case "received":
            guard let item = e["item"] as? [String: Any], let team = item["team"] as? String, let kind = item["kind"] as? String,
                  let payload = (item["payload"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return true }
            let from = e["from"] as? String ?? "?"
            switch kind {
            case PeerBusMessage.kind:
                guard let m = PeerBusMessage.decode(payload) else {
                    AgtLog.shared.info("pair à pair : message illisible de \(from.suffix(8)), ignoré")
                    return true
                }
                Services.bus?.receivePeer(bus: BusConfig.peerName(team: team), message: m)
                return true
            case "registry":
                return merge(team: team, payload: payload, from: from)
            case TeamQuotaShare.kind:
                Services.peerQuotas?.receive(team: team, payload: payload, from: from)
                return true
            case TeamCardsShare.kind:
                Services.peerCards?.receive(team: team, payload: payload, from: from)
                return true
            case AccountLoanPacket.kind:
                return Services.peerAccountLoans?.receive(team: team, payload: payload, from: from) ?? true
            default:
                AgtLog.shared.info("pair à pair : élément de type \(kind) inconnu de \(from.suffix(8)), ignoré")
                return true
            }
        case "delivered" where isQuota(e):
            return true
        case "expired" where isQuota(e), "dropped" where isQuota(e):
            return true
        case "delivered":
            AgtLog.shared.info("pair à pair : élément \((e["id"] as? String ?? "").prefix(8)) remis à \((e["peer"] as? String ?? "").suffix(8))")
            d.server.notifyChanged(["bus_threads"])
            return true
        case "expired", "dropped":
            let team = e["team"] as? String ?? ""
            let peer = e["peer"] as? String ?? ""
            AgtLog.shared.info("pair à pair : élément \((e["id"] as? String ?? "").prefix(8)) abandonné pour \(peer.suffix(8)) (\(type))")
            if type == "expired" {
                let who = name(of: peer, team: team) ?? String(peer.suffix(8))
                notify(L("Message not delivered"), L(format: "%@'s Mac was not online for two weeks: a message to them was given up.", who))
            }
            return true
        default:
            return true
        }
    }

    /// Shared quotas (`TeamQuotaShare`): a receipt or a give-up says nothing about the bus threads.
    /// Quota and card snapshots: their receipts and give-ups are not bus messages.
    private func isQuota(_ e: [String: Any]) -> Bool {
        guard let id = e["id"] as? String else { return false }
        return id.hasPrefix(TeamQuotaShare.idPrefix) || id.hasPrefix(TeamCardsShare.idPrefix) || id.hasPrefix(AccountLoanPacket.idPrefix)
    }

    private func name(of peer: String, team: String) -> String? {
        guard let t = store.load().first(where: { $0.id == team }), let st = try? PeerTeam.state(t),
              let dev = st.devices.values.first(where: { $0.device.peer == peer }) else { return nil }
        return st.label(account: dev.device.account)
    }

    /// A member's copy of the team: merged under the registry lock, then saved, pushed again and notified.
    private func merge(team: String, payload: Data, from: String) -> Bool {
        guard let id = Services.peerIdentity(d), let keys = deviceKeys() else { return false }
        do {
            let result: (PeerMergeOutcome, String)? = try Services.peerQueue.sync {
                var all = store.load()
                guard let i = all.firstIndex(where: { $0.id == team }) else { return nil }
                let o = try PeerTeam.merge(&all[i], sync: payload, identity: id, keys: keys)
                let name = all[i].name
                if o.removedMe {
                    all.remove(at: i)
                    try store.save(all)
                } else if o.changed {
                    try store.save(all)
                }
                return (o, name)
            }
            guard let result else { return true }
            let (outcome, teamName) = result
            if outcome.changed || outcome.removedMe {
                invalidate(team: team)
                pushTeams()
                if !outcome.removedMe { Services.peerQuotas?.teamChanged(team); Services.peerCards?.teamChanged(team) }
                Services.bus?.refresh()
                d.server.notifyChanged(["settings", "bus_threads"])
                AgtLog.shared.info("pair à pair : registre de \(team) mis à jour depuis \(from.suffix(8)) (\(outcome.choice))")
            }
            if outcome.removedMe {
                Services.peerAccountLoans?.purge(team: team)
                notify(L(format: "You are no longer in the %@ team", teamName), L("An admin removed this Mac from the team's registry."))
            }
            for c in outcome.conflicts { notify(L(format: "Team %@: registry conflict", teamName), c) }
            return true
        } catch let e as SpaceCryptoError {
            // A copy that does not replay from our creation is refused for good: acknowledged.
            AgtLog.shared.info("pair à pair : copie du registre de \(team) venue de \(from.suffix(8)) refusée : \(e)")
            return true
        } catch {
            AgtLog.shared.error("pair à pair : copie du registre de \(team) non enregistrée : \(error)")
            return false
        }
    }

    func notify(_ title: String, _ body: String) {
        Services.mirrorToPhone(.team, title: title, body: body)
        guard d.server.hasSubscribers else { return }
        d.server.broadcast(AgtEvent(event: "notify", data: ["title": .string(title), "body": .string(body), "action": "team"]))
    }
}
