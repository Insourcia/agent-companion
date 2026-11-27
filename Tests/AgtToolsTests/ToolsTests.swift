import AgtCore
import AgtQuota
import AgtTools
import Foundation
import GRDB
import Testing

/// Profils synthétiques seulement : aucun `settings.json` réel n'est lu ni écrit.
@Suite struct ToolsTests {
    func profile() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-tools-\(UUID().uuidString)/.claude-essai")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let claude = #"""
        {"mcpServers":{
           "outil-http":{"type":"http","url":"https://u:p@mcp.exemple.org/v1?token=SECRET-URL","headers":{"Authorization":"Bearer SECRET-H"}},
           "outil-local":{"command":"npx","args":["-y","outil"],"env":{"API_KEY":"SECRET-ENV"}}},
         "projects":{"/tmp/projet-a":{"mcpServers":{"base":{"type":"stdio","command":"base-mcp"}}}}}
        """#
        try claude.write(to: dir.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
        let settings = #"{"model":"x","hooks":{"Stop":[{"hooks":[{"type":"command","command":"/bin/echo fin"}]}]}}"#
        try settings.write(to: dir.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        return dir
    }

    @Test func mcpServersNeverExposeSecrets() throws {
        let dir = try profile()
        let s = ToolsReader.mcpServers(profiles: [(dir.path, "essai")], projects: [])
        #expect(s.map(\.name) == ["base", "outil-http", "outil-local"])
        let text = String(decoding: try JSONEncoder().encode(s), as: UTF8.self)
        #expect(!text.contains("SECRET"), "aucune valeur secrète dans la sortie")
        let http = try #require(s.first { $0.name == "outil-http" })
        #expect(http.target == "https://mcp.exemple.org/v1" && http.headerKeys == ["Authorization"])
        #expect(s.first { $0.name == "outil-local" }?.envKeys == ["API_KEY"])
        #expect(s.first { $0.name == "base" }?.scope == "projet")
        #expect(ToolsReader.toolPrefix("claude.ai Slack") == "claude_ai_Slack")
    }

    @Test func hookEditorAddsRemovesAndRefusesAStaleFile() throws {
        let dir = try profile()
        let fp = HookEditor.fingerprint(configDir: dir.path)
        try HookEditor.add(configDir: dir.path, event: "PreToolUse", matcher: "Bash", command: "/bin/echo avant", expected: fp)
        try HookEditor.add(configDir: dir.path, event: "PreToolUse", matcher: "Bash", command: "/bin/echo encore", expected: nil)
        #expect(throws: ToolsFailure.self) { try HookEditor.add(configDir: dir.path, event: "PreToolUse", matcher: "Bash", command: "/bin/echo encore", expected: nil) }
        #expect(throws: ToolsFailure.self) { try HookEditor.add(configDir: dir.path, event: "Stop", matcher: nil, command: "x", expected: fp) }
        var hooks = ToolsReader.hooks(profiles: [(dir.path, "essai")])
        #expect(hooks.map { "\($0.event) \($0.matcher ?? "-") \($0.command ?? "")" } == [
            "PreToolUse Bash /bin/echo avant", "PreToolUse Bash /bin/echo encore", "Stop - /bin/echo fin"])
        // La commande attendue protège d'un décalage.
        #expect(throws: ToolsFailure.self) { try HookEditor.remove(configDir: dir.path, event: "PreToolUse", group: 0, index: 0, command: "autre", expected: nil) }
        try HookEditor.remove(configDir: dir.path, event: "PreToolUse", group: 0, index: 0, command: "/bin/echo avant", expected: nil)
        try HookEditor.remove(configDir: dir.path, event: "PreToolUse", group: 0, index: 0, command: "/bin/echo encore", expected: nil)
        hooks = ToolsReader.hooks(profiles: [(dir.path, "essai")])
        #expect(hooks.count == 1)
        let o = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("settings.json"))) as? [String: Any]
        #expect(o?["model"] as? String == "x" && (o?["hooks"] as? [String: Any])?["PreToolUse"] == nil)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("settings.json.agt-bak").path))
    }

    @Test func quotaAlertFiresOncePerWindowAtTheHighestThreshold() {
        let w = [QuotaWindow(window: "five_hour", utilization: 97, resetsAt: 1_795_264_799_603),
                 QuotaWindow(window: "seven_day", utilization: 40, resetsAt: nil)]
        let a = QuotaAlerts.crossed(profile: 1, windows: w, thresholds: [80, 95], sent: [])
        #expect(a.count == 1 && a[0].threshold == 95)
        #expect(QuotaAlerts.crossed(profile: 1, windows: w, thresholds: [80, 95], sent: [a[0].key]).isEmpty)
        // Nouvelle fenêtre (autre réinitialisation) : l'alerte revient.
        let next = [QuotaWindow(window: "five_hour", utilization: 85, resetsAt: 1_795_282_799_603)]
        #expect(QuotaAlerts.crossed(profile: 1, windows: next, thresholds: [80, 95], sent: [a[0].key]).first?.threshold == 80)
    }

    @Test func quotaServiceRecordsSentAlerts() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("agco-alert-\(UUID().uuidString)")
        let db = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: tmp))
        try db.write { try $0.execute(sql: "INSERT INTO profiles(id, config_dir, label) VALUES(1, '/tmp/p1', 'p1')") }
        let svc = QuotaService(db: db)
        svc.profiles = { [.init(id: 1, configDir: "/tmp/p1", label: "p1")] }
        svc.tokenReader = { _ in .found(.init(access: "t", expiresAt: nil)) }
        svc.fetcher = { _ in .success([QuotaWindow(window: "five_hour", utilization: 91, resetsAt: 1_795_264_799_603)]) }
        nonisolated(unsafe) var got: [QuotaAlert] = []
        svc.onAlert = { got.append($0) }
        svc.refresh(profile: 1, force: true)
        svc.refresh(profile: 1, force: true)
        #expect(got.count == 1 && got[0].threshold == 80)
        try db.write { try $0.execute(sql: "INSERT INTO settings(key, value) VALUES('quota.alerts.enabled', 'false')") }
        svc.fetcher = { _ in .success([QuotaWindow(window: "seven_day", utilization: 99, resetsAt: nil)]) }
        svc.refresh(profile: 1, force: true)
        #expect(got.count == 1, "alertes coupées par le réglage")
    }

    @Test func projectCostIsSplitByTokensOfThePeriod() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("agco-cost-\(UUID().uuidString)")
        let db = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: tmp))
        try db.write { db in
            try db.execute(sql: "INSERT INTO projects(id, cwd) VALUES(1, '/tmp/a'), (2, '/tmp/b')")
            try db.execute(sql: "INSERT INTO sessions(id, project_id, cost_usd) VALUES('s1', 1, 10.0), ('s2', 2, NULL)")
            try db.execute(sql: """
                INSERT INTO messages(uuid, session_id, type, ts, tokens_in, tokens_out) VALUES
                ('m1','s1','assistant',100,300,0), ('m2','s1','assistant',2000,100,0), ('m3','s2','assistant',2000,50,0)
                """)
        }
        let c = try db.read { try CostQueries.byProject($0, since: 1000) }
        #expect(c.count == 2)
        #expect(c[0].project == "/tmp/a" && abs((c[0].costUSD ?? 0) - 2.5) < 0.001, "100 tokens sur 400 : un quart des 10 $")
        #expect(c[1].costUSD == nil && c[1].tokens == 50)
    }

    /// Commandes relevées le 23/11 sur les sessions ouvertes : `npx` devient `npm exec`, `uvx` devient `uv tool uvx`.
    @Test func aServerCopyIsRecognisedWhateverItsLauncherAndVersion() {
        let bw = ToolsReader.signature("npx -y @bitwarden/mcp-server@2026.7.0")
        #expect(bw == "@bitwarden/mcp-server")
        #expect(ToolsReader.matches(signature: bw!, argv: ["npm", "exec", "@bitwarden/mcp-server@2026.7.0"]))
        // Titre réécrit par npm : une seule chaîne.
        #expect(ToolsReader.matches(signature: bw!, argv: ["npm exec @bitwarden/mcp-server@2026.7.0", ""]))
        let ddg = ToolsReader.signature("uvx duckduckgo-mcp-server")
        #expect(ddg == "duckduckgo-mcp-server")
        #expect(ToolsReader.matches(signature: ddg!, argv: ["/opt/homebrew/bin/uv", "tool", "uvx", "duckduckgo-mcp-server"]))
        let pw = ToolsReader.signature("npx @playwright/mcp@latest --isolated")
        #expect(pw == "@playwright/mcp")
        #expect(!ToolsReader.matches(signature: pw!, argv: ["npm", "exec", "@modelcontextprotocol/server-memory"]))
        #expect(ToolsReader.signature("npx -y") == nil)
    }

    @Test func otherChildrenGetAShortLabel() {
        #expect(ToolsReader.processLabel(["node", "/Users/x/.nvm/versions/node/v24/bin/typescript-language-server", "--stdio"]) == "typescript-language-server")
        #expect(ToolsReader.processLabel(["caffeinate", "-i", "-t", "300"]) == "caffeinate")
    }

    @Test func undeclaredServersAreRecognisedByTheirCommand() {
        #expect(ToolsReader.looksLikeMCP(["npm", "exec", "@modelcontextprotocol/server-memory"]))
        #expect(ToolsReader.looksLikeMCP(["node", "/x/bin/duckduckgo-mcp-server"]))
        #expect(ToolsReader.looksLikeMCP(["uvx", "mcp-server-fetch"]))
        #expect(!ToolsReader.looksLikeMCP(["node", "/x/bin/typescript-language-server", "--stdio"]))
        #expect(!ToolsReader.looksLikeMCP(["/bin/zsh", "-c", "tmcpx"]))
    }

    /// Serveur relayé : il se compte sous sa commande d'origine, pour les anciennes copies comme pour les relais.
    @Test func relayedDeclarationsAreCountedUnderTheOriginalServer() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-tools-\(UUID().uuidString)/.claude-relais")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try #"{"mcpServers":{"tavily":{"command":"/Users/x/.local/bin/agco","args":["mcp-relais","tavily","--","npx","-y","tavily-mcp@latest"]}}}"#
            .write(to: dir.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
        let s = try #require(ToolsReader.mcpServers(profiles: [(dir.path, "relais")], projects: []).first)
        #expect(s.target == "npx -y tavily-mcp@latest")
        let sig = try #require(ToolsReader.signature(s.target))
        #expect(ToolsReader.matches(signature: sig, argv: ["npm exec tavily-mcp@latest"]), "copie lancée avant la bascule")
        #expect(ToolsReader.matches(signature: sig, argv: ["/Users/x/.local/bin/agco", "mcp-relais", "tavily", "--", "npx", "-y", "tavily-mcp@latest"]), "relais")
    }
}
