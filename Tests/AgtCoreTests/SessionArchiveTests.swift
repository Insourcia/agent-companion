import AgtCore
import Foundation
import GRDB
import Testing

/// Sessions put aside by the user, on a temporary database.
@Suite struct SessionArchiveTests {
    static let now: Int64 = 1_796_000_000_000

    let pool: DatabasePool

    init() throws {
        pool = try AgtDatabase.openWriter(paths: tempPaths())
        try pool.write { db in
            try db.execute(sql: "INSERT INTO profiles(id, agent, config_dir, label) VALUES(1, 'claude-code', '/c/1', 'one')")
            for id in ["open", "asleep", "stopped", "gone"] {
                try db.execute(sql: "INSERT INTO sessions(id, last_message_at, message_count) VALUES(?, ?, 2)", arguments: [id, Self.now])
                try db.execute(sql: "INSERT INTO session_copies(session_id, profile_id, transcript_path, state) VALUES(?, 1, ?, ?)",
                               arguments: [id, "/t/\(id)", id == "gone" ? "gone" : "identical"])
            }
            try db.execute(sql: "INSERT INTO live_processes(pid, proc_start, session_id) VALUES(10, ?, 'open')", arguments: [Self.now / 1000 - 3600])
            try db.execute(sql: "INSERT INTO sleep_states(session_id, slept_at, reason) VALUES('asleep', ?, 'manual')", arguments: [Self.now])
        }
    }

    func ids(_ scope: SessionFilter.Scope) throws -> Set<String> {
        var f = SessionFilter(); f.scope = scope
        return Set(try pool.read { try Queries.sessions($0, filter: f) }.map(\.id))
    }

    @Test func anArchivedSessionLeavesItsListAndKeepsItsState() throws {
        #expect(try ids(.asleep) == ["asleep"])
        #expect(try ids(.stopped) == ["stopped", "gone"])
        try pool.write { try SessionArchive.set($0, ["asleep", "gone"], on: true, now: Self.now + 1) }
        #expect(try ids(.asleep).isEmpty)
        #expect(try ids(.stopped) == ["stopped"])
        #expect(try ids(.archived) == ["asleep", "gone"])
        #expect(try ids(.all).count == 4)
        let s = try #require(try pool.read { try Queries.summary($0, id: "asleep") })
        #expect(s.state == .asleep && s.archivedAt == Self.now + 1)
        try pool.write { try SessionArchive.set($0, ["asleep"], on: false) }
        #expect(try ids(.asleep) == ["asleep"])
    }

    @Test func usingItAgainBringsItBack() throws {
        try pool.write { try SessionArchive.set($0, ["asleep", "stopped", "gone"], on: true, now: Self.now + 1) }
        #expect(try pool.write { try SessionArchive.release($0) } == 0)
        // Reopened.
        try pool.write { try $0.execute(sql: "INSERT INTO live_processes(pid, proc_start, session_id) VALUES(11, ?, 'asleep')", arguments: [Self.now / 1000 + 60]) }
        // Used without a process the scan can see (opencode, `claude -p`).
        try pool.write { try $0.execute(sql: "UPDATE sessions SET last_message_at=? WHERE id='stopped'", arguments: [Self.now + 5000]) }
        #expect(try pool.write { try SessionArchive.release($0) } == 2)
        #expect(try ids(.archived) == ["gone"])
    }

    /// Archiving an open session stops its process: a scan that still sees it must not cancel the archive.
    @Test func theProcessBeingStoppedDoesNotCancelTheArchive() throws {
        try pool.write { try SessionArchive.set($0, ["open"], on: true, now: Self.now + 1) }
        #expect(try pool.write { try SessionArchive.release($0) } == 0)
        #expect(try ids(.live) == ["open"])
        try pool.write { try $0.execute(sql: "DELETE FROM live_processes") }
        #expect(try ids(.archived) == ["open"])
    }

    @Test func aSessionNobodyKnowsIsRefused() throws {
        #expect(throws: AgtError.self) { try pool.write { try SessionArchive.set($0, ["asleep", "nope"], on: true) } }
        #expect(try ids(.archived).isEmpty)
    }
}
