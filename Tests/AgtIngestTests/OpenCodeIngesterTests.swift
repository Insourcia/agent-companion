import AgtCore
@testable import AgtIngest
import Foundation
import GRDB
import Testing

/// A synthetic opencode database with the subset of its v2 schema that the source reads.
final class OpenCodeFixture {
    let dir: URL
    let db: DatabaseQueue
    init(root: URL, withParts: Bool = true) throws {
        dir = root.appendingPathComponent("opencode")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        db = try DatabaseQueue(path: dir.appendingPathComponent("opencode.db").path)
        try db.write { db in
            try db.execute(sql: """
                CREATE TABLE session_v2(id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, slug TEXT, directory TEXT NOT NULL, title TEXT,
                  agent TEXT, model TEXT, cost REAL DEFAULT 0, tokens_input INTEGER DEFAULT 0, tokens_output INTEGER DEFAULT 0,
                  tokens_reasoning INTEGER DEFAULT 0, tokens_cache_read INTEGER DEFAULT 0, tokens_cache_write INTEGER DEFAULT 0,
                  time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL);
                CREATE TABLE session_message(id TEXT PRIMARY KEY, session_id TEXT NOT NULL, type TEXT NOT NULL, seq INTEGER NOT NULL,
                  time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL);
                """)
            if withParts {
                try db.execute(sql: """
                    CREATE TABLE session_part(message_id TEXT NOT NULL, session_id TEXT NOT NULL, ordinal INTEGER NOT NULL, type TEXT NOT NULL,
                      time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL, PRIMARY KEY(message_id, ordinal));
                    """)
            }
        }
    }
    func json(_ o: [String: Any]) -> String { String(data: try! JSONSerialization.data(withJSONObject: o), encoding: .utf8)! }
    func session(_ id: String, parent: String? = nil, title: String, cost: Double = 0.5, updated: Int64, agent: String = "build") throws {
        try db.write {
            try $0.execute(sql: """
                INSERT INTO session_v2(id, parent_id, directory, title, agent, cost, tokens_input, tokens_output, time_created, time_updated)
                VALUES(?,?,?,?,?,?,100,20,?,?) ON CONFLICT(id) DO UPDATE SET time_updated=excluded.time_updated, title=excluded.title
                """, arguments: [id, parent, "/tmp/projet-oc", title, agent, cost, updated, updated])
        }
    }
    func message(_ id: String, _ sid: String, _ type: String, seq: Int, _ data: [String: Any]) throws {
        try db.write {
            try $0.execute(sql: "INSERT OR REPLACE INTO session_message(id, session_id, type, seq, time_created, time_updated, data) VALUES(?,?,?,?,?,?,?)",
                           arguments: [id, sid, type, seq, 1_797_000_000_000 + Int64(seq), 1_797_000_000_000 + Int64(seq), json(data)])
        }
    }
    func part(_ mid: String, _ sid: String, ordinal: Int, _ data: [String: Any]) throws {
        try db.write {
            try $0.execute(sql: "INSERT INTO session_part(message_id, session_id, ordinal, type, time_created, time_updated, data) VALUES(?,?,?,?,0,0,?)",
                           arguments: [mid, sid, ordinal, data["type"] as? String ?? "text", json(data)])
        }
    }
    static func done(_ seq: Int) -> [String: Any] { ["created": 1_797_000_000_000 + seq, "completed": 1_797_000_000_100 + seq] }
}

@Suite struct OpenCodeIngesterTests {
    func setup(withParts: Bool = true) throws -> (Sandbox, OpenCodeFixture, OpenCodeIngester) {
        let sb = try Sandbox()
        let fx = try OpenCodeFixture(root: sb.root, withParts: withParts)
        let oc = OpenCodeIngester(ingester: sb.ingester, dataDir: fx.dir.path)
        try oc.syncProfile()
        return (sb, fx, oc)
    }

    @Test func sessionsMessagesAndSubagents() throws {
        let (sb, fx, oc) = try setup()
        try fx.session("ses_root", title: "Refonte du cache", cost: 0.4, updated: 10)
        try fx.message("msg_u1", "ses_root", "user", seq: 1, ["time": ["created": 1_797_000_000_001], "text": "corrige le cache"])
        try fx.message("msg_a1", "ses_root", "assistant", seq: 2, ["time": OpenCodeFixture.done(2), "model": ["id": "kimi-test", "providerID": "openrouter"],
            "content": [], "tokens": ["input": 10, "output": 5, "reasoning": 2, "cache": ["read": 100, "write": 0]]])
        try fx.part("msg_a1", "ses_root", ordinal: 0, ["type": "text", "text": "Je modifie le fichier."])
        try fx.part("msg_a1", "ses_root", ordinal: 1, ["type": "tool", "id": "call_1", "name": "edit",
            "state": ["status": "completed", "input": ["path": "/tmp/projet-oc/cache.swift"], "content": [["type": "text", "text": "ok"]]]])
        try fx.message("msg_i1", "ses_root", "idle", seq: 3, ["time": ["created": 1], "outcome": "succeeded"])
        try fx.session("ses_child", parent: "ses_root", title: "Explore", cost: 0.1, updated: 11, agent: "explore")
        try fx.message("msg_c1", "ses_child", "assistant", seq: 1, ["time": OpenCodeFixture.done(1), "content": [["type": "text", "text": "trouvé"]]])

        let (c, touched) = try oc.scan()
        #expect(touched == ["ses_root"])
        #expect(c.inserted == 3)
        #expect(try sb.count("SELECT count(*) FROM sessions") == 1)
        #expect(try sb.count("SELECT count(*) FROM messages WHERE session_id='ses_root' AND subagent_id IS NULL") == 2)
        #expect(try sb.count("SELECT count(*) FROM messages WHERE subagent_id='ses_child' AND subagent_type='explore'") == 1)
        #expect(try sb.count("SELECT count(*) FROM tool_calls WHERE tool='edit'") == 1)
        #expect(try sb.count("SELECT count(*) FROM files_touched WHERE op='edit'") == 1)
        let s = try sb.pool.read { try Row.fetchOne($0, sql: "SELECT cc_ai_title, cost_usd, model_main, message_count, cwd FROM sessions WHERE id='ses_root'")! }
        #expect(s["cc_ai_title"] as String? == "Refonte du cache")
        #expect(abs((s["cost_usd"] as Double? ?? 0) - 0.5) < 1e-9)
        #expect(s["model_main"] as String? == "kimi-test")
        #expect(s["message_count"] as Int? == 2)
        #expect(s["cwd"] as String? == "/tmp/projet-oc")
        #expect(try sb.count("SELECT count(*) FROM search_fts WHERE search_fts MATCH 'cache'") >= 1)

        // Nothing changed: nothing read.
        let (again, t2) = try oc.scan()
        #expect(again.inserted == 0 && t2.isEmpty && again.unchanged == 2)
    }

