@testable import AgtBus
@testable import AgtCore
import Foundation
import GRDB
import Testing

/// Team bus of a peer-to-peer team, from `agco bus send` to the receiving Mac's database, with the node replaced by an
/// in-memory transport that keeps what it cannot deliver (the node's queue is tested in `node/`). Three Macs: Camille
/// (admin), Éloïse and Bob.
@Suite(.serialized) struct PeerBusTests {
    static let relay = "/dns4/relay.agentcompanion.app/udp/443/quic-v1/p2p/12D3KooWHriTZsJadiPQKTRfWZuMMMHSJ1w65dk6M1kTR7yB9wW5"

    final class Mac: @unchecked Sendable {
        let identity: PeerIdentity
        let keys: DeviceKeys
        let peer: String
        let lock = NSLock()
        var team: PeerLocalTeam!
        var online = true
        var svc: BusService!
        var pool: DatabasePool!
        var channel: SpaceChannel!
        var incoming: [BusEnvelope] = []

        init(_ name: String, _ peer: String) throws {
            identity = .generate(name: name); keys = try DeviceKeys.generate(preferEnclave: false); self.peer = peer
        }

        var config: BusConfig {
            let st = try! PeerTeam.state(lock.withLock { team })
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-peer-bus-\(peer.suffix(6))", isDirectory: true)
            return BusConfig(name: BusConfig.peerName(team: team.id), identity: st.handles[identity.account]!, url: "", stream: BusConfig.peerStream,
                             marker: "", dir: dir, home: dir, local: false, peer: PeerLink(team: team.id, teamName: team.name))
        }

        var texts: [String] { (try? pool.read { try String.fetchAll($0, sql: "SELECT text FROM bus_messages ORDER BY seq") }) ?? [] }
    }

    /// The node, in memory: delivers to online Macs, keeps the rest per recipient Mac until `flush`.
    final class Transport: @unchecked Sendable {
        var macs: [Mac] = []
        var queued: [(to: String, bus: String, message: PeerBusMessage)] = []
        let lock = NSLock()

        func send(_ c: BusConfig, _ m: PeerBusMessage, _ devices: [RegistryDevice]) -> BusService.PeerSendStatus {
            var delivered: [RegistryDevice] = [], pending: [RegistryDevice] = []
            for d in devices {
                guard let mac = macs.first(where: { $0.peer == d.peer }) else { continue }
                if mac.online {
                    mac.svc.receivePeer(bus: c.name, message: m)
                    delivered.append(d)
                } else {
                    lock.withLock { queued.append((mac.peer, c.name, m)) }
                    pending.append(d)
                }
            }
            return .init(delivered: delivered, pending: pending)
        }

        func flush() {
            let ready = lock.withLock { queued.filter { q in macs.first { $0.peer == q.to }?.online == true } }
            lock.withLock { queued.removeAll { q in macs.first { $0.peer == q.to }?.online == true } }
            for q in ready { macs.first { $0.peer == q.to }!.svc.receivePeer(bus: q.bus, message: q.message) }
        }
    }

    static func join(_ admin: Mac, _ guest: Mac, name: String) throws {
        var team = admin.team!
        let (inv, secret) = try PeerTeam.invite(&team, identity: admin.identity, for: name)
        let link = PeerInvitationLink(peer: admin.peer, relays: [relay], invitation: inv.id, code: secret.code, expire: inv.expire)
        let req = try JSONEncoder().encode(PeerArrivalRequest(device: try guest.identity.device(keys: guest.keys, peer: guest.peer), name: name, mac: "Mac"))
        let r = try PeerTeam.admit(&team, request: req, peer: guest.peer, invitation: inv.id, secret: secret, identity: admin.identity, keys: admin.keys)
        admin.team = team
        guest.team = try PeerTeam.accept(grant: r.grant, link: link, identity: guest.identity, keys: guest.keys, peer: guest.peer)
    }

