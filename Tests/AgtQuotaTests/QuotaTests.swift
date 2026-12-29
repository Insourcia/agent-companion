import AgtCore
import AgtQuota
import Foundation
import GRDB
import Testing

/// Synthetic bodies: shape of `/api/oauth/usage` and of the statusline input, made-up values.
@Suite struct QuotaTests {
    let endpointBody = """
    {"five_hour":{"utilization":82.0,"resets_at":"2026-11-21T12:39:59.603015+00:00"},
     "seven_day":{"utilization":44.0,"resets_at":"2026-11-26T02:59:59.603040+00:00"},
     "seven_day_opus":null,
     "limits":[{"kind":"session","percent":82,"resets_at":"2026-11-21T12:39:59.603015+00:00"},
               {"kind":"weekly_scoped","percent":3,"resets_at":"2026-11-27T20:00:00+00:00","scope":{"model":{"id":null,"display_name":"Fable"}}}]}
    """

    func pool() throws -> DatabasePool {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-quota-\(UUID().uuidString)")
        let p = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir))
        try p.write { db in
            try db.execute(sql: "INSERT INTO profiles(id, config_dir, label) VALUES(1, '/tmp/p1', 'p1'), (2, '/tmp/p2', 'p2')")
        }
        return p
    }

    @Test func endpointWindowsAndScopedModels() throws {
        let w = try #require(QuotaParse.endpoint(Data(endpointBody.utf8)))
        #expect(w.map(\.window) == ["five_hour", "seven_day", "seven_day:Fable"])
        #expect(w[0].utilization == 82 && w[1].utilization == 44 && w[2].utilization == 3)
        // 12:39:59.603 UTC
        #expect(w[0].resetsAt == 1_795_264_799_603)
    }

    @Test func statuslineRateLimits() throws {
        let body = #"{"session_id":"x","rate_limits":{"five_hour":{"used_percentage":12.5,"resets_at":1795178400},"seven_day":{"used_percentage":40}}}"#
        let w = try #require(QuotaParse.statusline(Data(body.utf8)))
        #expect(w.count == 2)
        #expect(w.first { $0.window == "five_hour" }?.resetsAt == 1_795_178_400_000)
        #expect(QuotaParse.statusline(Data(#"{"model":{}}"#.utf8)) == nil)
    }

    @Test func keychainServiceNamesFollowClaudeCode() {
        // Values taken from Agent Burn's code (profile.rs tests).
        #expect(ClaudeKeychain.services(configDir: "/home/alice/.claude-work") == ["Claude Code-credentials-f0fc2950"])
        #expect(ClaudeKeychain.suffix("/home/alice/.claude") == "6952bbe3")
    }

    @Test func expiredTokenIsNeverSentAndNetworkFailureFallsBackToStatusline() throws {
        let db = try pool()
        let svc = QuotaService(db: db)
        svc.profiles = { [.init(id: 1, configDir: "/tmp/p1", label: "p1"), .init(id: 2, configDir: "/tmp/p2", label: "p2")] }
        nonisolated(unsafe) var sent: [String] = []
        svc.tokenReader = { dir in dir == "/tmp/p1" ? .found(.init(access: "jeton-p1", expiresAt: nowMs() + 60_000)) : .found(.init(access: "jeton-p2", expiresAt: nowMs() - 60_000)) }
        svc.fetcher = { tok in sent.append(tok); return .failure(.network("hôte injoignable")) }
        let r = svc.refresh(force: true)
        #expect(sent == ["jeton-p1"], "un jeton expiré ne part jamais")
        #expect((r[2] ?? nil)?.contains("expired") == true)
        #expect((r[1] ?? nil)?.contains("network") == true)
        // Fallback: profile 1's statusline provides a reading.
        let payload = #"{"rate_limits":{"five_hour":{"used_percentage":30,"resets_at":1795178400}}}"#
        #expect(try svc.ingestStatusline(configDir: "/tmp/p1", payload: Data(payload.utf8)))
        #expect(try svc.ingestStatusline(configDir: "/tmp/p1", payload: Data(payload.utf8)) == false, "une fois par minute au plus")
        let cur = try db.read { try QuotaQueries.current($0) }
        #expect(cur.count == 1 && cur[0].source == "statusline" && cur[0].windows.first?.utilization == 30)
    }

    @Test func freshEndpointWinsAndAdviceNamesTheProfileWithRoom() throws {
        let db = try pool()
        let svc = QuotaService(db: db)
        svc.profiles = { [.init(id: 1, configDir: "/tmp/p1", label: "p1"), .init(id: 2, configDir: "/tmp/p2", label: "p2")] }
        svc.tokenReader = { _ in .found(.init(access: "t", expiresAt: nil)) }
        let low = #"{"five_hour":{"utilization":20,"resets_at":null},"seven_day":{"utilization":30}}"#
        svc.fetcher = { _ in .success(QuotaParse.endpoint(Data(self.endpointBody.utf8))!) }
        svc.refresh(profile: 1, force: true)
        svc.fetcher = { _ in .success(QuotaParse.endpoint(Data(low.utf8))!) }
        svc.refresh(profile: 2, force: true)
        let cur = try db.read { try QuotaQueries.current($0) }
        #expect(cur.allSatisfy { $0.source == "endpoint" })
        let advice = QuotaQueries.advice(cur, labels: [1: "p1", 2: "p2"])
        #expect(advice[1]?.contains("p2 still has 80 % over 5 h, 70 % over the week") == true)
        #expect(advice[2] == nil)
    }

    @Test func statuslineHookChainsAndRestoresThePreviousCommand() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("agco-sl-\(UUID().uuidString)")
        let profile = support.appendingPathComponent("profil")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try #"{"model":"x","statusLine":{"type":"command","command":"/usr/local/bin/ma-statusline","padding":0}}"#
            .write(to: profile.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        let prev = try StatuslineHook.install(support, configDir: profile.path, agtPath: "/bin/echo")
        #expect(prev == "/usr/local/bin/ma-statusline")
        #expect(StatuslineHook.installed(support, configDir: profile.path))
        let script = try String(contentsOf: StatuslineHook.scriptURL(support, configDir: profile.path), encoding: .utf8)
        #expect(script.contains("statusline-report"))
        // Reinstalling does not lose the original command.
        try StatuslineHook.install(support, configDir: profile.path, agtPath: "/bin/echo")
        try StatuslineHook.uninstall(support, configDir: profile.path)
        let back = try JSONSerialization.jsonObject(with: Data(contentsOf: profile.appendingPathComponent("settings.json"))) as? [String: Any]
        #expect((back?["statusLine"] as? [String: Any])?["command"] as? String == "/usr/local/bin/ma-statusline")
        #expect((back?["statusLine"] as? [String: Any])?["padding"] as? Int == 0)
        #expect(back?["model"] as? String == "x")
        #expect(FileManager.default.fileExists(atPath: profile.appendingPathComponent("settings.json.agt-bak").path))
    }

    @Test func thePreciseUseWinsExceptAtTheLimit() throws {
        let body = #"{"five_hour":{"utilization":100.0,"utilization_precise":99.2},"seven_day":{"utilization":64.0,"utilization_precise":63.1},"limits":[{"kind":"weekly_scoped","percent":8,"percent_precise":7.4,"scope":{"model":{"display_name":"Fable"}}}]}"#
        let w = try #require(QuotaParse.endpoint(Data(body.utf8)))
        #expect(w.map(\.window) == ["five_hour", "seven_day", "seven_day:Fable"])
        #expect(w.map(\.utilization) == [100, 63.1, 7.4])
    }
}
