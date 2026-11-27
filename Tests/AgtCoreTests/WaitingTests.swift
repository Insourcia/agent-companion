import AgtCore
import Foundation
import GRDB
import Testing

/// Session qui attend l'utilisateur : le registre de Claude Code (`status` = `waiting`, `waitingFor`) remonte
/// jusqu'à la fiche, avec un libellé et une durée.
@Suite struct WaitingTests {
    @Test func labelsNameWhatTheSessionWaitsFor() {
        #expect(Waiting.label("permission prompt") == "Attend une permission")
        #expect(Waiting.label("input needed") == "Attend ta réponse")
        #expect(Waiting.label("dialog open") == "Boîte de dialogue ouverte")
        // Une valeur inconnue d'une version future reste lisible.
        #expect(Waiting.label("something new") == "Attend ta réponse")
    }

    @Test func labelsCarryTheDuration() {
        let now: Int64 = 10_000_000
        #expect(Waiting.label("permission prompt", since: now - 30_000, now: now) == "Attend une permission")
        #expect(Waiting.label("permission prompt", since: now - 3 * 60_000, now: now) == "Attend une permission depuis 3 min")
        #expect(Waiting.label("input needed", since: now - 2 * 3_600_000, now: now) == "Attend ta réponse depuis 2 h")
        #expect(Waiting.label("input needed", since: nil, now: now) == "Attend ta réponse")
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
