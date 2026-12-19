import AgtBus
import AgtCore
import Foundation

/// `peer.*` methods: peer-to-peer teams. No server:
/// the signed registry is copied to each member (`PeerLocalTeam`), arrival goes through a single-use link and
/// the node's pairing (`NodeService`). A team is either a space team (`space.*`, server and NATS) or peer to
/// peer: both live side by side until step 4.
///
/// What is stored where:
/// - `Application Support/…/pair-a-pair/equipes.json` (600): registry, this Mac's envelopes, created links;
/// - `peer.identity` setting: identifiers and display name of this Mac, without secrets. `peer.relays` setting: chosen relays.
/// - keychain: device keys (`cles pair-a-pair`) and the secret of each open link;
/// - `pair-a-pair/node/`: the node's libp2p identity.
extension Services {
    nonisolated(unsafe) static var node: NodeService?
    nonisolated(unsafe) static var peerArrivals: PeerArrivals?
    nonisolated(unsafe) static var peerStore: PeerStore?
    nonisolated(unsafe) static var peerBuses: PeerBuses?
    nonisolated(unsafe) static var peerQuotas: PeerQuotas?
    nonisolated(unsafe) static var peerCards: PeerCards?
    nonisolated(unsafe) static var peerAccountLoans: PeerAccountLoans?
    static let peerIdentityKey = "peer.identity"
    static let peerRelaysKey = "peer.relays"
    /// Reads and writes of `equipes.json`, one at a time.
    static let peerQueue = DispatchQueue(label: "agcod.pair")

    static func startPeer(_ d: Daemon) {
        let helpers = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        let n = NodeService(supportDir: d.paths.supportDir, helpersDir: helpers)
        n.relays = { d.setting(peerRelaysKey, as: [String].self) ?? [] }
        n.machineName = { deviceName() }
        let store = PeerStore(url: d.paths.supportDir.appendingPathComponent("pair-a-pair/equipes.json"))
        let arrivals = PeerArrivals(d, node: n, store: store)
        let buses = PeerBuses(d, node: n, store: store)
        n.onReady = { [weak arrivals] in arrivals?.nodeReady() }
        let quotas = PeerQuotas(d, node: n, store: store, buses: buses)
        let cards = PeerCards(d, node: n, store: store, buses: buses)
        let accountLoans = PeerAccountLoans(d, node: n, store: store, buses: buses)
        node = n; peerStore = store; peerArrivals = arrivals; peerBuses = buses; peerQuotas = quotas; peerCards = cards
        peerAccountLoans = accountLoans
        arrivals.start()
        buses.start()
        bus?.refresh()
        // The node only runs for a peer-to-peer team: without one, nothing listens on the network.
        if !store.load().isEmpty { n.ensureRunning() }
        registerPeerMethods(d)
        quotas.register()
        accountLoans.register()
    }

    static func peerIdentity(_ d: Daemon) -> PeerIdentity? { d.setting(peerIdentityKey, as: PeerIdentity.self) }

    /// This Mac's identity, created on first use with the given name.
    static func ensurePeerIdentity(_ d: Daemon, name: String?) throws -> PeerIdentity {
        if let id = peerIdentity(d) { return id }
        guard let n = SpaceCode.normalizedName(name ?? NSFullUserName()) ?? SpaceCode.normalizedName(NSUserName()) else {
            throw AgtError.invalid(L("display name expected"))
        }
        let id = PeerIdentity.generate(name: n)
        try setSetting(d, peerIdentityKey, try JSONValue.from(id))
        return id
    }

    /// Running node and its peer identifier.
    static func runningNode() throws -> (NodeService, String) {
        guard let n = node else { throw AgtError.invalid(L("peer to peer unavailable")) }
        guard n.available else { throw AgtError.invalid(L("the peer-to-peer node is missing from this copy of the app (Contents/Helpers/agco-node)")) }
        n.ensureRunning()
        guard n.waitReady(timeout: 20) else { throw AgtError.invalid(n.status.error ?? L("the peer-to-peer node does not start (see logs/node.log)")) }
        let status = try peerRun { try n.call("status") }
        guard let id = status["id"] as? String else { throw AgtError.invalid(L("the node does not give its identifier")) }
        return (n, id)
    }

