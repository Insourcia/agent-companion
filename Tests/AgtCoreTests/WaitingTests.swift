import AgtCore
import Foundation
import GRDB
import Testing

/// Session waiting for the user: Claude Code's registry (`status` = `waiting`, `waitingFor`) flows up
/// to the card, with a label and a duration.
@Suite struct WaitingTests {
    @Test func labelsNameWhatTheSessionWaitsFor() {
        #expect(Waiting.label("permission prompt") == "Waiting for permission")
        #expect(Waiting.label("input needed") == "Waiting for your reply")
        #expect(Waiting.label("dialog open") == "Dialog open")
        // An unknown value from a future version stays readable.
        #expect(Waiting.label("something new") == "Waiting for your reply")
    }

    @Test func labelsCarryTheDuration() {
        let now: Int64 = 10_000_000
        #expect(Waiting.label("permission prompt", since: now - 30_000, now: now) == "Waiting for permission")
        #expect(Waiting.label("permission prompt", since: now - 3 * 60_000, now: now) == "Waiting for permission for 3 min")
        #expect(Waiting.label("input needed", since: now - 2 * 3_600_000, now: now) == "Waiting for your reply for 2 h")
        #expect(Waiting.label("input needed", since: nil, now: now) == "Waiting for your reply")
    }

    @Test func theSummaryCarriesTheWaitingState() throws {
        let pool = try AgtDatabase.openWriter(paths: tempPaths())
        try pool.write { db in
            try db.execute(sql: "INSERT INTO sessions(id, last_message_at) VALUES('s-wait', ?), ('s-busy', ?)", arguments: [nowMs(), nowMs()])
            try db.execute(sql: """
                INSERT INTO live_processes(pid, proc_start, session_id, status, waiting_for, status_since)
                VALUES(101, 1, 's-wait', 'waiting', 'permission prompt', 1234), (102, 1, 's-busy', 'busy', NULL, 99)
                """)
        }
        let wait = try #require(try pool.read { try Queries.summary($0, id: "s-wait") })
        #expect(wait.isWaiting)
        #expect(wait.waitingFor == "permission prompt")
        #expect(wait.statusSince == 1234)
        let busy = try #require(try pool.read { try Queries.summary($0, id: "s-busy") })
        #expect(!busy.isWaiting)
        #expect(busy.liveStatus == "busy")
    }
}
