@testable import AgtLifecycle
@testable import AgtLive
import Foundation
import Testing

/// "Go to tab" on a live session that no tab shows: it is stopped and resumed in a new tab, right away only when
/// stopping it does not cut a turn short.
@Suite struct ReopenLostTabTests {
    func entry(_ json: String) throws -> RegistryEntry {
        try JSONDecoder().decode(RegistryEntry.self, from: Data(json.utf8))
    }

    @Test func anIdleOrWaitingSessionCanBeStoppedNow() throws {
        #expect(Lifecycle.canStopNow(try entry(#"{"pid":1,"sessionId":"s","status":"idle","statusUpdatedAt":1}"#)))
        // Waiting for an answer its user cannot give: its tab is lost.
        #expect(Lifecycle.canStopNow(try entry(#"{"pid":1,"sessionId":"s","status":"waiting","waitingFor":"permission prompt","statusUpdatedAt":1}"#)))
        // Just resumed, no turn run yet.
        #expect(Lifecycle.canStopNow(try entry(#"{"pid":1,"sessionId":"s"}"#)))
    }

    @Test func aBusySessionWaitsForTheEndOfItsTurn() throws {
        #expect(!Lifecycle.canStopNow(try entry(#"{"pid":1,"sessionId":"s","status":"busy","statusUpdatedAt":1}"#)))
        // A status time with no status: not known to be at its prompt.
        #expect(!Lifecycle.canStopNow(try entry(#"{"pid":1,"sessionId":"s","statusUpdatedAt":1}"#)))
    }
}