    /// Registry and node errors made readable for the app.
    static func peerRun<T>(_ body: () throws -> T) throws -> T {
        do { return try body() }
        catch let e as SpaceCryptoError { throw AgtError.invalid(e.description) }
        catch let e as NodeService.Failure { throw AgtError.invalid(e.description) }
    }

    static func peerTeam(_ store: PeerStore, _ p: JSONValue?) throws -> PeerLocalTeam {
        let id = try string(p, "team")
        guard let t = store.load().first(where: { $0.id == id }) else { throw AgtError.invalid(L("unknown peer-to-peer team on this Mac")) }
        return t
    }

    static func peerKeys() throws -> DeviceKeys { try deviceKeys(for: PeerTeam.server) }

    static func peerStatusJSON(_ d: Daemon, _ store: PeerStore) -> JSONValue {
        let id = peerIdentity(d)
        let keys = id != nil ? SpaceSecrets().get(SpaceSecrets.keysAccount(PeerTeam.server)).flatMap { try? DeviceKeys(serialized: $0) } : nil
        var teams: [JSONValue] = []
        for t in store.load() {
            let admin = id.flatMap { i in (try? PeerTeam.state(t))?.isAdmin(device: i.device) } ?? false
            teams.append(["id": .string(t.id), "name": .string(t.name), "role": .string(admin ? "admin" : "membre"), "cree": .int(t.created)])
        }
        var o: [String: JSONValue] = [
            "server": .string(PeerTeam.server), "email": .string(id?.name ?? ""), "accountID": .string(id?.account ?? ""),
            "deviceName": .string(deviceName()), "natsURL": .string(""), "teams": .array(teams), "canCreateTeam": .bool(true),
            "keys": .string(keys?.kind.rawValue ?? "absentes"), "identity": .bool(id != nil),
            "relays": .array((d.setting(peerRelaysKey, as: [String].self) ?? []).map { .string($0) }),
        ]
        if let id, let fp = try? keys?.registryDevice(id: id.device, account: id.account).fingerprint { o["fingerprint"] = .string(fp) }
        var nodeJSON: [String: JSONValue] = ["available": .bool(node?.available ?? false), "running": .bool(node?.running ?? false)]
        if let e = node?.status.error { nodeJSON["error"] = .string(e) }
        if node?.running == true, let status = try? node?.call("status", timeout: 3) {
            if let pid = status["id"] as? String { o["peer"] = .string(pid) }
            let relays = (status["relays"] as? [[String: Any]] ?? []).map { r -> JSONValue in
                ["id": .string(r["id"] as? String ?? ""), "reserved": .bool(r["reserved"] as? Bool ?? false)]
            }
            nodeJSON["relays"] = .array(relays)
            nodeJSON["connected"] = .int(Int64((status["peers"] as? [Any])?.count ?? 0))
        }
        o["node"] = .object(nodeJSON)
        return .object(o)
    }