    /// opencode keeps a session deleted here: it stays out of the lists until it is used again, unfinished reply or not.
    @Test func aDeletedSessionOnlyComesBackOnceUsedAgain() throws {
        let (sb, fx, oc) = try setup()
        try fx.session("ses_d", title: "Supprimée", updated: 1000)
        try fx.message("msg_u", "ses_d", "user", seq: 1, ["time": ["created": 1], "text": "bonjour"])
        try fx.message("msg_a", "ses_d", "assistant", seq: 2, ["time": ["created": 2], "content": [["type": "text", "text": "début"]]])
        _ = try oc.scan()
        try sb.pool.write { db in
            try db.execute(sql: "DELETE FROM messages")
            try db.execute(sql: "UPDATE session_copies SET state='gone', byte_cursor=0, uuid_count=0")
            try db.execute(sql: "UPDATE sessions SET deleted_at=2000, message_count=0, first_prompt=NULL")
        }
        _ = try oc.scan()
        #expect(try sb.count("SELECT count(*) FROM sessions WHERE deleted_at IS NOT NULL") == 1)
        #expect(try sb.count("SELECT count(*) FROM messages") == 0)
        try fx.session("ses_d", title: "Supprimée", updated: 3000)
        try fx.message("msg_u2", "ses_d", "user", seq: 3, ["time": ["created": 3], "text": "on reprend"])
        _ = try oc.scan()
        #expect(try sb.count("SELECT count(*) FROM sessions WHERE deleted_at IS NULL") == 1)
        #expect(try sb.count("SELECT count(*) FROM messages WHERE text='bonjour'") == 1)
        #expect(try sb.count("SELECT count(*) FROM session_copies WHERE state='gone'") == 0)
    }

    @Test func streamingReplyIsReadOnceCompleted() throws {
        let (sb, fx, oc) = try setup()
        try fx.session("ses_s", title: "En cours", updated: 1)
        try fx.message("msg_u", "ses_s", "user", seq: 1, ["time": ["created": 1], "text": "bonjour"])
        try fx.message("msg_a", "ses_s", "assistant", seq: 2, ["time": ["created": 2], "content": [["type": "text", "text": "début"]]])
        _ = try oc.scan()
        #expect(try sb.count("SELECT count(*) FROM messages") == 1)
        try fx.message("msg_a", "ses_s", "assistant", seq: 2, ["time": OpenCodeFixture.done(2), "content": [["type": "text", "text": "réponse complète"]]])
        _ = try oc.scan()
        #expect(try sb.count("SELECT count(*) FROM messages WHERE text='réponse complète'") == 1)
    }

    @Test func interruptedReplyDoesNotBlockLaterMessages() throws {
        let (sb, fx, oc) = try setup()
        try fx.session("ses_i", title: "Interrompue", updated: 1)
        try fx.message("msg_a", "ses_i", "assistant", seq: 1, ["time": ["created": 1], "content": [["type": "text", "text": "coupé"]]])
        try fx.message("msg_u", "ses_i", "user", seq: 2, ["time": ["created": 2], "text": "reprends"])
        _ = try oc.scan()
        #expect(try sb.count("SELECT count(*) FROM messages WHERE session_id='ses_i'") == 2)
    }

    @Test func unknownSchemaStopsTheSource() throws {
        let (sb, fx, oc) = try setup(withParts: false)
        try fx.session("ses_x", title: "x", updated: 1)
        let (c, touched) = try oc.scan()
        #expect(c.inserted == 0 && touched.isEmpty)
        #expect(try sb.count("SELECT count(*) FROM sessions") == 0)
    }

    @Test func resumeCommandDependsOnTheSessionKind() {
        #expect(Queries.resumeCommand(sessionID: "ses_abc", configDir: "/x", cwd: "/tmp/p") == "cd /tmp/p && opencode -s ses_abc")
        #expect(Queries.resumeCommand(sessionID: "8b7f2c1e-0000-4000-8000-000000000000", configDir: "/x", cwd: nil).contains("--resume"))
    }
}
