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

    /// A peer-to-peer team has no bucket: a NATS bus or a space wins, even when the setting names the peer bus.
    @Test func peerBusComesLast() {
        let active = [bus("local", local: true), bus("peer-p_1", peer: true), bus("espace-e_1", space: true)]
        #expect(TeamService.pickBus(active, chosen: "peer-p_1")?.name == "espace-e_1")
        #expect(TeamService.pickBus([bus("local", local: true), bus("peer-p_1", peer: true)], chosen: "insourcia")?.name == "peer-p_1")
    }

    /// On a peer-to-peer team the pass and the space view say why there are no cards, without calling NATS.
    @Test func peerBusReportsPeerOnly() throws {
        let pool = try TeamKVIntegrationTests().database(now: nowMs())
        let svc = TeamService(db: pool, natsPath: "/nonexistent/nats")
        let peer = bus("peer-p_1", peer: true)
        svc.resolveBus = { _ in peer }
        try svc.tick(now: nowMs())
        #expect(svc.currentStatus().state == TeamService.peerOnlyState)
        #expect(svc.currentStatus().detail?.contains("agco bus send") == true)
        let v = try svc.spaceView()
        #expect(v.state == TeamService.peerOnlyState && v.bus == "peer-p_1")
    }
}
