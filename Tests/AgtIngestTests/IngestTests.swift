import AgtCore
@testable import AgtIngest
import Foundation
import GRDB
import Testing

/// Jeux d'essai synthétiques (jamais de vrais transcripts, spec §1).
enum Fx {
    static func line(_ o: [String: Any]) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), encoding: .utf8)! + "\n"
    }
    static func user(_ uuid: String, _ sid: String, _ text: String, ts: String = "2026-11-01T10:00:00.000Z", cwd: String = "/tmp/projet-essai", meta: Bool = false) -> String {
        line(["type": "user", "uuid": uuid, "sessionId": sid, "timestamp": ts, "cwd": cwd, "gitBranch": "main", "version": "9.9.9",
              "isMeta": meta, "message": ["role": "user", "content": text]])
    }
    static func assistant(_ uuid: String, _ sid: String, _ text: String, tool: (String, [String: Any])? = nil, ts: String = "2026-11-01T10:00:05.000Z",
                          model: String = "claude-test-1") -> String {
        var content: [[String: Any]] = [["type": "text", "text": text]]
        if let (name, input) = tool { content.append(["type": "tool_use", "id": "toolu_\(uuid)", "name": name, "input": input]) }
        return line(["type": "assistant", "uuid": uuid, "sessionId": sid, "timestamp": ts, "cwd": "/tmp/projet-essai",
                     "message": ["id": "msg_\(uuid)", "role": "assistant", "model": model, "content": content,
                                 "usage": ["input_tokens": 10, "output_tokens": 5, "cache_read_input_tokens": 100]]])
    }
    static func toolResult(_ uuid: String, _ sid: String, _ out: String, error: Bool = false) -> String {
        line(["type": "user", "uuid": uuid, "sessionId": sid, "timestamp": "2026-11-01T10:00:06.000Z",
              "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "toolu_x", "content": out, "is_error": error]]]])
    }
}

final class Sandbox {
    let root: URL
    let paths: AgtPaths
    let pool: DatabasePool
    let ingester: Ingester
    init(profiles: [String] = ["p1"]) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agco-ingest-\(UUID().uuidString)")
        self.root = root
        for p in profiles {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("\(p)/projects/-tmp-projet-essai"), withIntermediateDirectories: true)
        }
        paths = AgtPaths(supportDir: root.appendingPathComponent("data"))
        pool = try AgtDatabase.openWriter(paths: paths)
        let env = ["AGT_PROFILES": profiles.map { root.appendingPathComponent($0).path }.joined(separator: ":")]
        ingester = Ingester(db: pool, source: ClaudeCodeSource(environment: env), paths: paths)
        try ingester.syncProfiles()
        try pool.write { try $0.execute(sql: "UPDATE profiles SET enabled=1") }
    }
    func file(_ profile: String, _ sid: String) -> URL {
        root.appendingPathComponent("\(profile)/projects/-tmp-projet-essai/\(sid).jsonl")
    }
    func write(_ profile: String, _ sid: String, _ lines: [String]) throws {
        try lines.joined().write(to: file(profile, sid), atomically: false, encoding: .utf8)
    }
    func append(_ profile: String, _ sid: String, _ s: String) throws {
        let h = try FileHandle(forWritingTo: file(profile, sid))
        h.seekToEndOfFile(); h.write(s.data(using: .utf8)!); try h.close()
    }
    @discardableResult func scan() throws -> IngestCounters { try ingester.fullScan() }
    func count(_ sql: String, _ args: StatementArguments = []) throws -> Int {
        try pool.read { try Int.fetchOne($0, sql: sql, arguments: args) ?? 0 }
    }
}

let S1 = "11111111-1111-4111-8111-111111111111"
let S2 = "22222222-2222-4222-8222-222222222222"

