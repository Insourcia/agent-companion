@testable import AgtLive
import Foundation
import Testing

/// Which sessions count as closed by their user, from one scan to the next.
@Suite struct CloseWatchTests {
    func session(_ id: String, pid: Int32, tty: String? = "/dev/ttys001", entrypoint: String = "cli") throws -> LiveSession {
        let json = #"{"pid":\#(pid),"sessionId":"\#(id)","kind":"interactive","entrypoint":"\#(entrypoint)"}"#
        return LiveSession(entry: try JSONDecoder().decode(RegistryEntry.self, from: Data(json.utf8)), profileID: 1, configDir: "/p",
                           startSec: 100, tty: tty, memory: 0, childrenMemory: 0, cpuMs: 0, children: [])
    }
    func ids(_ s: [LiveSession]) -> [String] { s.map(\.entry.sessionId) }

    @Test func aProcessThatEndsClosesItsSessionOnce() throws {
        var w = CloseWatch()
        let a = try session("a", pid: 1), b = try session("b", pid: 2)
        #expect(w.update(running: [a, b], tabClosed: []).isEmpty, "the first scan has nothing to compare with")
        #expect(ids(w.update(running: [b], tabClosed: [])) == ["a"])
        #expect(w.update(running: [b], tabClosed: []).isEmpty)
    }

    @Test func aClosedTabCountsWhileItsProcessRunsAndNotAgainAtItsEnd() throws {
        var w = CloseWatch()
        let a = try session("a", pid: 1)
        _ = w.update(running: [a], tabClosed: [])
        #expect(ids(w.update(running: [a], tabClosed: [LiveService.processKey(a)])) == ["a"])
        #expect(w.update(running: [], tabClosed: []).isEmpty, "Undo Close expired")
    }

    @Test func undoCloseThenARealCloseTellsTwice() throws {
        var w = CloseWatch()
        let a = try session("a", pid: 1)
        _ = w.update(running: [a], tabClosed: [])
        _ = w.update(running: [a], tabClosed: [LiveService.processKey(a)])
        #expect(w.update(running: [a], tabClosed: []).isEmpty, "the tab is back")
        #expect(ids(w.update(running: [], tabClosed: [])) == ["a"])
    }

    @Test func anotherConversationInTheSameProcessClosesNothing() throws {
        var w = CloseWatch()
        _ = w.update(running: [try session("a", pid: 1)], tabClosed: [])
        #expect(w.update(running: [try session("b", pid: 1)], tabClosed: []).isEmpty, "/clear, /resume")
    }

    @Test func aSessionStillOpenElsewhereIsNotClosed() throws {
        var w = CloseWatch()
        let first = try session("a", pid: 1), second = try session("a", pid: 2, tty: "/dev/ttys002")
        _ = w.update(running: [first], tabClosed: [])
        #expect(w.update(running: [second], tabClosed: []).isEmpty, "resumed in another tab between two scans")
        #expect(ids(w.update(running: [], tabClosed: [])) == ["a"])
    }

    @Test func sessionsWithoutATerminalAreNobodysToClose() throws {
        var w = CloseWatch()
        _ = w.update(running: [try session("p", pid: 1, tty: nil), try session("q", pid: 2, entrypoint: "sdk-cli")], tabClosed: [])
        #expect(w.update(running: [], tabClosed: []).isEmpty)
    }
}
