import AgtCore
@testable import AgtIngest
import Foundation
import GRDB
import Testing

/// Reprises de session, titres `summary` et rattachement des sous-agents (jeux d'essai synthétiques).
@Suite struct ContinuityTests {
    let S3 = "33333333-3333-4333-8333-333333333333"

    func continued(in next: String, _ sid: String) -> String {
        Fx.line(["type": "continued-in", "sessionId": sid, "continuedInSessionId": next, "timestamp": "2026-11-01T11:00:00.000Z"])
    }

    /// La reprise recopie l'historique (mêmes uuid) : chaque message reste à la session qui l'a écrit,
    /// même quand la copie, plus grosse, est lue la première.
    @Test func continuationDoesNotStealHistory() throws {
        let sb = try Sandbox()
        let history = [Fx.user("u1", S1, "première question"), Fx.assistant("a1", S1, "première réponse"), Fx.user("u2", S1, "deuxième question")]
        try sb.write("p1", S1, history + [continued(in: S2, S1)])
        try sb.write("p1", S2, history.map { $0.replacingOccurrences(of: S1, with: S2) }
                     + [Fx.user("u3", S2, "suite après reprise"), Fx.assistant("a3", S2, "réponse dans la reprise"),
                        Fx.user("u4", S2, "encore", ts: "2026-11-01T12:00:00.000Z"), Fx.assistant("a4", S2, "encore une réponse détaillée pour grossir le fichier")])
        try sb.scan()
        #expect(try sb.count("SELECT count(*) FROM messages") == 7, "aucun message compté deux fois")
        #expect(try sb.count("SELECT count(*) FROM messages WHERE session_id=?", [S1]) == 3)
        #expect(try sb.count("SELECT count(*) FROM messages WHERE session_id=?", [S2]) == 4)
        #expect(try sb.count("SELECT message_count FROM sessions WHERE id=?", [S1]) == 3)
        #expect(try sb.count("SELECT message_count FROM sessions WHERE id=?", [S2]) == 4)
        #expect(try sb.count("SELECT count(*) FROM search_docs WHERE session_id=? AND body='première question'", [S1]) == 1)
        let first = try sb.pool.read { try String.fetchOne($0, sql: "SELECT first_prompt FROM sessions WHERE id=?", arguments: [S2]) }
        #expect(first == "suite après reprise")

        // L'ancien fichier reste suivi : ce qu'il reçoit après la reprise lui revient.
        try sb.append("p1", S1, Fx.user("u9", S1, "ligne tardive dans l'ancien fichier"))
        try sb.scan()
        #expect(try sb.count("SELECT count(*) FROM messages WHERE session_id=?", [S1]) == 4)
    }

    @Test func continuationReadAfterOriginKeepsOrigin() throws {
        let sb = try Sandbox()
        let history = [Fx.user("u1", S1, "un"), Fx.assistant("a1", S1, "deux")]
        try sb.write("p1", S1, history + [continued(in: S2, S1)])
        try sb.scan()
        try sb.write("p1", S2, history.map { $0.replacingOccurrences(of: S1, with: S2) } + [Fx.user("u3", S2, "trois")])
        let c = try sb.scan()
        #expect(c.duplicates == 2)
        #expect(try sb.count("SELECT count(*) FROM messages WHERE session_id=?", [S1]) == 2)
        #expect(try sb.count("SELECT count(*) FROM messages WHERE session_id=?", [S2]) == 1)
    }

    /// Base indexée avant le correctif : l'historique est sous la copie. La reprise une fois relue le rend.
    @Test func backfillReclaimsHistoryTakenByContinuation() throws {
        let sb = try Sandbox()
        let history = [Fx.user("u1", S1, "un"), Fx.assistant("a1", S1, "deux")]
        try sb.write("p1", S1, history + [continued(in: S2, S1)])
        try sb.write("p1", S2, history.map { $0.replacingOccurrences(of: S1, with: S2) } + [Fx.user("u3", S2, "trois et la suite")])
        try sb.scan()
        try sb.pool.write { try $0.execute(sql: "UPDATE messages SET session_id=? WHERE uuid IN ('u1','a1')", arguments: [S2]) }
        let n = try sb.ingester.backfillLinks()
        #expect(n.continuations == 1)
        #expect(try sb.count("SELECT count(*) FROM messages WHERE session_id=?", [S1]) == 2)
        #expect(try sb.count("SELECT message_count FROM sessions WHERE id=?", [S2]) == 1)
    }