@Suite struct IngestTests {
    @Test func basicSessionUnknownTypeAndBadLine() throws {
        let sb = try Sandbox()
        try sb.write("p1", S1, [
            Fx.user("u1", S1, "Corrige le script notion-summarizer.py"),
            Fx.assistant("a1", S1, "Je regarde le fichier.", tool: ("Read", ["file_path": "/tmp/projet-essai/notion-summarizer.py"])),
            Fx.toolResult("r1", S1, "contenu du fichier"),
            Fx.assistant("a2", S1, "Je lance les tests.", tool: ("Bash", ["command": "make test"])),
            Fx.line(["type": "nouveau-type-inconnu", "sessionId": S1]),
            "{ ceci n'est pas du JSON\n",
            Fx.line(["type": "ai-title", "aiTitle": "Réparer le summarizer", "sessionId": S1]),
        ])
        let c = try sb.scan()
        #expect(c.created == 1)
        #expect(c.errors == 1)
        #expect(try sb.count("SELECT count(*) FROM messages") == 4)
        #expect(try sb.count("SELECT count(*) FROM ingest_errors") == 1)
        #expect(sb.ingester.ignoredTypeCounts()["nouveau-type-inconnu"] == 1)
        #expect(try sb.count("SELECT count(*) FROM tool_calls") == 2)
        #expect(try sb.count("SELECT count(*) FROM files_touched WHERE op='lecture'") == 1)
        // Index : 1 prompt, 2 réponses, 2 appels d'outils ; la sortie d'outil n'est pas indexée.
        #expect(try sb.count("SELECT count(*) FROM search_docs") == 5)
        let r = try sb.pool.read { try Queries.search($0, query: "notion-summarizer.py") }
        #expect(r.total == 2)
        let r2 = try sb.pool.read { try Queries.search($0, query: "contenu") }
        #expect(r2.total == 0)
        // Par session : les deux messages trouvés comptent pour la session, avec un extrait fait hors de FTS5.
        let m = try sb.pool.read { try Queries.searchSessions($0, query: "notion-summ") }
        #expect(m.total == 2)
        #expect(m.matches.count == 1)
        #expect(m.matches.first?.count == 2)
        #expect(m.matches.first?.snippet.contains("[notion-summarizer.py]") == true)
        var outils = Queries.SearchOptions(); outils.kinds = ["outil"]
        #expect(try sb.pool.read { try Queries.searchSessions($0, query: "notion-summ", options: outils) }.total == 1)
        var ailleurs = Queries.SearchOptions(); ailleurs.sessionID = S2
        #expect(try sb.pool.read { try Queries.search($0, query: "notion-summ", options: ailleurs) }.total == 0)
        let s = try #require(try sb.pool.read { try Queries.summary($0, id: S1) })
        #expect(s.title == "Réparer le summarizer")
        #expect(s.messageCount == 4)
        #expect(s.model == "claude-test-1")
        #expect(s.project == "/tmp/projet-essai" || s.project?.hasSuffix("/tmp/projet-essai") == true)
        #expect(s.tokensIn == 220)
    }

    /// Une session qui change de modèle en cours de route montre celui de sa dernière réponse, pas le plus fréquent.
    @Test func theSessionShowsTheModelOfItsLatestAnswer() throws {
        let sb = try Sandbox()
        try sb.write("p1", S1, [
            Fx.user("u1", S1, "Commence"),
            Fx.assistant("a1", S1, "un", ts: "2026-11-01T10:00:01.000Z", model: "claude-fable-5-2"),
            Fx.assistant("a2", S1, "deux", ts: "2026-11-01T10:00:02.000Z", model: "claude-fable-5-2"),
            Fx.assistant("a3", S1, "trois", ts: "2026-11-01T10:00:03.000Z", model: "claude-fable-5-2"),
            Fx.assistant("a4", S1, "après /model", ts: "2026-11-01T10:00:04.000Z", model: "claude-opus-5-5"),
            Fx.assistant("a5", S1, "synthétique", ts: "2026-11-01T10:00:05.000Z", model: "<synthetic>"),
        ])
        try sb.scan()
        #expect(try sb.pool.read { try Queries.summary($0, id: S1) }?.model == "claude-opus-5-5")
    }

