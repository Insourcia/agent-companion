import AgtCore
@testable import AgtLifecycle
import Foundation
import GRDB
import Testing

@Suite(.serialized) struct ProfileSwitchTests {
    let asleep = "bbbbbbbb-2222-4222-8222-222222222222"
    let stopped = "cccccccc-3333-4333-8333-333333333333"
    let old = "dddddddd-4444-4444-8444-444444444444"
    let elsewhere = "eeeeeeee-5555-4555-8555-555555555555"

    @Test func recentSessionsMoveAndWakeUpOnTheTarget() throws {
        let sb = try LSandbox()
        for id in [asleep, stopped, old] { try sb.write("p1", id, [sb.line("u-\(id)", nil, id, "bonjour")]) }
        try sb.write("p2", elsewhere, [sb.line("u-e", nil, elsewhere, "ailleurs")])
        try sb.ingester.fullScan()
        let now = nowMs()
        try sb.pool.write { db in
            try db.execute(sql: "UPDATE sessions SET last_message_at=?", arguments: [now - 3_600_000])
            try db.execute(sql: "UPDATE sessions SET last_message_at=? WHERE id=?", arguments: [now - 3 * 86_400_000, old])
            let p1 = try Int64.fetchOne(db, sql: "SELECT id FROM profiles WHERE config_dir LIKE '%/p1'")
            try db.execute(sql: "INSERT INTO sleep_states(session_id, slept_at, resume_command, cwd, profile_id) VALUES(?, 1, 'old', ?, ?)",
                           arguments: [asleep, sb.project, p1])
        }
        let from = try sb.transfer.profile("p1"), to = try sb.transfer.profile("p2")

        let plan = try sb.transfer.switchPlan(from: from, sinceHours: 24, now: now)
        #expect(Set(plan.map(\.id)) == [asleep, stopped], "the old session and the other profile's are left out")
        #expect(plan.first { $0.id == asleep }?.state == .asleep && plan.first { $0.id == stopped }?.state == .stopped)

        let done = Locked<[Transfer.SwitchItem]>([])
        sb.transfer.switchSessions([asleep, stopped], from: from, to: to, localOK: false) { i in done.mutate { $0.append(i) } }
        let out = Dictionary(uniqueKeysWithValues: done.value.map { ($0.id, $0.outcome) })
        #expect(out[asleep] == .asleepMoved && out[stopped] == .moved)
        for id in [asleep, stopped] { #expect(FileManager.default.fileExists(atPath: sb.file("p2", id).path)) }

        // The wake-up goes to the target profile, by the stored command and by `wake --here`.
        let resume = try sb.pool.read { try String.fetchOne($0, sql: "SELECT resume_command FROM sleep_states WHERE session_id=?", arguments: [asleep]) }
        #expect(resume?.contains("CLAUDE_CONFIG_DIR=\(sb.root.appendingPathComponent("p2").path)") == true)
        #expect(try sb.lifecycle.wakeHere(asleep).configDir == sb.root.appendingPathComponent("p2").path)
        #expect(try sb.transfer.switchPlan(from: from, sinceHours: 24, now: now).isEmpty, "nothing left to move from p1")
    }
}

final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T { lock.withLock { v } }
    func mutate(_ f: (inout T) -> Void) { lock.withLock { f(&v) } }
}
