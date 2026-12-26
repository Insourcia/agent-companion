import AgtCore
@testable import AgtLive
import Foundation
import Testing

/// "To read" ends with the visit of the tab, as iTerm2's events tell it.
@Suite(.serialized) struct ReadOnFocusTests {
    let sid = "eeeeeeee-5555-4555-8555-555555555555"

    /// A finished turn, in a session shown by iTerm2 session `tab-1`.
    func finished() throws -> (LSandbox, LiveService) {
        let sb = try LSandbox()
        let live = sb.lifecycle.live
        let entry = try JSONDecoder().decode(RegistryEntry.self, from: JSONSerialization.data(withJSONObject: ["pid": 1, "sessionId": sid, "status": "idle"]))
        live.current = [LiveSession(entry: entry, profileID: 1, configDir: "/tmp", startSec: 1, tty: "ttys001", memory: 0, childrenMemory: 0,
                                    cpuMs: 0, children: [])]
        live.currentTabs = [ITerm.Tab(window: 1, tab: 1, id: "tab-1", tty: "ttys001", name: nil)]
        try sb.pool.write { try $0.execute(sql: "INSERT INTO session_hooks(session_id, stop_at, updated_at) VALUES(?, 1000, 1000)", arguments: [sid]) }
        return (sb, live)
    }

    func unread(_ sb: LSandbox) throws -> Bool {
        try #require(try sb.pool.read { try HookState.fetchOne($0, key: sid) }).unread
    }

    @Test func aVisitReadsTheTurnAndACrossedTabDoesNot() throws {
        let (sb, live) = try finished()
        var changes = 0
        live.onChange = { if $0.contains("session_hooks") { changes += 1 } }
        // Crossed on the way to another tab.
        live.terminalShows(.session("tab-1"))
        #expect(live.shownSession() == sid)
        live.terminalShows(.session("tab-2"))
        #expect(live.shownSession() == nil)
        Thread.sleep(forTimeInterval: LiveService.readAfter + 0.4)
        #expect(try unread(sb) && changes == 0)
        // Stayed on.
        live.terminalShows(.session("tab-1"))
        // Up to 10 s: the whole suite running at once delays the background queue well past `readAfter`.
        let limit = Date().addingTimeInterval(10)
        while changes == 0, Date() < limit { Thread.sleep(forTimeInterval: 0.05) }
        #expect(try !unread(sb) && changes == 1)
        // Already read: nothing more to write or announce.
        live.markRead(sid)
        #expect(changes == 1)
    }

    @Test func nothingIsReadBehindAnotherApplication() throws {
        let (sb, live) = try finished()
        live.terminalShows(.session("tab-1"))
        live.terminalShows(.nothing)
        #expect(live.shownSession() == nil && live.frontTTY() == nil)
        Thread.sleep(forTimeInterval: LiveService.readAfter + 0.4)
        #expect(try unread(sb))
        live.terminalShows(.session("tab-1"))
        #expect(live.frontTTY() == "ttys001")
    }
}