    @Test func partialLineIsReadNextPass() throws {
        let sb = try Sandbox()
        try sb.write("p1", S1, [Fx.user("u1", S1, "début")])
        try sb.scan()
        let full = Fx.assistant("a1", S1, "réponse complète")
        let cut = full.index(full.startIndex, offsetBy: 30)
        try sb.append("p1", S1, String(full[..<cut]))
        let c1 = try sb.scan()
        #expect(c1.appended == 1)
        #expect(try sb.count("SELECT count(*) FROM messages") == 1)
        try sb.append("p1", S1, String(full[cut...]))
        try sb.scan()
        #expect(try sb.count("SELECT count(*) FROM messages") == 2)
        #expect(try sb.count("SELECT count(*) FROM ingest_errors") == 0)
        let noop = try sb.scan()
        #expect(noop.unchanged == 1)
    }

    @Test func rewrittenFileIsReingestedWithoutDuplicates() throws {
        let sb = try Sandbox()
        try sb.write("p1", S1, [Fx.user("u1", S1, "un"), Fx.assistant("a1", S1, "deux"), Fx.user("u2", S1, "trois")])
        try sb.scan()
        // Compaction : le fichier est réécrit, plus court, avec un nouveau message.
        try sb.write("p1", S1, [Fx.user("c1", S1, "résumé de compaction", meta: true), Fx.user("u3", S1, "quatre")])
        let c = try sb.scan()
        #expect(c.rewritten == 1)
        #expect(try sb.count("SELECT count(*) FROM messages") == 5)   // l'archive garde u1, a1, u2
        #expect(try sb.count("SELECT uuid_count FROM session_copies") == 2)
        #expect(try sb.count("SELECT count(*) FROM search_docs WHERE body='quatre'") == 1)
    }

    @Test func copiesAcrossProfiles() throws {
        let sb = try Sandbox(profiles: ["p1", "p2"])
        let base = [Fx.user("u1", S1, "un"), Fx.assistant("a1", S1, "deux"), Fx.user("u2", S1, "trois")]
        try sb.write("p1", S1, base)
        try sb.write("p2", S1, base)
        try sb.scan()
        #expect(try sb.count("SELECT count(*) FROM sessions") == 1)
        #expect(try sb.count("SELECT count(*) FROM session_copies WHERE state='identique'") == 2)
        #expect(try sb.count("SELECT count(*) FROM messages") == 3)
        #expect(try sb.pool.read { try Queries.search($0, query: "trois") }.groups.count == 1)
        // p1 avance : p2 devient en retard.
        try sb.append("p1", S1, Fx.assistant("a2", S1, "quatre"))
        try sb.scan()
        let states = try sb.pool.read { try Row.fetchAll($0, sql: "SELECT p.label, c.state FROM session_copies c JOIN profiles p ON p.id=c.profile_id ORDER BY p.label") }
        #expect(states.map { $0["state"] as String } == ["identique", "en_retard"])
        // p2 écrit de son côté : divergence.
        try sb.append("p2", S1, Fx.user("x1", S1, "branche p2"))
        try sb.scan()
        #expect(try sb.count("SELECT count(*) FROM session_copies WHERE state='divergente'") == 1)
        // Transcript supprimé : la copie disparaît, la session reste cherchable.
        try FileManager.default.removeItem(at: sb.file("p2", S1))
        try FileManager.default.removeItem(at: sb.file("p1", S1))
        let c = try sb.scan()
        #expect(c.disappeared == 2)
        let s = try #require(try sb.pool.read { try Queries.summary($0, id: S1) })
        #expect(s.state == .archivee)
        #expect(try sb.pool.read { try Queries.search($0, query: "quatre") }.total == 1)
    }