    static func sync(_ from: Mac, into to: Mac) throws {
        var t = to.team!
        _ = try PeerTeam.merge(&t, sync: try PeerTeam.sync(from.team, identity: from.identity).encoded(), identity: to.identity, keys: to.keys)
        to.lock.withLock { to.team = t }
        to.channel.invalidate()
    }

    static func setUp() throws -> (Mac, Mac, Mac, Transport) {
        let a = try Mac("Camille", "12D3KooWNw8dbf2pxRWQd1mjZhAGHE83sU9vC7yjjpyfXMQC7Fqa")
        let b = try Mac("Éloïse", "12D3KooWEMME5qaGcncuZJkc57fzN6vAf7C9AJR7MtTR218jtykq")
        let c = try Mac("Bob", "12D3KooWB1b3Kp9cZJ2JbW1X5mFh8rJcGQm8sXy5gTn1QwPq3ZaC")
        a.team = try PeerTeam.create(name: "Acme", identity: a.identity, keys: a.keys, peer: a.peer, mac: "Mac")
        try join(a, b, name: "Éloïse")
        try join(a, c, name: "Bob")
        let net = Transport()
        net.macs = [a, b, c]
        for m in [a, b, c] {
            m.pool = try TeamKVIntegrationTests().database(now: nowMs())
            let teamID = m.team.id
            m.channel = SpaceChannel(team: teamID, account: m.identity.account, device: m.identity.device, keys: m.keys) { [m] in
                let t = m.lock.withLock { m.team! }
                let st = try PeerTeam.state(t)
                return (st, try PeerTeam.keyring(t, state: st, identity: m.identity, keys: m.keys), st.handles)
            }
            let home = FileManager.default.temporaryDirectory.appendingPathComponent("agco-peer-bus-\(UUID().uuidString)", isDirectory: true)
            let svc = BusService(db: m.pool, supportDir: home, helpersDir: nil, teamHome: home)
            svc.peerConfigs = { [m] in [m.config] }
            svc.peerChannel = { [m] _ in m.channel }
            svc.peerSend = { [net] c, msg, devs in net.send(c, msg, devs) }
            svc.onIncoming = { [m] _, _, env, _, _ in m.lock.withLock { m.incoming.append(env) } }
            m.svc = svc
        }
        // Bob was there before: he gets the copy with Éloïse's arrival from Camille, as the node would push it.
        try sync(a, into: b)
        try sync(a, into: c)
        return (a, b, c, net)
    }

    func handle(_ m: Mac, of other: Mac) throws -> String {
        try #require(try m.channel.snapshot().handle(of: other.identity.account))
    }

    @Test func directMessagesBroadcastsAndTheQueue() throws {
        let (a, b, c, net) = try Self.setUp()
        let eloise = try handle(a, of: b), bob = try handle(a, of: c)
        let r = try a.svc.send(bus: a.config.name, to: eloise, text: "salut Éloïse", scope: nil, thread: nil, file: nil, session: nil)
        #expect(r.via == "pair-a-pair" && r.output.contains(eloise))
        #expect(b.texts == ["salut Éloïse"] && a.texts == ["salut Éloïse"] && c.texts.isEmpty)
        #expect(b.incoming.map(\.text) == ["salut Éloïse"] && a.incoming.isEmpty)

        // Bob's Mac is off: the broadcast waits for him, and is filed once when he is back.
        c.online = false
        let q = try a.svc.send(bus: a.config.name, to: "all", text: "réunion à 15 h", scope: nil, thread: nil, file: nil, session: nil)
        #expect(q.output.contains(bob))
        #expect(b.texts.last == "réunion à 15 h" && c.texts.isEmpty)
        c.online = true
        net.flush()
        #expect(c.texts == ["réunion à 15 h"])
        // The same message handed over again (lost receipt, or a member replaying it) is refused.
        let sealed = try a.channel.sealForDevices(BusService.envelopeText(identity: try handle(a, of: a), to: "all", text: "x", scope: nil, session: nil), to: "all")
        let m = PeerBusMessage(subject: sealed.subject, sealed: sealed.payload)
        #expect(c.svc.receivePeer(bus: c.config.name, message: m))
        #expect(!c.svc.receivePeer(bus: c.config.name, message: m))
        #expect(c.texts == ["réunion à 15 h", "x"])
        #expect(sealed.devices.map(\.id).sorted() == [b.identity.device, c.identity.device].sorted())
    }