    static func registerPeerMethods(_ d: Daemon) {
        let s = d.server
        guard let store = peerStore else { return }

        s.register("peer.status") { _ in peerStatusJSON(d, store) }

        // Creation: this Mac is the first member and the admin. The display name is the one teammates will see.
        s.register("peer.team.create") { p in
            let name = try string(p, "name")
            let id = try ensurePeerIdentity(d, name: p?["me"]?.stringValue)
            let (_, pid) = try runningNode()
            let team = try peerRun {
                try peerQueue.sync {
                    let t = try PeerTeam.create(name: name, identity: id, keys: try peerKeys(), peer: pid, mac: deviceName())
                    try store.save(store.load() + [t])
                    return t
                }
            }
            peerArrivals?.admit()
            AgtLog.shared.info("pair à pair : équipe \(team.id) créée")
            return ["team": .string(team.id)]
        }

        s.register("peer.team.status") { p in
            guard let id = peerIdentity(d) else { throw AgtError.invalid(L("peer-to-peer identity missing")) }
            let t = try peerTeam(store, p)
            var o = try JSONValue.from(try peerRun { try PeerTeam.status(t, identity: id, keys: try peerKeys()) })
            if case .object(var m) = o {
                m["conflicts"] = try JSONValue.from(t.conflicts ?? [])
                m["bus"] = .string(BusConfig.peerName(team: t.id))
                o = .object(m)
            }
            return o
        }

        s.register("peer.team.invitations") { p in
            ["invitations": try JSONValue.from(PeerTeam.pendingInvitations(try peerTeam(store, p)))]
        }

        // Invitation link: returned once, to be sent by direct message. The secret stays in the keychain, the node
        // receives it on each start as long as the link is open.
        s.register("peer.invite") { p in
            guard let id = peerIdentity(d) else { throw AgtError.invalid(L("peer-to-peer identity missing")) }
            let teamID = try string(p, "team")
            let days = Int(p?["days"]?.intValue ?? Int64(PeerTeam.linkDays))
            let (n, pid) = try runningNode()
            let (team, inv, secret) = try peerRun {
                try peerQueue.sync {
                    var all = store.load()
                    guard let i = all.firstIndex(where: { $0.id == teamID }) else { throw AgtError.invalid(L("unknown peer-to-peer team")) }
                    let (inv, secret) = try PeerTeam.invite(&all[i], identity: id, for: p?["invitee"]?.stringValue, days: days)
                    try SpaceSecrets().set(secret.code, for: PeerTeam.secretName(team: teamID, invitation: inv.id))
                    try store.save(all)
                    return (all[i], inv, secret)
                }
            }
            try peerRun { try openInvitation(n, inv, secret: secret) }
            peerArrivals?.wake()
            let relays = linkRelays(n)
            let link = PeerInvitationLink(peer: pid, relays: relays.addresses, invitation: inv.id, code: secret.code, expire: inv.expire,
                                          team: team.name, inviter: id.name)
            var out: [String: JSONValue] = ["invitation": .string(inv.id), "link": .string(link.url), "expire": .int(inv.expire)]
            if !relays.reserved {
                out["warning"] = .string(L("No relay holds a slot for this Mac: the link will only work on the same local network."))
            }
            return .object(out)
        }

        // Cancellation from Members: the link is no longer usable, its secret leaves the keychain.
        s.register("peer.invitation.cancel") { p in
            let teamID = try string(p, "team"), invID = try string(p, "invitation")
            try peerQueue.sync {
                var all = store.load()
                guard let i = all.firstIndex(where: { $0.id == teamID }), let j = all[i].invitations.firstIndex(where: { $0.id == invID }) else {
                    throw AgtError.invalid(L("unknown link"))
                }
                if all[i].invitations[j].state == .open { all[i].invitations[j].state = .cancelled }
                try store.save(all)
            }
            SpaceSecrets().delete(PeerTeam.secretName(team: teamID, invitation: invID))
            _ = try? node?.call("cancel", ["nameplate": invID], timeout: 5)
            return ["cancelled": .string(invID)]
        }

        // Arrival through the link: this Mac pairs with the inviter (relay or local network), hands over its keys and
        // receives the signed registry in which it is already listed.
        s.register("peer.join") { p in
            guard let link = PeerInvitationLink(text: try string(p, "link")) else { throw AgtError.invalid(L("unreadable peer-to-peer invitation link")) }
            guard !link.expired() else { throw AgtError.invalid(L("this link has expired: ask for a new one")) }
            let id = try ensurePeerIdentity(d, name: p?["name"]?.stringValue)
            let (n, pid) = try runningNode()
            guard pid != link.peer else { throw AgtError.invalid(L("this link comes from this Mac")) }
            let keys = try peerKeys()
            let request = PeerArrivalRequest(device: try id.device(keys: keys, peer: pid), name: id.name, mac: deviceName())
            let r = try peerRun {
                try n.call("join", ["nameplate": link.invitation, "secret": link.code, "peer": link.peer, "addresses": link.circuitAddresses,
                                    "payload": try JSONEncoder().encode(request).base64EncodedString()], timeout: 180)
            }
            guard let b64 = r["payload"] as? String, let grant = Data(base64Encoded: b64) else { throw AgtError.invalid(L("the inviting Mac handed over nothing")) }
            let team = try peerRun {
                try peerQueue.sync {
                    let t = try PeerTeam.accept(grant: grant, link: link, identity: id, keys: keys, peer: pid)
                    var all = store.load().filter { $0.id != t.id }
                    all.append(t)
                    try store.save(all)
                    return t
                }
            }
            peerArrivals?.admit()
            AgtLog.shared.info("pair à pair : équipe \(team.id) rejointe, registre vérifié (\(team.entries.count) entrées)")
            return ["team": .string(team.id), "name": .string(team.name)]
        }

        // Removal in one step: new epoch, the node immediately stops admitting its Macs.
        s.register("peer.member.remove") { p in
            guard let id = peerIdentity(d) else { throw AgtError.invalid(L("peer-to-peer identity missing")) }
            let teamID = try string(p, "team"), account = try string(p, "account")
            if account == id.account { return try leavePeerTeam(store, teamID) }
            try peerRun {
                try peerQueue.sync {
                    var all = store.load()
                    guard let i = all.firstIndex(where: { $0.id == teamID }) else { throw AgtError.invalid(L("unknown peer-to-peer team")) }
                    try PeerTeam.remove(&all[i], account: account, identity: id, keys: try peerKeys())
                    try store.save(all)
                }
            }
            peerArrivals?.admit()
            return ["removed": .string(account)]
        }

        // Admins: any admin can make another member an admin or take the role back; the registry never stays without one.
        s.register("peer.member.role") { p in
            guard let id = peerIdentity(d) else { throw AgtError.invalid(L("peer-to-peer identity missing")) }
            let teamID = try string(p, "team"), account = try string(p, "account")
            guard let admin = p?["admin"]?.boolValue else { throw AgtError.invalid(L("admin expected (true or false)")) }
            try peerRun {
                try peerQueue.sync {
                    var all = store.load()
                    guard let i = all.firstIndex(where: { $0.id == teamID }) else { throw AgtError.invalid(L("unknown peer-to-peer team")) }
                    try PeerTeam.setRole(&all[i], account: account, admin: admin, identity: id, keys: try peerKeys())
                    try store.save(all)
                }
            }
            peerArrivals?.admit()
            return ["account": .string(account), "admin": .bool(admin)]
        }

        // Conflicts between admins: read with the team status, dismissed here once seen.
        s.register("peer.conflicts.dismiss") { p in
            let teamID = try string(p, "team")
            try peerQueue.sync {
                var all = store.load()
                guard let i = all.firstIndex(where: { $0.id == teamID }) else { throw AgtError.invalid(L("unknown peer-to-peer team")) }
                all[i].conflicts = nil
                try store.save(all)
            }
            return ["ok": true]
        }

        s.register("peer.team.leave") { p in try leavePeerTeam(store, try string(p, "team")) }

        // Relays: the settings list replaces the project's. Empty, it falls back to the project's.
        s.register("peer.relays") { p in
            if let list = p?["relays"]?.stringArray {
                let clean = list.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                for a in clean where !PeerTeam.isRelayAddress(a) {
                    throw AgtError.invalid(L(format: "relay address expected in the form /dns4/host/tcp/443/p2p/<identifier>: %@", a))
                }
                try setSetting(d, peerRelaysKey, try JSONValue.from(clean))
                if node?.running == true { node?.restart() }
            }
            return ["relays": .array((d.setting(peerRelaysKey, as: [String].self) ?? []).map { .string($0) })]
        }
    }