    /// `summary` (anciens formats) : un titre par `leafUuid`, le dernier lu, posé sur la session de la feuille.
    @Test func summariesAreDedupedByLeaf() throws {
        let sb = try Sandbox()
        try sb.write("p1", S1, [
            Fx.line(["type": "summary", "summary": "Premier titre", "leafUuid": "a1"]),
            Fx.line(["type": "summary", "summary": "Titre retenu", "leafUuid": "a1"]),
            Fx.user("u1", S1, "question"), Fx.assistant("a1", S1, "réponse"),
        ])
        try sb.scan()
        let t = try sb.pool.read { try String.fetchOne($0, sql: "SELECT cc_ai_title FROM sessions WHERE id=?", arguments: [S1]) }
        #expect(t == "Titre retenu")
        // Un résumé recopié dans une autre session (reprise) titre la session de sa feuille, pas le fichier qui le porte.
        try sb.write("p1", S2, [Fx.line(["type": "summary", "summary": "Titre d'une autre session", "leafUuid": "a1"]), Fx.user("u2", S2, "ailleurs")])
        try sb.scan()
        let t2 = try sb.pool.read { try String.fetchOne($0, sql: "SELECT cc_ai_title FROM sessions WHERE id=?", arguments: [S2]) }
        #expect(t2 == nil)
        #expect(sb.ingester.ignoredTypeCounts()["summary"] == nil)
    }

    func agentCall(_ uuid: String, _ sid: String, id: String, prompt: String, description: String) -> String {
        Fx.line(["type": "assistant", "uuid": uuid, "sessionId": sid, "timestamp": "2026-11-01T10:00:05.000Z",
                 "message": ["id": "msg_\(uuid)", "role": "assistant", "model": "claude-test-1",
                             "content": [["type": "tool_use", "id": id, "name": "Agent",
                                          "input": ["description": description, "prompt": prompt, "subagent_type": "Explore"]]]]])
    }

