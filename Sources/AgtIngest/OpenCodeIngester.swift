import AgtCore
import Foundation
import GRDB

/// Reads opencode sessions from its SQLite database, read-only, into the same tables as Claude Code transcripts.
///
/// Mapping: one `session_v2` row is one copy (`transcript_path` = `<database>#<session id>`), and `byte_cursor`
/// holds the last `seq` ingested instead of a byte offset. A child session (opencode subagent) becomes a subagent
/// of its root session. The database schema is internal to opencode: when the tables or columns read here are
/// missing, the source stops and logs it instead of ingesting partial data.
public final class OpenCodeIngester: @unchecked Sendable {
    let ingester: Ingester
    public let dataDir: String
    var dbPath: String { OpenCode.databasePath(dataDir: dataDir) }
    var schemaWarning: String?

    public init(ingester: Ingester, dataDir: String = OpenCode.dataDir()) {
        self.ingester = ingester
        self.dataDir = normalizeCwd(dataDir)
    }

    public var isInstalled: Bool { FileManager.default.fileExists(atPath: dbPath) }

    /// Modification date of the database and its WAL: changes when opencode writes.
    public func changeStamp() -> Date? {
        [dbPath, dbPath + "-wal"].compactMap {
            (try? FileManager.default.attributesOfItem(atPath: $0))?[.modificationDate] as? Date
        }.max()
    }

    /// Registers the opencode profile once the database exists. It is enabled on creation: an opencode user who
    /// installs Agent Companion expects to see these sessions, and nothing here writes to opencode.
    @discardableResult
    public func syncProfile() throws -> ProfileRow? {
        guard isInstalled else { return nil }
        return try ingester.db.write { db in
            try db.execute(sql: """
                INSERT INTO profiles(agent, config_dir, label, enabled, discovered_at) VALUES(?, ?, 'opencode', 1, ?)
                ON CONFLICT(config_dir) DO NOTHING
                """, arguments: [OpenCode.agent, dataDir, nowMs()])
            return try ProfileRow.fetchOne(db, sql: "SELECT * FROM profiles WHERE config_dir=?", arguments: [dataDir])
        }
    }

    static let requiredColumns: [String: Set<String>] = [
        "session_v2": ["id", "parent_id", "directory", "title", "agent", "cost", "tokens_input", "tokens_output",
                       "tokens_reasoning", "tokens_cache_read", "tokens_cache_write", "time_created", "time_updated"],
        "session_message": ["id", "session_id", "type", "seq", "time_created", "data"],
        "session_part": ["message_id", "ordinal", "data"],
    ]

    /// Nil when every table and column read here exists, otherwise what is missing.
    static func schemaProblem(_ db: Database) throws -> String? {
        var missing: [String] = []
        for (table, cols) in requiredColumns.sorted(by: { $0.key < $1.key }) {
            let have = Set(try Row.fetchAll(db, sql: "PRAGMA table_info(\(table))").map { $0["name"] as String })
            if have.isEmpty { missing.append(table); continue }
            missing += cols.subtracting(have).sorted().map { "\(table).\($0)" }
        }
        return missing.isEmpty ? nil : missing.joined(separator: ", ")
    }

    struct SessionRow {
        var id: String, parentID: String?, directory: String, title: String?, agent: String?
        var cost: Double, tokensIn: Int64, tokensOut: Int64, updated: Int64
    }