    /// Leaving a team: it leaves this Mac, along with its links' secrets. The admin then removes the device from the
    /// registry (new epoch).
static func leavePeerTeam(_ store: PeerStore, _ teamID: String) throws -> JSONValue {
        let gone: PeerLocalTeam? = try peerQueue.sync {
            let all = store.load()
            try store.save(all.filter { $0.id != teamID })
            return all.first { $0.id == teamID }
        }
        for inv in gone?.invitations ?? [] {
            SpaceSecrets().delete(PeerTeam.secretName(team: teamID, invitation: inv.id))
            if inv.state == .open { _ = try? node?.call("cancel", ["nameplate": inv.id], timeout: 5) }
        }
        peerArrivals?.admit()
        peerAccountLoans?.purge(team: teamID)
        if store.load().isEmpty { node?.stop() }
        return ["left": .string(teamID)]
    }

    /// Opens a link on the node for its remaining lifetime.
    static func openInvitation(_ n: NodeService, _ inv: PeerInvitation, secret: InvitationSecret) throws {
        let left = max(1, (inv.expire - nowMs()) / 1000)
        _ = try n.call("invite", ["nameplate": inv.id, "secret": secret.code, "seconds": left, "deferred": true, "link": true])
    }

    /// Relays to put in a link: the first three addresses of each relay (QUIC and TCP on 443, WebSocket),
    /// those holding a slot for this Mac first.
    static func linkRelays(_ n: NodeService) -> (addresses: [String], reserved: Bool) {
        let list = ((try? n.call("status"))?["relays"] as? [[String: Any]]) ?? []
        let sorted = list.sorted { ($0["reserved"] as? Bool ?? false) && !($1["reserved"] as? Bool ?? false) }
        let addresses = sorted.flatMap { ($0["addresses"] as? [String] ?? []).filter(PeerTeam.isRelayAddress).prefix(3) }
        return (Array(addresses.prefix(9)), list.contains { $0["reserved"] as? Bool ?? false })
    }
}