    @Test func llmRunSessionsAreExcluded() throws {
        let sb = try Sandbox()
        try sb.write("p1", S2, [Fx.user("u1", S2, "tâche du moteur", cwd: sb.paths.llmRunsDir.path)])
        try sb.write("p1", S1, [Fx.user("u2", S1, "session normale")])
        try sb.scan()
        #expect(try sb.count("SELECT count(*) FROM sessions") == 1)
        #expect(try sb.count("SELECT count(*) FROM messages WHERE session_id=?", [S2]) == 0)
    }

    @Test func subagentsAreStoredUnderParentAndNotIndexed() throws {
        let sb = try Sandbox()
        try sb.write("p1", S1, [Fx.user("u1", S1, "lance un agent")])
        let dir = sb.file("p1", S1).deletingPathExtension().appendingPathComponent("subagents")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try (Fx.user("s1", S1, "consigne de l'agent") + Fx.assistant("s2", S1, "travail de l'agent unique"))
            .write(to: dir.appendingPathComponent("agent-abc123.jsonl"), atomically: false, encoding: .utf8)
        try "{\"agentType\":\"Explore\"}".write(to: dir.appendingPathComponent("agent-abc123.meta.json"), atomically: false, encoding: .utf8)
        try sb.scan()
        #expect(try sb.count("SELECT count(*) FROM messages WHERE subagent_id='abc123' AND subagent_type='Explore'") == 2)
        #expect(try sb.pool.read { try Queries.search($0, query: "unique") }.total == 0)
        let d = try #require(try sb.pool.read { try Queries.detail($0, id: S1) })
        #expect(d.subagents.first?.type == "Explore")
        #expect(d.summary.subagentCount == 1)
    }

    @Test func reindexRebuildsSession() throws {
        let sb = try Sandbox()
        try sb.write("p1", S1, [Fx.user("u1", S1, "alpha"), Fx.assistant("a1", S1, "beta")])
        try sb.scan()
        _ = try sb.ingester.reindex(sessionID: S1)
        #expect(try sb.count("SELECT count(*) FROM messages") == 2)
        #expect(try sb.pool.read { try Queries.search($0, query: "alpha") }.total == 1)
        _ = try sb.ingester.reindex(sessionID: nil)
        #expect(try sb.pool.read { try Queries.search($0, query: "beta") }.total == 1)
    }

    @Test func ftsQueryQuotesTerms() {
        #expect(Queries.ftsQuery("notion-summarizer.py") == "\"notion-summarizer.py\"*")
        #expect(Queries.ftsQuery("tailscale OR tailmix") == "\"tailscale\"* OR \"tailmix\"*")
        #expect(Queries.ftsQuery("soutenan") == "\"soutenan\"*", "recherche à la frappe : début de mot")
        #expect(Queries.ftsQuery("a") == "\"a\"", "un seul caractère : mot exact")
        #expect(Queries.ftsQuery("\"session retrospective\" sum*") == "\"session retrospective\" \"sum\"*")
        #expect(Queries.ftsQuery("OR") == "")
    }

    /// `.` est un caractère de mot : « flamant. » en fin de phrase doit se trouver par « flamant ».
    @Test func searchFindsWordBeforeFinalPeriod() throws {
        let sb = try Sandbox()
        try sb.write("p1", S1, [Fx.user("u1", S1, "question"), Fx.assistant("a1", S1, "Je regarde le dossier flamant.")])
        try sb.scan()
        #expect(try sb.pool.read { try Queries.search($0, query: "flamant") }.total == 1)
        #expect(try sb.pool.read { try Queries.search($0, query: "notion-summarizer.py") }.total == 0)
    }

    @Test func timestampParsing() {
        #expect(parseTimestamp("1970-01-01T00:00:01.500Z") == 1500)
        #expect(parseTimestamp("2026-11-16T15:33:22.689Z") == 1794843202689)
        #expect(parseTimestamp("2026-11-16T15:33:22Z") == 1794843202000)
    }
}
