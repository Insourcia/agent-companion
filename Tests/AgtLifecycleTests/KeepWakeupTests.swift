import AgtCore
@testable import AgtLifecycle
@testable import AgtLive
import Foundation
import Testing

/// A session closed with a one-shot wake-up to come is kept for it, and forgotten as a closed session when it is cancelled.
@Suite(.serialized) struct KeepWakeupTests {
    let sid = "bbbbbbbb-2222-4222-8222-222222222222"

    func closed(_ sb: LSandbox, next: Int64?, recurring: Bool = false) throws -> LiveSession {
        let format = ScheduledWakeupsTests()
        let wakeup = next.map { format.create("c1", at: nowMs() - 60_000, next: $0, recurring: recurring) + "\n" }
        try sb.write("p1", sid, [sb.line("u1", nil, sid, "check the pipeline")] + (wakeup.map { [$0] } ?? []))
        _ = try sb.ingester.fullScan()
        let json = #"{"pid":999999,"sessionId":"\#(sid)","cwd":"\#(sb.project)","kind":"interactive","entrypoint":"cli"}"#
        let profile = try sb.count("SELECT id FROM profiles WHERE config_dir=?", [sb.root.appendingPathComponent("p1").path])
        return LiveSession(entry: try JSONDecoder().decode(RegistryEntry.self, from: Data(json.utf8)), profileID: Int64(profile),
                           configDir: sb.root.appendingPathComponent("p1").path, startSec: 1, tty: "/dev/ttys999", memory: 0,
                           childrenMemory: 0, cpuMs: 0, children: [])
    }
    func asleep(_ sb: LSandbox) throws -> Int { try sb.count("SELECT count(*) FROM sleep_states WHERE session_id=?", [sid]) }
    func plans(_ sb: LSandbox) throws -> [ScheduledWake.Plan] { try sb.pool.read { try ScheduledWake.plans($0) } }

    @Test func keptWithItsPlanAndItsResumeCommand() throws {
        let sb = try LSandbox(), at = nowMs() + 3_600_000
        let l = try closed(sb, next: at)
        #expect(try sb.lifecycle.keepWakeup(ofClosed: l)?.at == at)
        #expect(try asleep(sb) == 1)
        #expect(try sb.count("SELECT count(*) FROM sleep_states WHERE session_id=? AND tty IS NULL AND resume_command LIKE '%--resume%'", [sid]) == 1)
        #expect(try plans(sb).map(\.closed) == [true])
        #expect(try sb.count("SELECT count(*) FROM sleep_history") == 0, "no memory was freed by us: not a sleep to count")
        #expect(try sb.lifecycle.keepWakeup(ofClosed: l) == nil, "told once")
        sb.lifecycle.clearSleep([sid])
        #expect(try asleep(sb) == 0)
        #expect(try sb.count("SELECT count(*) FROM sleep_history") == 0)
    }

    @Test func nothingToKeepWithoutAOneShotToCome() throws {
        let none = try LSandbox()
        #expect(try none.lifecycle.keepWakeup(ofClosed: closed(none, next: nil)) == nil)
        let past = try LSandbox()
        #expect(try past.lifecycle.keepWakeup(ofClosed: closed(past, next: nowMs() - 30_000)) == nil)
        let recurring = try LSandbox()
        #expect(try recurring.lifecycle.keepWakeup(ofClosed: closed(recurring, next: nowMs() + 60_000, recurring: true)) == nil)
        for sb in [none, past, recurring] {
            #expect(try asleep(sb) == 0)
            #expect(try plans(sb).isEmpty)
        }
    }

    @Test func aSessionPutToSleepKeepsItsOwnState() throws {
        let sb = try LSandbox(), at = nowMs() + 3_600_000
        let l = try closed(sb, next: at)
        try sb.pool.write { db in
            try db.execute(sql: "INSERT INTO sleep_states(session_id, slept_at, resume_command, reason, tty) VALUES(?,?,?,?,?)",
                           arguments: [sid, nowMs(), "claude --resume \(sid)", "manual", "/dev/ttys999"])
            try ScheduledWake.set(db, .init(session: sid, at: at, createdAt: 1))
        }
        #expect(try sb.lifecycle.keepWakeup(ofClosed: l) == nil)
        #expect(try plans(sb) == [.init(session: sid, at: at, createdAt: 1)])
    }

    @Test func aSessionBeingStoppedOrOpenedIsLeftToThatRequest() throws {
        let sb = try LSandbox()
        #expect(!sb.lifecycle.isMoving(sid))
        #expect(sb.lifecycle.stopping.join(sid) == nil)
        #expect(sb.lifecycle.isMoving(sid))
        sb.lifecycle.stopping.end(sid)
        #expect(sb.lifecycle.relocating.begin(sid))
        #expect(sb.lifecycle.isMoving(sid))
        sb.lifecycle.relocating.end(sid)
        #expect(!sb.lifecycle.isMoving(sid))
        sb.lifecycle.clearSleep([sid])
        #expect(sb.lifecycle.justReopened(sid))
        #expect(!sb.lifecycle.justReopened(sid, now: nowMs() + 121_000))
    }
}