/// `equipes.json`: this Mac's peer-to-peer teams. Written in full on each change, as 600.
final class PeerStore: @unchecked Sendable {
    let url: URL
    private let lock = NSLock()
    init(url: URL) { self.url = url }

    struct File: Codable { enum CodingKeys: String, CodingKey { case v, teams = "equipes" }; var v = 1; var teams: [PeerLocalTeam] }

    func load() -> [PeerLocalTeam] {
        lock.withLock {
            guard let d = try? Data(contentsOf: url) else { return [] }
            do { return try JSONDecoder().decode(File.self, from: d).teams } catch {
                AgtLog.shared.error("pair à pair : \(url.lastPathComponent) illisible : \(error)")
                return []
            }
        }
    }

    func save(_ teams: [PeerLocalTeam]) throws {
        try lock.withLock {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let enc = JSONEncoder()
            enc.outputFormatting = [.sortedKeys]
            try enc.encode(File(teams: teams)).write(to: url, options: .atomic)
            AgtPaths.chmod600(url)
        }
    }
}

/// Link arrivals, inviting side. While a link is open, the daemon waits on the node (`arrival`). On arrival, it
/// verifies the handed-over keys, adds the newcomer to the registry, hands over the payload (`handover`), has the node
/// admit the new Mac and notifies: chosen name and Mac, so the admin can remove an unexpected one in one step. It
/// also restores, on each node start, the admitted peers and the open links.
final class PeerArrivals: @unchecked Sendable {
    let d: Daemon
    let node: NodeService
    let store: PeerStore
    private let signal = DispatchSemaphore(value: 0)

    init(_ d: Daemon, node: NodeService, store: PeerStore) { self.d = d; self.node = node; self.store = store }

    func start() {
        let t = Thread { [weak self] in self?.loop() }
        t.name = "agcod.pair.arrivees"
        t.qualityOfService = .utility
        t.start()
    }

    func wake() { signal.signal() }

    var hasOpenLinks: Bool { store.load().contains { $0.invitations.contains { $0.open() } } }

