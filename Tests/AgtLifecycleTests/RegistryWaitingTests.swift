@testable import AgtLive
import Foundation
import Testing

/// Claude Code's registry (`<profile>/sessions/<pid>.json`): `waitingFor` is written only during a wait.
@Suite struct RegistryWaitingTests {
    @Test func decodesWaitingForWhenTheSessionWaits() throws {
        let json = #"{"pid":42,"sessionId":"s","status":"waiting","waitingFor":"permission prompt","statusUpdatedAt":1795528072291,"kind":"interactive"}"#
        let e = try JSONDecoder().decode(RegistryEntry.self, from: Data(json.utf8))
        #expect(e.status == "waiting")
        #expect(e.waitingFor == "permission prompt")
        #expect(e.statusUpdatedAt == 1795528072291)
    }

    /// `claude remote-control` writes the session's claude.ai identifier: "Go to session" opens that page.
    @Test func aRemoteControlEntryGivesItsClaudePage() throws {
        let json = #"{"pid":28101,"sessionId":"23349ceb","kind":"interactive","entrypoint":"sdk-cli","tmux":"rc:@0.%0","bridgeSessionId":"session_01GbRuZDZenTtH8ADtf47h5n"}"#
        let e = try JSONDecoder().decode(RegistryEntry.self, from: Data(json.utf8))
        #expect(e.remoteURL == "https://claude.ai/code/session_01GbRuZDZenTtH8ADtf47h5n")
        let plain = try JSONDecoder().decode(RegistryEntry.self, from: Data(#"{"pid":1,"sessionId":"s"}"#.utf8))
        #expect(plain.remoteURL == nil)
        let odd = try JSONDecoder().decode(RegistryEntry.self, from: Data(#"{"pid":1,"sessionId":"s","bridgeSessionId":"session_x/../y"}"#.utf8))
        #expect(odd.remoteURL == nil)
    }

    @Test func anIdleEntryHasNoWaitingFor() throws {
        let json = #"{"pid":42,"sessionId":"s","status":"idle","statusUpdatedAt":1}"#
        let e = try JSONDecoder().decode(RegistryEntry.self, from: Data(json.utf8))
        #expect(e.waitingFor == nil)
    }
}