    func subagentDir(_ sb: Sandbox) throws -> URL {
        let dir = sb.file("p1", S1).deletingPathExtension().appendingPathComponent("subagents")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Le `.meta.json` donne l'appel et la description ; à défaut, le résultat de l'appel dans la session mère.
    @Test func subagentsAreLinkedToTheirToolCall() throws {
        let sb = try Sandbox()
        try sb.write("p1", S1, [
            Fx.user("u1", S1, "lance deux agents"),
            agentCall("a1", S1, id: "toolu_meta", prompt: "cherche A", description: "Chercher A"),
            agentCall("a2", S1, id: "toolu_texte", prompt: "cherche B", description: "Chercher B"),
            Fx.line(["type": "user", "uuid": "r2", "sessionId": S1, "timestamp": "2026-11-01T10:00:06.000Z",
                     "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "toolu_texte",
                                                              "content": "Async agent launched successfully.\nagentId: bbb222 (internal ID)"]]]]),
        ])
        let dir = try subagentDir(sb)
        for id in ["aaa111", "bbb222"] {
            try (Fx.user("s-\(id)", S1, "consigne") + Fx.assistant("t-\(id)", S1, "travail"))
                .write(to: dir.appendingPathComponent("agent-\(id).jsonl"), atomically: false, encoding: .utf8)
        }
        try #"{"agentType":"Explore","description":"Chercher A","toolUseId":"toolu_meta"}"#
            .write(to: dir.appendingPathComponent("agent-aaa111.meta.json"), atomically: false, encoding: .utf8)
        try #"{"agentType":"Explore"}"#.write(to: dir.appendingPathComponent("agent-bbb222.meta.json"), atomically: false, encoding: .utf8)
        try sb.scan()
        let d = try #require(try sb.pool.read { try Queries.detail($0, id: S1) })
        let byID = Dictionary(uniqueKeysWithValues: d.subagents.map { ($0.id, $0) })
        #expect(byID["aaa111"]?.toolUseID == "toolu_meta")
        #expect(byID["aaa111"]?.description == "Chercher A")
        #expect(byID["bbb222"]?.toolUseID == "toolu_texte")
        #expect(byID["bbb222"]?.description == "Chercher B")
        let all = try sb.pool.read { try Queries.subagentsBySession($0) }
        #expect(all[S1]?.first { $0.id == "bbb222" }?.description == "Chercher B")
    }

    /// Lignes de sous-agent dans le transcript principal : rattachées par la chaîne `parentUuid` à l'appel dont
    /// le prompt est celui de leur racine, sorties du fil principal et de l'index.
    @Test func sidechainLinesInMainTranscript() throws {
        let sb = try Sandbox()
        func side(_ uuid: String, parent: String?, _ text: String, user: Bool) -> String {
            var o: [String: Any] = ["type": user ? "user" : "assistant", "uuid": uuid, "sessionId": S1, "isSidechain": true,
                                    "timestamp": "2026-11-01T10:00:07.000Z",
                                    "message": ["role": user ? "user" : "assistant", "content": user ? text as Any : [["type": "text", "text": text]] as Any]]
            if let parent { o["parentUuid"] = parent }
            return Fx.line(o)
        }
        try sb.write("p1", S1, [
            Fx.user("u1", S1, "question"),
            agentCall("a1", S1, id: "toolu_x", prompt: "explore le dépôt", description: "Explorer"),
            agentCall("a2", S1, id: "toolu_y", prompt: "lis la doc", description: "Lire"),
            side("s1", parent: nil, "lis la doc", user: true),
            side("s2", parent: "s1", "lecture introuvable ailleurs", user: false),
            side("s3", parent: nil, "explore le dépôt", user: true),
            side("s4", parent: "s3", "exploration terminée", user: false),
        ])
        try sb.scan()
        #expect(try sb.count("SELECT count(*) FROM messages WHERE subagent_id='toolu_y'") == 2)
        #expect(try sb.count("SELECT count(*) FROM messages WHERE subagent_id='toolu_x'") == 2)
        #expect(try sb.count("SELECT message_count FROM sessions WHERE id=?", [S1]) == 3)
        #expect(try sb.count("SELECT subagent_count FROM sessions WHERE id=?", [S1]) == 2)
        #expect(try sb.pool.read { try Queries.search($0, query: "introuvable") }.total == 0)
        let d = try #require(try sb.pool.read { try Queries.detail($0, id: S1) })
        #expect(Set(d.subagents.compactMap(\.description)) == ["Explorer", "Lire"])
    }

    @Test func linkerPrefersExplicitThenParentThenPrompt() {
        var l = SidechainLinker()
        l.noteCall(AgentCall(toolUseID: "t1", prompt: "a", description: "A", type: nil))
        l.noteCall(AgentCall(toolUseID: "t2", prompt: "b", description: "B", type: nil))
        let r1 = l.resolve(uuid: "x1", parentUuid: nil, parentToolUseID: "t2", rootPrompt: "a")
        #expect(r1.key == "t2")
        let r2 = l.resolve(uuid: "x2", parentUuid: "x1", parentToolUseID: nil, rootPrompt: nil)
        #expect(r2.key == "t2")
        let r = l.resolve(uuid: "x3", parentUuid: nil, parentToolUseID: nil, rootPrompt: "  a\n")
        #expect(r.key == "t1")
        #expect(r.link?.description == "A")
        // Plus aucun appel en attente : une racine sans correspondance devient un sous-agent à part.
        let r4 = l.resolve(uuid: "abcdef1234", parentUuid: nil, parentToolUseID: nil, rootPrompt: "c")
        #expect(r4.key == "sidechain-abcdef12")
        #expect(launchedAgentID("Async agent launched successfully.\nagentId: a16a1be9c76c26ed0 (internal ID)") == "a16a1be9c76c26ed0")
        #expect(launchedAgentID("rien") == nil)
    }
}