    /// Ingests what changed since the last pass. Returns the counters and the Agent Companion sessions touched.
    public func scan() throws -> (IngestCounters, Set<String>) {
        var c = IngestCounters()
        guard let profile = try ingester.db.read({ try ProfileRow.fetchOne($0, sql: "SELECT * FROM profiles WHERE config_dir=?", arguments: [dataDir]) }),
              profile.enabled, isInstalled else { return (c, []) }
        var config = Configuration()
        config.readonly = true
        config.busyMode = .timeout(2)
        let source = try DatabaseQueue(path: dbPath, configuration: config)
        defer { try? source.close() }

        if let problem = try source.read(Self.schemaProblem) {
            if schemaWarning != problem {
                AgtLog.shared.error("opencode : schéma inconnu (manque \(problem)), sessions opencode non lues")
                schemaWarning = problem
            }
            return (c, [])
        }
        schemaWarning = nil

        let sessions = try source.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, parent_id, directory, title, agent, cost,
                  tokens_input + tokens_cache_read + tokens_cache_write AS tin, tokens_output + tokens_reasoning AS tout, time_updated
                FROM session_v2
                """).map {
                SessionRow(id: $0["id"], parentID: $0["parent_id"], directory: $0["directory"], title: $0["title"], agent: $0["agent"],
                           cost: $0["cost"] ?? 0, tokensIn: $0["tin"] ?? 0, tokensOut: $0["tout"] ?? 0, updated: $0["time_updated"])
            }
        }
        let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func root(_ s: SessionRow) -> SessionRow {
            var r = s, hops = 0
            while let p = r.parentID, let next = byID[p], hops < 20 { r = next; hops += 1 }
            return r
        }
        let prefix = dbPath + "#"
        let known = try ingester.db.read { db in
            Dictionary(try Row.fetchAll(db, sql: "SELECT id, transcript_path, byte_cursor, size FROM session_copies WHERE profile_id=?",
                                        arguments: [profile.id]).map { r -> (String, (Int64, Int64, Int64?)) in
                let path: String = r["transcript_path"]
                return (String(path.dropFirst(prefix.count)), (r["id"], r["byte_cursor"], r["size"]))
            }, uniquingKeysWith: { a, _ in a })
        }
        // opencode keeps its own copy of a session deleted here: it only comes back once used again.
        let deleted = try ingester.db.read { db in
            Dictionary(try Row.fetchAll(db, sql: "SELECT id, deleted_at FROM sessions WHERE deleted_at IS NOT NULL")
                .map { ($0["id"] as String, $0["deleted_at"] as Int64) }, uniquingKeysWith: { a, _ in a })
        }
        let excluded = ingester.excludedCwd
        var touched = Set<String>()
        var rootsToRefresh = Set<String>()
        for s in sessions {
            c.files += 1
            let k = known[s.id]
            if let k, k.2 == s.updated { c.unchanged += 1; continue }
            let r = root(s)
            if let at = deleted[r.id], s.updated <= at { c.unchanged += 1; continue }
            if !excluded.isEmpty, normalizeCwd(r.directory).hasPrefix(excluded) { continue }
            let cursor = k?.1 ?? 0
            let (messages, lastSeq, complete) = try source.read { db in try Self.messages(db, sessionID: s.id, after: cursor, maxText: ingester.maxTextBytes, summary: ingester.summaryBytes) }
            let isSub = s.id != r.id
            let file = TranscriptFile(path: prefix + s.id, size: 0, sessionID: r.id, subagentID: isSub ? s.id : nil)
            var facts = SessionFacts()
            facts.cwd = r.directory
            try ingester.db.write { db in
                let cid = try ingester.ensureCopy(db, file: file, profile: profile, copyID: k?.0, facts: facts)
                if deleted[r.id] != nil { try Ingester.relist(db, sessionID: r.id) }
                let (ins, dup, newUuids) = try ingester.write(db, messages: messages, sessionID: r.id, copyID: cid,
                                                             subagentID: isSub ? s.id : nil, subagentType: isSub ? s.agent : nil)
                c.inserted += ins; c.duplicates += dup; c.lines += messages.count
                // `size` holds the session's time_updated: unchanged means nothing to read. An assistant reply still
                // streaming stops the cursor before it, and a later pass reads it again once completed.
                try db.execute(sql: """
                    UPDATE session_copies SET byte_cursor=?, size=?, uuid_count=uuid_count+?, last_ingested_at=? WHERE id=?
                    """, arguments: [lastSeq, complete ? s.updated : -1, newUuids, nowMs(), cid])
            }
            if k == nil { c.created += 1 } else { c.appended += 1 }
            rootsToRefresh.insert(r.id)
        }
        // Title, folder, cost and tokens are opencode's own totals for the root session and its children.
        for rid in rootsToRefresh {
            guard let r = byID[rid] else { continue }
            let family = sessions.filter { root($0).id == rid }
            var f = SessionFacts()
            f.cwd = r.directory
            f.aiTitle = r.title.flatMap { $0.isEmpty ? nil : $0 }
            f.costUSD = family.reduce(0) { $0 + $1.cost }
            f.costTokensIn = family.reduce(0) { $0 + $1.tokensIn }
            f.costTokensOut = family.reduce(0) { $0 + $1.tokensOut }
            try ingester.db.write { db in
                try ingester.applyFacts(db, sessionID: rid, facts: f, isSubagent: false)
                try Ingester.updateAggregates(db, sessionID: rid)
                try Ingester.updateCopyStates(db, sessionID: rid)
            }
            touched.insert(rid)
        }
        if !touched.isEmpty { ingester.onChange?(["sessions", "messages", "session_copies"]) }
        return (c, touched)
    }

    /// Messages after `cursor`, the last seq read, and whether the session was read to the end (false when a reply
    /// is still streaming: the cursor stops before it).
    static func messages(_ db: Database, sessionID: String, after cursor: Int64, maxText: Int, summary: Int) throws -> ([ParsedMessage], Int64, Bool) {
        let rows = try Row.fetchAll(db, sql: "SELECT id, type, seq, time_created, data FROM session_message WHERE session_id=? AND seq>? ORDER BY seq",
                                    arguments: [sessionID, cursor])
        var out: [ParsedMessage] = []
        var last = cursor
        var complete = true
        for (i, r) in rows.enumerated() {
            let seq: Int64 = r["seq"]
            let data: String = r["data"]
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(data.utf8))) as? [String: Any] else { last = seq; continue }
            let type: String = r["type"]
            if type == "assistant" {
                let time = obj["time"] as? [String: Any]
                // Only the last message can still be streaming: an unfinished reply followed by others was interrupted.
                if i == rows.count - 1, time?["completed"] == nil && obj["error"] == nil && obj["finish"] == nil { complete = false; break }
                var content = obj["content"] as? [[String: Any]] ?? []
                if content.isEmpty {
                    let id: String = r["id"]
                    content = try String.fetchAll(db, sql: "SELECT data FROM session_part WHERE message_id=? ORDER BY ordinal", arguments: [id])
                        .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
                }
                out.append(assistant(r, obj, content, seq: seq, maxText: maxText, summary: summary))
            } else if let m = other(r, obj, type: type, seq: seq, maxText: maxText) {
                out.append(m)
            }
            last = seq
        }
        return (out, last, complete)
    }

    static func base(_ r: Row, type: String, role: String, ts: Int64?, seq: Int64) -> ParsedMessage {
        ParsedMessage(uuid: r["id"], parentUuid: nil, type: type, role: role, ts: ts ?? r["time_created"], model: nil,
                      tokensIn: nil, tokensOut: nil, text: nil, isMeta: false, toolResultLen: 0, toolError: false,
                      toolCalls: [], files: [], byteOffset: seq, version: nil)
    }

    static func created(_ obj: [String: Any]) -> Int64? {
        ((obj["time"] as? [String: Any])?["created"] as? NSNumber)?.int64Value
    }

    static func assistant(_ r: Row, _ obj: [String: Any], _ content: [[String: Any]], seq: Int64, maxText: Int, summary: Int) -> ParsedMessage {
        var m = base(r, type: "assistant", role: "assistant", ts: created(obj), seq: seq)
        if let model = obj["model"] as? [String: Any] { m.model = model["id"] as? String }
        if let t = obj["tokens"] as? [String: Any] {
            let n = { (v: Any?) in (v as? NSNumber)?.int64Value ?? 0 }
            let cache = t["cache"] as? [String: Any]
            m.cacheRead = n(cache?["read"]); m.cacheWrite = n(cache?["write"]); m.cacheWrite1h = 0
            m.tokensIn = n(t["input"]) + m.cacheRead! + m.cacheWrite!
            m.tokensOut = n(t["output"]) + n(t["reasoning"])
            m.thinkingTokens = n(t["reasoning"])
        }
        var texts: [String] = []
        for p in content {
            switch p["type"] as? String {
            case "text":
                if let t = p["text"] as? String, !t.isEmpty { texts.append(t) }
            case "tool":
                let name = p["name"] as? String ?? "?"
                let state = p["state"] as? [String: Any]
                let input = state?["input"] as? [String: Any] ?? [:]
                m.toolCalls.append((p["id"] as? String, name, truncateUTF8(toolSummary(name: name, input: input), summary)))
                if let f = fileTouched(name: name, input: input) { m.files.append(f) }
                for c in state?["content"] as? [[String: Any]] ?? [] { m.toolResultLen += (c["text"] as? String)?.utf8.count ?? 0 }
                if state?["status"] as? String == "error" { m.toolError = true }
            default:
                break
            }
        }
        if !texts.isEmpty { m.text = truncateUTF8(texts.joined(separator: "\n"), maxText) }
        return m
    }

    static func other(_ r: Row, _ obj: [String: Any], type: String, seq: Int64, maxText: Int) -> ParsedMessage? {
        switch type {
        case "user":
            var m = base(r, type: "user", role: "user", ts: created(obj), seq: seq)
            if let t = obj["text"] as? String, !t.isEmpty { m.text = truncateUTF8(t, maxText) }
            return m
        case "system", "synthetic", "compaction":
            var m = base(r, type: "system", role: type, ts: created(obj), seq: seq)
            m.isMeta = true
            if let t = (obj["text"] as? String) ?? (obj["summary"] as? String), !t.isEmpty { m.text = truncateUTF8(t, maxText) }
            return m
        default:
            return nil   // idle, model-switched, location-switched: session state, not conversation
        }
    }

    static func toolSummary(name: String, input i: [String: Any]) -> String {
        let s = { (k: String) in i[k] as? String }
        switch name {
        case "shell", "bash": return s("command") ?? s("description") ?? ""
        case "read", "edit", "write": return s("path") ?? s("filePath") ?? ""
        case "grep", "glob": return [s("pattern"), s("path")].compactMap { $0 }.joined(separator: " ")
        case "webfetch": return s("url") ?? ""
        case "websearch": return s("query") ?? ""
        case "subagent", "task": return [s("agent") ?? s("subagent_type"), s("description")].compactMap { $0 }.joined(separator: " · ")
        case "skill": return s("id") ?? s("name") ?? ""
        default: return s("command") ?? s("path") ?? s("url") ?? s("query") ?? s("description") ?? s("pattern") ?? ""
        }
    }

    static func fileTouched(name: String, input i: [String: Any]) -> (path: String, op: String)? {
        guard let path = (i["path"] as? String) ?? (i["filePath"] as? String), !path.isEmpty else { return nil }
        switch name {
        case "read": return (path, "read")
        case "edit": return (path, "edit")
        case "write": return (path, "write")
        default: return nil
        }
    }
}
