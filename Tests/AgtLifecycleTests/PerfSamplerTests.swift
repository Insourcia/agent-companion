import AgtCore
@testable import AgtLive
import Foundation
import GRDB
import Testing

/// Performance view sampling: one row per minute, CPU derived from cumulative time deltas.
@Suite struct PerfSamplerTests {
    let pool: DatabasePool

    init() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-perf-\(UUID().uuidString)")
        pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir))
    }

    func session(_ id: String, pid: Int32 = 4242, cpu: Int64, kidsCpu: Int64 = 0, memory: Int64 = 500_000_000) -> LiveSession {
        let entry = try! JSONDecoder().decode(RegistryEntry.self, from: Data(#"{"pid":\#(pid),"sessionId":"\#(id)"}"#.utf8))
        return LiveSession(entry: entry, profileID: 1, configDir: "/tmp", startSec: 100, tty: nil, memory: memory,
                           childrenMemory: 200_000_000, cpuMs: cpu, childrenCpuMs: kidsCpu, children: [1, 2])
    }

    func rows() throws -> [Row] {
        try pool.read { try Row.fetchAll($0, sql: "SELECT * FROM perf_samples ORDER BY at, session_id") }
    }

    @Test func firstSampleHasNoCpuThenDeltaGivesPercentOfOneCore() throws {
        let p = PerfSampler()
        p.sample([session("a", cpu: 10_000)], skip: [], db: pool, now: 1_000_000)
        // 30 s of CPU in 60 s: 50 % of one core; child processes 120 s in 60 s: 200 %.
        p.sample([session("a", cpu: 40_000, kidsCpu: 120_000)], skip: [], db: pool, now: 1_060_000)
        let r = try rows()
        #expect(r.count == 2)
        #expect((r[0]["cpu_pct"] as Double?) == nil)
        #expect(r[0]["rss_bytes"] as Int64 == 500_000_000)
        #expect(r[0]["children"] as Int == 2)
        #expect(abs((r[1]["cpu_pct"] as Double) - 50) < 0.001)
        #expect(abs((r[1]["children_cpu_pct"] as Double) - 200) < 0.001)
        let sys = try pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM perf_system") }
        #expect(sys == 2)
    }

    @Test func writesAtMostOncePerInterval() throws {
        let p = PerfSampler()
        p.sample([session("a", cpu: 0)], skip: [], db: pool, now: 1_000_000)
        p.sample([session("a", cpu: 5_000)], skip: [], db: pool, now: 1_005_000)
        p.sample([session("a", cpu: 9_000)], skip: [], db: pool, now: 1_059_999)
        #expect(try rows().count == 1)
    }

    @Test func aDropInChildrenTimeCountsAsZero() throws {
        let p = PerfSampler()
        p.sample([session("a", cpu: 0, kidsCpu: 90_000)], skip: [], db: pool, now: 1_000_000)
        // A child process exited: the cumulative total goes down.
        p.sample([session("a", cpu: 6_000, kidsCpu: 20_000)], skip: [], db: pool, now: 1_060_000)
        let r = try rows()
        #expect((r[1]["children_cpu_pct"] as Double) == 0)
        #expect(abs((r[1]["cpu_pct"] as Double) - 10) < 0.001)
    }

    @Test func skippedSessionsAreNotRecorded() throws {
        let p = PerfSampler()
        p.sample([session("a", cpu: 0), session("fork", pid: 99, cpu: 0)], skip: ["fork"], db: pool, now: 1_000_000)
        #expect(try rows().map { $0["session_id"] as String } == ["a"])
    }

    @Test func oldRowsArePruned() throws {
        let p = PerfSampler()
        let old: Int64 = 1_000_000
        p.sample([session("a", cpu: 0)], skip: [], db: pool, now: old)
        p.sample([session("a", cpu: 0)], skip: [], db: pool, now: old + PerfSampler.retention + 3_600_000)
        #expect(try rows().count == 1)
        let sys = try pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM perf_system") }
        #expect(sys == 1)
    }

    @Test func systemStatsReadTheMac() {
        let s = SystemStats.read()
        #expect(s.memTotal > 0)
        #expect(s.memUsed > 0 && s.memUsed <= s.memTotal)
        #expect(s.cpuCount > 0)
    }
}
