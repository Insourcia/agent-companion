import AgtCore
import Foundation
import GRDB
import Testing

/// Closing time of a session, on a temporary database and made-up transcripts.
@Suite struct SessionEndsTests {
    static let now: Int64 = 1_796_000_000_000
    static let minute: Int64 = 60_000

    let paths = tempPaths()
    let pool: DatabasePool

    init() throws {
        pool = try AgtDatabase.openWriter(paths: paths)
        try pool.write { db in
            try db.execute(sql: "INSERT INTO profiles(id, agent, config_dir, label) VALUES(1, 'claude-code', '/c/1', 'one'), (2, 'opencode', '/c/2', 'opencode')")
        }
    }

    /// A session whose transcript was last written at `written` (nil: no file).
    func session(_ id: String, last: Int64, written: Int64?, profile: Int = 1) throws {
        let file = paths.database.deletingLastPathComponent().appendingPathComponent("\(id)-\(profile).jsonl")
        if let written {
            try Data("{}\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(written) / 1000)], ofItemAtPath: file.path)
        }
        try pool.write { db in
            try db.execute(sql: "INSERT INTO sessions(id, last_message_at, message_count) VALUES(?, ?, 2) ON CONFLICT(id) DO NOTHING", arguments: [id, last])
            try db.execute(sql: "INSERT INTO session_copies(session_id, profile_id, transcript_path) VALUES(?, ?, ?)", arguments: [id, profile, file.path])
        }
    }

    /// What a scan does: rewrites the running sessions, then records.
    func scan(_ ids: [String], at: Int64) throws {
        try pool.write { db in
            let before = try SessionEnds.running(db)
            try db.execute(sql: "DELETE FROM live_processes")
            for (i, id) in ids.enumerated() {
                try db.execute(sql: "INSERT INTO live_processes(pid, proc_start, session_id, seen_at) VALUES(?, 1, ?, ?)", arguments: [100 + i, id, at])
            }
            try SessionEnds.record(db, before: before, now: at)
        }
    }

    func ended(_ id: String) throws -> Int64? {
        try pool.read { try Int64.fetchOne($0, sql: "SELECT ended_at FROM sessions WHERE id=?", arguments: [id]) }
    }

    @Test func closingIsRecordedAndReopeningClearsIt() throws {
        try session("a", last: Self.now, written: nil)
        try scan(["a"], at: Self.now)
        #expect(try ended("a") == nil)
        try scan([], at: Self.now + Self.minute)
        #expect(try ended("a") == Self.now + Self.minute)
        // Later scans do not move it.
        try scan([], at: Self.now + 5 * Self.minute)
        #expect(try ended("a") == Self.now + Self.minute)
        #expect(try pool.read { try Queries.detail($0, id: "a") }?.summary.endedAt == Self.now + Self.minute)
        try scan(["a"], at: Self.now + 9 * Self.minute)
        #expect(try ended("a") == nil)
    }

    @Test func daemonRestartKeepsTheLastTimeSeen() throws {
        try session("gone", last: Self.now, written: nil)
        try session("still", last: Self.now, written: nil)
        try scan(["gone", "still"], at: Self.now + Self.minute)
        try pool.write { db in
            try SessionEnds.carryOver(db)
            try db.execute(sql: "DELETE FROM live_processes")
        }
        try scan(["still"], at: Self.now + 60 * Self.minute)
        #expect(try ended("gone") == Self.now + Self.minute)
        #expect(try ended("still") == nil)
    }

    @Test func olderSessionsTakeTheLastWriteOfTheirTranscript() throws {
        try session("old", last: Self.now - 90 * Self.minute, written: Self.now - 30 * Self.minute)
        try session("open", last: Self.now, written: Self.now)
        try session("lost", last: Self.now, written: nil)
        try scan(["open"], at: Self.now)
        #expect(try SessionEnds.fill(pool, now: Self.now) == 1)
        #expect(try ended("old") == Self.now - 30 * Self.minute)
        #expect(try ended("open") == nil)
        #expect(try ended("lost") == nil)
        #expect(try SessionEnds.fill(pool, now: Self.now) == 0)
    }

    @Test func messagesAfterTheTimeMoveIt() throws {
        try session("p", last: Self.now - 10 * Self.minute, written: Self.now - 10 * Self.minute)
        try SessionEnds.fill(pool, now: Self.now)
        try pool.write { try $0.execute(sql: "UPDATE sessions SET last_message_at=? WHERE id='p'", arguments: [Self.now]) }
        // The file date can be a little behind the message: the time is never before the last message.
        #expect(try SessionEnds.fill(pool, now: Self.now + Self.minute) == 1)
        #expect(try ended("p") == Self.now)
        #expect(try SessionEnds.fill(pool, now: Self.now + Self.minute) == 0)
    }

    @Test func sleepingSessionClosedWhenPutToSleep() throws {
        try session("s", last: Self.now - 60 * Self.minute, written: Self.now)
        try pool.write { try $0.execute(sql: "INSERT INTO sleep_states(session_id, slept_at) VALUES('s', ?)", arguments: [Self.now - 20 * Self.minute]) }
        try SessionEnds.fill(pool, now: Self.now)
        #expect(try ended("s") == Self.now - 20 * Self.minute)
    }

    /// opencode keeps every session in one database file: its date says nothing about one of them.
    @Test func otherAgentsKeepNoTime() throws {
        try session("o", last: Self.now, written: Self.now, profile: 2)
        #expect(try SessionEnds.fill(pool, now: Self.now) == 0)
        #expect(try ended("o") == nil)
    }
}
