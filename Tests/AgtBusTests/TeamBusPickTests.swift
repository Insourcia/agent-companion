import Foundation
import Testing
@testable import AgtBus
import AgtCore

@Suite struct TeamBusPickTests {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())

    func bus(_ name: String, local: Bool = false, space: Bool = false, peer: Bool = false) -> BusConfig {
        BusConfig(name: name, identity: "sacha", url: peer ? "" : "nats://127.0.0.1:1", stream: "AGENTS", marker: "", dir: dir, home: dir, local: local,
                  space: space ? SpaceLink(server: "https://e.ts.net", team: "e_1", teamName: "Acme", conn: .server("nats://127.0.0.1:1")) : nil,
                  peer: peer ? PeerLink(team: "p_1", teamName: "Acme") : nil)
    }

    @Test func chosenActiveBusWins() {
        let active = [bus("espace-e_1", space: true), bus("ancien")]
        #expect(TeamService.pickBus(active, chosen: "ancien")?.name == "ancien")
    }

    /// Move to the space: the setting still names the old, turned-off bus. Cards go to the space team.
    @Test func inactiveChosenBusFallsBackToSpaceTeam() {
        let active = [bus("local", local: true), bus("autre"), bus("espace-e_1", space: true)]
        #expect(TeamService.pickBus(active, chosen: "insourcia")?.name == "espace-e_1")
    }

    @Test func localOnlyWhenChosen() {
        #expect(TeamService.pickBus([bus("local", local: true)], chosen: nil) == nil)
        #expect(TeamService.pickBus([bus("local", local: true)], chosen: "local")?.name == "local")
    }

    /// A peer-to-peer team comes after a NATS bus or a space, unless the setting names it.
    @Test func peerBusComesLast() {
        let active = [bus("local", local: true), bus("peer-p_1", peer: true), bus("espace-e_1", space: true)]
        #expect(TeamService.pickBus(active, chosen: "peer-p_1")?.name == "peer-p_1")
        #expect(TeamService.pickBus(active, chosen: nil)?.name == "espace-e_1")
        #expect(TeamService.pickBus([bus("local", local: true), bus("peer-p_1", peer: true)], chosen: "insourcia")?.name == "peer-p_1")
    }

    /// On a peer-to-peer team without a running node, the pass and the space view say why there are no cards,
    /// without calling NATS.
    @Test func peerBusReportsPeerOnly() throws {
        let pool = try TeamKVIntegrationTests().database(now: nowMs())
        let svc = TeamService(db: pool, natsPath: "/nonexistent/nats")
        let peer = bus("peer-p_1", peer: true)
        svc.resolveBus = { _ in peer }
        try svc.tick(now: nowMs())
        #expect(svc.currentStatus().state == TeamService.peerOnlyState)
        #expect(svc.currentStatus().detail?.contains("node is not running") == true)
        let v = try svc.spaceView()
        #expect(v.state == TeamService.peerOnlyState && v.bus == "peer-p_1")
    }

    /// With the node's card store, a peer-to-peer team runs the normal pass: no space description, the local rules.
    @Test func peerBusWithStoreRunsThePass() throws {
        let pool = try TeamKVIntegrationTests().database(now: nowMs())
        let svc = TeamService(db: pool, natsPath: "/nonexistent/nats")
        let peer = bus("peer-p_1", peer: true)
        let store = MemoryCardStore()
        store.values["bob.s1"] = "x"
        svc.resolveBus = { _ in peer }
        svc.peerStore = { _ in store }
        try svc.tick(now: nowMs())
        #expect(svc.currentStatus().state != TeamService.peerOnlyState)
        #expect(svc.currentStatus().space == nil)
        #expect(try svc.spaceView().state != TeamService.peerOnlyState)
    }
}

/// A card store in memory, standing for the peer-to-peer one.
final class MemoryCardStore: TeamCardStore, @unchecked Sendable {
    var values: [String: String] = [:]
    var bucket: String { "memoire" }
    func bucketState() -> (exists: Bool, error: String?) { (true, nil) }
    func createBucket(ttl: String) throws {}
    func put(_ key: String, _ value: Data) throws { values[key] = String(decoding: value, as: UTF8.self) }
    func delete(_ key: String) throws { values[key] = nil }
    func purge(_ key: String) throws { values[key] = nil }
    func get(_ key: String) throws -> String? { values[key] }
    func all() throws -> [(key: String, value: String)] { values.sorted { $0.key < $1.key }.map { ($0.key, $0.value) } }
    func info() throws -> (ttlHours: Double?, history: Int?) { (72, 1) }
    func entry(_ key: String) throws -> TeamKVEntry? {
        values[key].map { TeamKVEntry(key: key, value: Data($0.utf8), revision: 1, writtenAt: nowMs()) }
    }
    func create(_ key: String, _ value: Data) throws { try put(key, value) }
    func update(_ key: String, _ value: Data, revision: UInt64) throws { try put(key, value) }
    var writesSpace: Bool { false }
}
