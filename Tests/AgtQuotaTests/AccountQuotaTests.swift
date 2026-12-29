import AgtCore
@testable import AgtQuota
import Foundation
import GRDB
import Testing

/// Per-account quotas (schema v8): two profiles of the same account have the same quotas. Made-up values.
@Suite struct AccountQuotaTests {
    func pool() throws -> DatabasePool {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-acct-\(UUID().uuidString)")
        let p = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir))
        try p.write { db in
            try db.execute(sql: """
                INSERT INTO profiles(id, config_dir, label, account_uuid) VALUES(1, '/p/.claude', 'claude', 'A'), (2, '/p/.claude-1', 'claude-1', 'A'),
                  (3, '/p/.claude-2', 'claude-2', 'B')
                """)
        }
        return p
    }
    let profiles: [QuotaService.Profile] = [.init(id: 1, configDir: "/p/.claude", label: "claude", accountUUID: "A"),
                                            .init(id: 2, configDir: "/p/.claude-1", label: "claude-1", accountUUID: "A"),
                                            .init(id: 3, configDir: "/p/.claude-2", label: "claude-2", accountUUID: "B")]

    @Test func aProfileWithAnExpiredTokenTakesTheReadingOfItsTwin() throws {
        let db = try pool()
        let svc = QuotaService(db: db)
        svc.profiles = { self.profiles }
        svc.tokenReader = { $0 == "/p/.claude" ? .found(.init(access: "vieux", expiresAt: nowMs() - 60_000)) : .found(.init(access: $0, expiresAt: nil)) }
        nonisolated(unsafe) var sent: [String] = []
        svc.fetcher = { tok in sent.append(tok); return .success([QuotaWindow(window: "seven_day", utilization: tok.hasSuffix("-1") ? 40 : 10, resetsAt: nil)]) }
        let r = svc.refresh(force: true)
        #expect(sent == ["/p/.claude-1", "/p/.claude-2"], "le jeton expiré ne part pas")
        #expect((r[1] ?? nil) == nil, "plus d'erreur : le relevé du même compte est repris")
        #expect(svc.state(1).sharedFrom == "claude-1")
        let cur = try db.read { try QuotaQueries.current($0) }
        #expect(cur.first { $0.profileID == 1 }?.windows.first?.utilization == 40)
        #expect(try db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM quota_readings WHERE account_uuid='A'") } == 2, "chaque relevé porte son compte")

        // The reading is picked up only once as long as there is no new one.
        sent = []
        svc.fetcher = { _ in .failure(.network("hors ligne")) }
        _ = svc.refresh(force: true)
        #expect(try db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM quota_readings WHERE profile_id=1") } == 1)
    }

    /// 82 % used halfway through the week runs out before the reset: the advice comes before 90 %.
    @Test func adviceWhenTheWeekIsOnCourseToRunOut() {
        let now = nowMs(), day: Int64 = 86_400_000
        func cur(_ id: Int64, _ used: Double) -> QuotaQueries.Current {
            QuotaQueries.Current(profileID: id, windows: [QuotaWindow(window: "seven_day", utilization: used, resetsAt: now + 3 * day)],
                                 source: "endpoint", readAt: now)
        }
        let labels: [Int64: String] = [1: "claude-1", 2: "claude-2"]
        #expect(QuotaQueries.advice([cur(1, 82), cur(2, 18)], labels: labels)[1]?.contains("empty around") == true)
        #expect(QuotaQueries.advice([cur(1, 40), cur(2, 18)], labels: labels)[1] == nil, "on pace: no advice")
    }

    @Test func adviceNeverPointsToTheSameAccount() {
        let full = QuotaQueries.Current(profileID: 1, windows: [QuotaWindow(window: "seven_day", utilization: 95, resetsAt: nil)], source: "endpoint", readAt: 1)
        let twin = QuotaQueries.Current(profileID: 2, windows: [QuotaWindow(window: "seven_day", utilization: 10, resetsAt: nil)], source: "endpoint", readAt: 1)
        let other = QuotaQueries.Current(profileID: 3, windows: [QuotaWindow(window: "seven_day", utilization: 30, resetsAt: nil)], source: "endpoint", readAt: 1)
        let labels: [Int64: String] = [1: "claude", 2: "claude-1", 3: "claude-2"]
        let accounts: [Int64: String] = [1: "A", 2: "A", 3: "B"]
        #expect(QuotaQueries.advice([full, twin, other], labels: labels, accounts: accounts)[1]?.contains("move sessions to claude-2") == true)
        #expect(QuotaQueries.advice([full, twin], labels: labels, accounts: accounts)[1]?.contains("no other profile") == true)
    }

    @Test func ledgerAddsUpTheProfilesOfOneAccount() throws {
        let db = try pool()
        let now = Date()
        let ts = Int64(now.timeIntervalSince1970 * 1000) - 60_000
        try db.write { db in
            try db.execute(sql: "INSERT INTO sessions(id) VALUES('s1'), ('s2'), ('s3')")
            try db.execute(sql: """
                INSERT INTO session_copies(id, session_id, profile_id, transcript_path, is_subagent)
                VALUES(1, 's1', 1, '/a.jsonl', 0), (2, 's2', 2, '/b.jsonl', 0), (3, 's3', 3, '/c.jsonl', 0)
                """)
            // 1 M of plain input on Opus 5.5 per response: $5 each.
            for copy in [1, 2, 3] {
                try db.execute(sql: """
                    INSERT INTO messages(uuid, session_id, type, ts, model, tokens_in, tokens_out, copy_id, cache_write, cache_write_1h, cache_read)
                    VALUES(?, ?, 'assistant', ?, 'claude-opus-5-5', 1000000, 0, ?, 0, 0, 0)
                    """, arguments: ["m\(copy)", "s\(copy)", ts, copy])
            }
        }
        let a = try db.read { try UsageLedger.load($0, profileID: 1, now: now) }.mix(days: 30, now: now)
        let b = try db.read { try UsageLedger.load($0, profileID: 3, now: now) }.mix(days: 30, now: now)
        #expect(a.input == 2_000_000, "claude et claude-1 : un seul compte, donc un seul abonnement")
        #expect(b.input == 1_000_000)
    }

    @Test func pickerPrefersThePinThenTheMostHeadroom() {
        let now = nowMs()
        func cur(_ id: Int64, five: Double?, week: Double, age: Int64 = 0) -> QuotaQueries.Current {
            var w = [QuotaWindow(window: "seven_day", utilization: week, resetsAt: nil)]
            if let five { w.append(QuotaWindow(window: "five_hour", utilization: five, resetsAt: nil)) }
            return .init(profileID: id, windows: w, source: "endpoint", readAt: now - age)
        }
        let c: [ProfilePicker.Candidate] = [.init(id: 1, configDir: "/p/1"), .init(id: 2, configDir: "/p/2"), .init(id: 3, configDir: "/p/3")]
        // 1: wide week but nearly empty session; 2: Ultra without a 5 h window; 3: stale reading.
        let readings = [cur(1, five: 90, week: 20), cur(2, five: nil, week: 40), cur(3, five: 0, week: 0, age: 2 * 3_600_000)]
        #expect(ProfilePicker.pick(c, current: readings, pinned: nil, now: now)?.id == 2)
        #expect(ProfilePicker.pick(c, current: readings, pinned: 1, now: now)?.id == 1, "l'épingle l'emporte")
        #expect(ProfilePicker.pick(c, current: [cur(3, five: 0, week: 0, age: 2 * 3_600_000)], pinned: nil, now: now) == nil,
                "rien de récent : claude part comme avant")
    }
}
