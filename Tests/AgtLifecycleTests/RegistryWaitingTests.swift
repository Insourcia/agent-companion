@testable import AgtLive
import Foundation
import Testing

/// Registre de Claude Code (`<profil>/sessions/<pid>.json`) : `waitingFor` n'est écrit que pendant une attente.
@Suite struct RegistryWaitingTests {
    @Test func decodesWaitingForWhenTheSessionWaits() throws {
        let json = #"{"pid":42,"sessionId":"s","status":"waiting","waitingFor":"permission prompt","statusUpdatedAt":1795528072291,"kind":"interactive"}"#
        let e = try JSONDecoder().decode(RegistryEntry.self, from: Data(json.utf8))
        #expect(e.status == "waiting")
        #expect(e.waitingFor == "permission prompt")
        #expect(e.statusUpdatedAt == 1795528072291)
    }

    @Test func anIdleEntryHasNoWaitingFor() throws {
        let json = #"{"pid":42,"sessionId":"s","status":"idle","statusUpdatedAt":1}"#
        let e = try JSONDecoder().decode(RegistryEntry.self, from: Data(json.utf8))
        #expect(e.waitingFor == nil)
    }
}
