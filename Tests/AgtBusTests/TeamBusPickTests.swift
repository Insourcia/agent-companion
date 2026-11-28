import Foundation
import Testing
@testable import AgtBus

@Suite struct TeamBusPickTests {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())

    func bus(_ name: String, local: Bool = false, espace: Bool = false) -> BusConfig {
        BusConfig(name: name, identity: "sacha", url: "nats://127.0.0.1:1", stream: "AGENTS", marker: "", dir: dir, home: dir, local: local,
                  espace: espace ? EspaceLink(server: "https://e.ts.net", team: "e_1", teamName: "Acme", conn: .server("nats://127.0.0.1:1")) : nil)
    }

    @Test func chosenActiveBusWins() {
        let active = [bus("espace-e_1", espace: true), bus("ancien")]
        #expect(TeamService.pickBus(active, chosen: "ancien")?.name == "ancien")
    }

    /// Passage à l'espace : le réglage nomme encore l'ancien bus, coupé. Les cartes partent sur l'équipe de l'espace.
    @Test func inactiveChosenBusFallsBackToSpaceTeam() {
        let active = [bus("local", local: true), bus("autre"), bus("espace-e_1", espace: true)]
        #expect(TeamService.pickBus(active, chosen: "insourcia")?.name == "espace-e_1")
    }

    @Test func localOnlyWhenChosen() {
        #expect(TeamService.pickBus([bus("local", local: true)], chosen: nil) == nil)
        #expect(TeamService.pickBus([bus("local", local: true)], chosen: "local")?.name == "local")
    }
}
