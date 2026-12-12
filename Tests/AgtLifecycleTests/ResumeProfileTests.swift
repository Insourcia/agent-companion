import AgtCore
import AgtIngest
@testable import AgtLifecycle
import Foundation
import GRDB
import Testing

/// Which profile a session resumes in, and the copies the choice is made from.
@Suite(.serialized) struct ResumeProfileTests {
    func profileDir(_ sb: LSandbox, _ p: String) -> String { sb.root.appendingPathComponent(p).path }

    func profileID(_ sb: LSandbox, _ p: String) throws -> Int64 {
        try sb.pool.read { try Int64.fetchOne($0, sql: "SELECT id FROM profiles WHERE config_dir=?", arguments: [profileDir(sb, p)]) ?? -1 }
    }

    @Test func theRemoteControlSnapshotIsNotACopy() throws {
        let sb = try LSandbox()
        let lines = [sb.line("u1", nil, T1, "premier"), sb.line("u2", "u1", T1, "deuxième")]
        try sb.write("p2", T1, lines)
        let mirror = sb.dir("p2").appendingPathComponent("\(T1)/remote-control/\(T1).jsonl")
        try FileManager.default.createDirectory(at: mirror.deletingLastPathComponent(), withIntermediateDirectories: true)
        try lines.joined().write(to: mirror, atomically: true, encoding: .utf8)
        try sb.ingester.fullScan()
        #expect(try sb.count("SELECT count(*) FROM session_copies WHERE session_id=? AND is_subagent=0", [T1]) == 1)

        // Indexed as a copy by an earlier version: forgotten at the next scan, the file stays.
        let p2 = try profileID(sb, "p2")
        try sb.pool.write { db in
            try db.execute(sql: "INSERT INTO session_copies(session_id, profile_id, transcript_path, is_subagent, state) VALUES(?,?,?,0,'identical')",
                           arguments: [T1, p2, mirror.path])
        }
        try sb.ingester.fullScan()
        #expect(try sb.count("SELECT count(*) FROM session_copies WHERE session_id=? AND is_subagent=0", [T1]) == 1)
        #expect(FileManager.default.fileExists(atPath: mirror.path))
    }

    @Test func runningElseAsleepElseMostCompleteCopy() throws {
        let sb = try LSandbox()
        let lines = [sb.line("u1", nil, T1, "premier"), sb.line("u2", "u1", T1, "deuxième")]
        try sb.write("p1", T1, lines)
        try sb.write("p2", T1, lines)
        try sb.ingester.fullScan()
        let p1 = try profileID(sb, "p1"), p2 = try profileID(sb, "p2")

        // Identical copies: the one written last wins (where the session last ran).
        try sb.pool.write { db in
            try db.execute(sql: "UPDATE session_copies SET last_ingested_at=2000 WHERE session_id=? AND profile_id=?", arguments: [T1, p2])
            try db.execute(sql: "UPDATE session_copies SET last_ingested_at=1000 WHERE session_id=? AND profile_id=?", arguments: [T1, p1])
        }
        var r = try sb.pool.read { try Queries.resumeProfile($0, sessionID: T1) }
        #expect(r?.profileID == p2 && r?.reason == .mostComplete && r?.label == "p2")
        #expect(try sb.lifecycle.target(T1).configDir == profileDir(sb, "p2"))

        // Put to sleep in p1: it resumes there, and the detail's command says so.
        try sb.pool.write { db in
            try db.execute(sql: "INSERT INTO sleep_states(session_id, slept_at, profile_id) VALUES(?, 1, ?)", arguments: [T1, p1])
        }
        r = try sb.pool.read { try Queries.resumeProfile($0, sessionID: T1) }
        #expect(r?.profileID == p1 && r?.reason == .asleep)
        #expect(try sb.lifecycle.target(T1).configDir == profileDir(sb, "p1"))
        let detail = try sb.pool.read { try Queries.detail($0, id: T1) }
        #expect(detail?.resumeProfile?.profileID == p1)

        // Running in p2: the process wins.
        try sb.pool.write { db in
            try db.execute(sql: "INSERT INTO live_processes(pid, proc_start, session_id, profile_id, seen_at) VALUES(1, 1, ?, ?, 1)", arguments: [T1, p2])
        }
        r = try sb.pool.read { try Queries.resumeProfile($0, sessionID: T1) }
        #expect(r?.profileID == p2 && r?.reason == .running)

        // Neither: the copy with more messages wins over the one written last.
        try sb.pool.write { db in
            try db.execute(sql: "DELETE FROM live_processes")
            try db.execute(sql: "DELETE FROM sleep_states")
        }
        try sb.write("p1", T1, lines + [sb.line("u3", "u2", T1, "troisième")])
        try sb.ingester.fullScan()
        try sb.pool.write { db in
            try db.execute(sql: "UPDATE session_copies SET last_ingested_at=1 WHERE session_id=? AND profile_id=?", arguments: [T1, p1])
        }
        r = try sb.pool.read { try Queries.resumeProfile($0, sessionID: T1) }
        #expect(r?.profileID == p1 && r?.reason == .mostComplete)
    }

    @Test func aChosenProfileUsesItsCopyEvenBeforeItIsIndexed() throws {
        let sb = try LSandbox()
        try sb.write("p1", T1, [sb.line("u1", nil, T1, "premier")])
        try sb.ingester.fullScan()
        let t1 = try sb.lifecycle.target(T1, configDir: profileDir(sb, "p1"))
        #expect(t1.transcript == sb.file("p1", T1).path && t1.profileLabel == "p1")
        // No copy in p2 yet: no transcript, so the resume is refused rather than opening an empty session.
        let none = try sb.lifecycle.target(T1, configDir: profileDir(sb, "p2"))
        #expect(none.transcript == nil)
        #expect(throws: AgtError.self) { try sb.lifecycle.checkResumable(none) }
        // Copied there by `Transfer.move`, not rescanned yet: found on disk.
        try sb.write("p2", T1, [sb.line("u1", nil, T1, "premier")])
        let t2 = try sb.lifecycle.target(T1, configDir: profileDir(sb, "p2"))
        #expect(t2.transcript == sb.file("p2", T1).path && t2.configDir == profileDir(sb, "p2"))
        #expect(t2.resumeCommand.contains("CLAUDE_CONFIG_DIR=\(shellQuoted(profileDir(sb, "p2")))"))
    }
}