    private func loop() {
        while true {
            guard node.running, hasOpenLinks else { _ = signal.wait(timeout: .now() + 10); continue }
            do {
                let a = try node.call("arrival", nil, timeout: 300)
                handle(a)
            } catch NodeService.Failure.unreachable(let why) where why == NodeService.timeoutMessage("arrival") {
                continue
            } catch {
                Thread.sleep(forTimeInterval: 2)
            }
        }
    }

    func handle(_ a: [String: Any]) {
        guard let plate = a["nameplate"] as? String, let peer = a["id"] as? String else { return }
        let waiting = a["waiting"] as? Bool ?? false
        guard waiting else { return }   // invitation by code, not by link: nothing to prepare here
        do {
            guard let id = Services.peerIdentity(d) else { throw AgtError.invalid(L("peer-to-peer identity missing")) }
            guard let raw = (a["payload"] as? String).flatMap({ Data(base64Encoded: $0) }) else { throw AgtError.invalid(L("the newcomer did not hand over their keys")) }
            let (grant, arrived, teamName) = try Services.peerQueue.sync { () throws -> (Data, PeerArrivalRequest, String) in
                var all = store.load()
                guard let i = all.firstIndex(where: { $0.invitations.contains { $0.id == plate } }) else { throw AgtError.invalid(L("link unknown to this Mac")) }
                guard let code = SpaceSecrets().get(PeerTeam.secretName(team: all[i].id, invitation: plate)) else {
                    throw AgtError.invalid(L("link secret missing from the Keychain"))
                }
                let r = try PeerTeam.admit(&all[i], request: raw, peer: peer, invitation: plate, secret: try InvitationSecret(code: code),
                                           identity: id, keys: try Services.peerKeys())
                try store.save(all)
                SpaceSecrets().delete(PeerTeam.secretName(team: all[i].id, invitation: plate))
                return (r.grant, r.arrived, all[i].name)
            }
            _ = try node.call("handover", ["nameplate": plate, "payload": grant.base64EncodedString()])
            admit()
            AgtLog.shared.info("pair à pair : \(arrived.device.id) entré par le lien \(plate)")
            notify(L(format: "%@ joined the %@ team", arrived.name, teamName),
                   L(format: "From “%@”, through your link. If you weren't expecting them, remove this member in Settings › Team › Members.", arrived.mac))
        } catch {
            let why = (error as? SpaceCryptoError)?.description ?? "\(error)"
            AgtLog.shared.info("pair à pair : arrivée par le lien \(plate) refusée : \(why)")
            _ = try? node.call("handover", ["nameplate": plate, "refusal": oneLine(why, max: 200)])
        }
    }

    /// The registry changed on this Mac (creation, arrival, removal, role): the node admits the Macs of this Mac's
    /// teams and no others, pushes the new copy to every member, and the team buses read it again.
    func admit() {
        guard let buses = Services.peerBuses else { return }
        for t in store.load() { buses.invalidate(team: t.id) }
        buses.pushTeams()
        buses.wake()
        Services.bus?.refresh()
    }

    /// The node just (re)started: it keeps neither admitted peers nor links.
    func nodeReady() {
        admit()
        let now = nowMs()
        for t in store.load() {
            for inv in t.invitations where inv.open(now: now) {
                guard let code = SpaceSecrets().get(PeerTeam.secretName(team: t.id, invitation: inv.id)),
                      let secret = try? InvitationSecret(code: code) else { continue }
                do { try Services.openInvitation(node, inv, secret: secret) } catch {
                    AgtLog.shared.error("pair à pair : lien \(inv.id) non rouvert : \(error)")
                }
            }
        }
        wake()
    }

    func notify(_ title: String, _ body: String) {
        Services.mirrorToPhone(.team, title: title, body: body)
        guard d.server.hasSubscribers else { return }
        d.server.broadcast(AgtEvent(event: "notify", data: ["title": .string(title), "body": .string(body), "action": "team"]))
    }
}
