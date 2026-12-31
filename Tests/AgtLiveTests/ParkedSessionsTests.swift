@testable import AgtLive
import Foundation
import Testing

/// A session sent to the background is listed once, in the terminal that displays it.
@Suite struct ParkedSessionsTests {
    let parent = "30a5b17c-1111-4111-8111-111111111111"
    let background = "8b91cf7c-2222-4222-8222-222222222222"

    func session(_ json: String, tty: String, dir: String = "/p1") throws -> LiveSession {
        LiveSession(entry: try JSONDecoder().decode(RegistryEntry.self, from: Data(json.utf8)), profileID: 1, configDir: dir,
                    startSec: 1, tty: tty, memory: 0, childrenMemory: 0, cpuMs: 0, children: [])
    }
    func parked() throws -> LiveSession {
        try session(#"{"pid":1,"sessionId":"\#(parent)","kind":"interactive","status":"busy","parkedJobId":"8b91cf7c"}"#, tty: "ttys002")
    }
    func job(dir: String = "/p1") throws -> LiveSession {
        try session(#"{"pid":2,"sessionId":"\#(background)","kind":"bg","status":"idle","jobId":"8b91cf7c"}"#, tty: "ttys024", dir: dir)
    }

    @Test func theBackgroundSessionTakesTheTerminalThatShowsIt() throws {
        let r = ParkedSessions.fold([try parked(), try job()])
        #expect(r.live.map(\.entry.sessionId) == [background])
        #expect(r.hidden.map(\.entry.sessionId) == [parent])
        #expect(r.live[0].shownTTY == "ttys002")
        // Its own process keeps its own terminal: nothing is typed over the one that displays it.
        #expect(r.live[0].tty == "ttys024")
        #expect(r.live[0].viewer?.sessionID == parent)
    }

    @Test func aParkedSessionStaysWithoutItsBackgroundSession() throws {
        #expect(ParkedSessions.fold([try parked()]).live.count == 1)
        // Same id in another profile: not its background session.
        #expect(ParkedSessions.fold([try parked(), try job(dir: "/p2")]).live.count == 2)
    }

    @Test func aBackgroundSessionResumedInItsOwnTabKeepsIt() throws {
        let resumed = try session(#"{"pid":4,"sessionId":"\#(background)","kind":"interactive","status":"busy"}"#, tty: "ttys024")
        let r = ParkedSessions.fold([try parked(), resumed])
        #expect(r.live.map(\.entry.sessionId) == [background])
        #expect(r.live[0].shownTTY == "ttys024")
        #expect(r.live[0].viewer?.sessionID == parent)
    }

    @Test func aBackgroundSessionAloneStays() throws {
        let r = ParkedSessions.fold([try job()])
        #expect(r.live.count == 1 && r.live[0].viewer == nil && r.live[0].shownTTY == "ttys024")
    }

    @Test func aSpareProcessIsNotASession() throws {
        let spare = try session(#"{"pid":3,"sessionId":"979f68d4-3333","kind":"bg","jobId":"979f68d4","spare":true}"#, tty: "ttys021")
        let r = ParkedSessions.fold([spare])
        #expect(r.live.isEmpty && r.hidden.count == 1)
    }
}
