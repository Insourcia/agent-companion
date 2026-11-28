import Foundation
import Testing
@testable import AgtBus

@Suite struct TeamBusPickTests {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())

    func bus(_ name: String, local: Bool = false, space: Bool = false) -> BusConfig {
        BusConfig(name: name, identity: "sacha", url: "nats://127.0.0.1:1", stream: "AGENTS", marker: "", dir: dir, home: dir, local: local,
                  space: space ? SpaceLink(server: "https://e.ts.net", team: "e_1", teamName: "Acme", conn: .server("nats://127.0.0.1:1")) : nil)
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
}
