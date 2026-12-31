import AgtCore
import AgtIngest
@testable import AgtLifecycle
import Foundation
import GRDB
import Testing

/// Resumed sessions follow the account, the model and the effort in use at the moment (`CurrentSetup`).
@Suite(.serialized) struct CurrentSetupTests {
    func dir(_ sb: LSandbox, _ p: String) -> String { sb.root.appendingPathComponent(p).path }

    /// A session in p1; the setup asks for p2, Opus and low.
    func sandbox(resumes: Bool = true) throws -> LSandbox {
        let sb = try LSandbox()
        try sb.write("p1", T1, [sb.line("u1", nil, T1, "bonjour"), sb.line("u2", "u1", T1, "suite")])
        try sb.ingester.fullScan()
        let p2 = try sb.transfer.profile("p2").id
        try sb.pool.write { try CurrentSetup(account: p2, model: "opus", effort: "low", resumes: resumes).save($0) }
        return sb
    }

    /// Last reply `ago` ms before now, whose cache lasts an hour.
    func reply(_ sb: LSandbox, ago: Int64, model: String) throws {
        try sb.pool.write { db in
            try db.execute(sql: "UPDATE messages SET type='assistant', role='assistant', ts=?, model=?, tokens_in=1000, tokens_out=10, cache_read=900, cache_write=100, cache_write_1h=100 WHERE uuid='u2'",
                           arguments: [nowMs() - ago, model])
        }
    }

    @Test func anOldSessionFollowsTheSetupAndIsCopiedFirst() throws {
        let sb = try sandbox()
        let t = try sb.lifecycle.wakeHere(T1)
        #expect(t.configDir == dir(sb, "p2") && t.model == "opus" && t.effort == "low")
        #expect(FileManager.default.fileExists(atPath: sb.file("p2", T1).path) && FileManager.default.fileExists(atPath: sb.file("p1", T1).path))
        #expect(t.resumeCommand.hasSuffix(" --effort low --model opus"))
        #expect(Lifecycle.storedModel(in: t.resumeCommand) == "opus")
    }

    @Test func aWarmSessionOnlyTakesTheEffort() throws {
        let sb = try sandbox()
        try reply(sb, ago: 600_000, model: "claude-opus-5-5")
        var t = try sb.lifecycle.wakeHere(T1)
        #expect(t.configDir == dir(sb, "p1") && t.model == nil && t.effort == "low")
        // Nothing at all with a model that loses its cache with the effort.
        try reply(sb, ago: 600_000, model: "claude-opus-4-8")
        t = try sb.lifecycle.wakeHere(T1)
        #expect(t.configDir == dir(sb, "p1") && t.model == nil && t.effort == nil)
        // An account at its limit: the warm cache is no reason to stay.
        let p1 = try sb.transfer.profile("p1").id
        try sb.pool.write { db in
            try db.execute(sql: #"INSERT INTO quota_readings(profile_id, "window", utilization, resets_at, source, read_at) VALUES(?, 'five_hour', 100, ?, 'endpoint', ?)"#,
                           arguments: [p1, nowMs() + 3_600_000, nowMs() - 60_000])
        }
        t = try sb.lifecycle.wakeHere(T1)
        #expect(t.configDir == dir(sb, "p2") && t.model == "opus")
    }

    @Test func aSessionPastItsCacheFollows() throws {
        let sb = try sandbox()
        try reply(sb, ago: 2 * 3_600_000, model: "claude-opus-5-5")
        #expect(try sb.lifecycle.wakeHere(T1).configDir == dir(sb, "p2"))
    }

    @Test func aSessionCanKeepItsOwnSettings() throws {
        let sb = try sandbox()
        #expect(try sb.lifecycle.wakeHere(T1, asIs: true).configDir == dir(sb, "p1"))
        try sb.pool.write { try CurrentSetup.setOwn($0, session: T1, on: true) }
        let t = try sb.lifecycle.wakeHere(T1)
        #expect(t.configDir == dir(sb, "p1") && t.model == nil && t.effort == nil)
        #expect(!FileManager.default.fileExists(atPath: sb.file("p2", T1).path))
        try sb.pool.write { try CurrentSetup.setOwn($0, session: T1, on: false) }
        #expect(try sb.lifecycle.wakeHere(T1).configDir == dir(sb, "p2"))
    }

    @Test func aProfilePinnedBeforeOnlyConcernsNewSessions() throws {
        let sb = try sandbox(resumes: false)
        #expect(try sb.lifecycle.wakeHere(T1).configDir == dir(sb, "p1"))
        try sb.pool.write { try $0.execute(sql: "DELETE FROM settings WHERE key=?", arguments: [CurrentSetup.key]) }
        let s = try sb.pool.read { try CurrentSetup.load($0) }
        #expect(s.account != nil && !s.resumes)
    }

    @Test func aChosenAccountAndAFailedCopyBothStillResume() throws {
        let sb = try sandbox()
        let own = try sb.lifecycle.target(T1)
        let chosen = sb.lifecycle.conform(own, accountChosen: true)
        #expect(chosen.configDir == dir(sb, "p1") && chosen.model == "opus" && chosen.effort == "low")
        sb.lifecycle.bringCopy = { _, _ in throw AgtError.refused("disk full") }
        let kept = sb.lifecycle.conform(own)
        #expect(kept.configDir == dir(sb, "p1") && kept.model == "opus")
    }

    @Test func theDetailSaysWhereItResumesAndThePastedCommandNeedsACopy() throws {
        let sb = try sandbox()
        var d = try #require(try sb.pool.read { try Queries.detail($0, id: T1) })
        #expect(d.resumeSetup?.account?.configDir == dir(sb, "p2") && d.resumeSetup?.reason == .current)
        #expect(d.resumeCommand?.contains(dir(sb, "p1")) == true && d.resumeCommand?.hasSuffix("--effort low --model opus") == true)
        try sb.transfer.bring(T1, to: try sb.transfer.profile("p2"))
        try sb.ingester.fullScan()
        d = try #require(try sb.pool.read { try Queries.detail($0, id: T1) })
        #expect(d.resumeCommand?.contains(dir(sb, "p2")) == true)
    }
}