    @Test func aForgedSenderIsRefused() throws {
        let (a, b, _, _) = try Self.setUp()
        // Éloïse seals a message whose envelope says it comes from Camille.
        let text = try BusService.envelopeText(identity: try handle(b, of: a), to: try handle(b, of: b), text: "faux", scope: nil, session: nil)
        let s = try b.channel.sealForDevices(text, to: "all")
        #expect(!a.svc.receivePeer(bus: a.config.name, message: PeerBusMessage(subject: s.subject, sealed: s.payload)))
        #expect(a.texts.isEmpty)
    }

    /// The four wake cases rest on what the bus files: a first message and a broadcast are claimed by the first turn
    /// of a session in scope, the next message of a held thread goes to that session, and an idle session's watch
    /// finds it waiting (`RoomInbox.wakeContext`).
    @Test func theWakeCasesFindTheirMessages() throws {
        let (a, b, _, _) = try Self.setUp()
        let eloise = try handle(a, of: b)
        let bus = b.config
        _ = try a.svc.send(bus: a.config.name, to: eloise, text: "première question", scope: nil, thread: nil, file: nil, session: nil)
        _ = try a.svc.send(bus: a.config.name, to: "all", text: "pour tout le monde", scope: nil, thread: nil, file: nil, session: nil)
        let first = try b.pool.write { try BusDelivery.claim($0, bus: bus.name, identity: bus.identity, session: "s-suivie", scopes: ["app"]) }
        #expect(first == 2)
        let other = try b.pool.write { try BusDelivery.claim($0, bus: bus.name, identity: bus.identity, session: "s-perso", scopes: ["app"]) }
        #expect(other == 1)   // the broadcast only: the direct thread is held by s-suivie
        let thread = try #require(try b.pool.read { try String.fetchOne($0, sql: "SELECT thread FROM bus_messages WHERE text='première question'") })
        _ = try a.svc.send(bus: a.config.name, to: eloise, text: "et la suite ?", scope: nil, thread: thread, file: nil, session: nil)
        #expect(try b.pool.read { try String.fetchOne($0, sql: "SELECT thread FROM bus_messages WHERE text='et la suite ?'") } == thread)
        // s-suivie has no process here: s-perso's turn leaves the follow-up waiting in s-suivie's queue.
        #expect(try b.pool.write { try BusDelivery.claim($0, bus: bus.name, identity: bus.identity, session: "s-perso", scopes: ["app"]) } == 0)
        #expect(try b.pool.write { try BusDelivery.claim($0, bus: bus.name, identity: bus.identity, session: "s-suivie", scopes: ["app"]) } == 0)
        let pending = try b.pool.read { try RoomInbox.pending($0, session: "s-suivie") }
        #expect(pending.count == 3 && RoomInbox.wakeContext(pending) != nil)
    }

    @Test func aRemovedMemberCannotReadNewMessages() throws {
        let (a, b, c, _) = try Self.setUp()
        var t = a.team!
        try PeerTeam.remove(&t, account: c.identity.account, identity: a.identity, keys: a.keys)
        a.lock.withLock { a.team = t }
        a.channel.invalidate()
        try Self.sync(a, into: b)
        let text = try BusService.envelopeText(identity: try handle(a, of: a), to: "all", text: "après le départ de Bob", scope: nil, session: nil)
        let s = try a.channel.sealForDevices(text, to: "all")
        #expect(s.devices.map(\.id) == [b.identity.device])
        let m = PeerBusMessage(subject: s.subject, sealed: s.payload)
        #expect(b.svc.receivePeer(bus: b.config.name, message: m))
        #expect(!c.svc.receivePeer(bus: c.config.name, message: m))
        #expect(c.texts.isEmpty && b.texts == ["après le départ de Bob"])
    }
}
