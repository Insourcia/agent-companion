import AgtCore
import Foundation
import GRDB

extension LLMEngine {
    // MARK: Inputs per type

    func buildInput(_ job: LLMJob, _ route: Route) throws -> Input {
        let prompt = Prompts.prompt(job.type)
        let max = route.maxInputChars
        return try db.read { db -> Input in
            switch job.type {
            case .title, .journal, .retrospective:
                guard let id = job.sessions.first else { throw LLMFailure(.configuration, L("session expected")) }
                let meta = try TaskContext.metadata(db, session: id)
                let count = try Int.fetchOne(db, sql: "SELECT message_count FROM sessions WHERE id=?", arguments: [id]) ?? 0
                var since: Int64?
                var prior = ""
                if job.type == .journal, job.trigger == "background",
                   let last = try Row.fetchOne(db, sql: """
                       SELECT input_last_ts FROM llm_runs WHERE session_id=? AND task_type='journal' AND status='ok' AND input_last_ts IS NOT NULL
                       ORDER BY id DESC LIMIT 1
                       """, arguments: [id]),
                   let journal = try TaskContext.textValue(db, session: id, field: "journal") {
                    since = last["input_last_ts"]
                    prior = "\n\nJOURNAL PRÉCÉDENT\n\(journal)"
                }
                // Unchecked items go with their id so the model can report the ones the transcript shows done.
                if job.type == .journal {
                    let rows = try Row.fetchAll(db, sql: "SELECT id, text FROM open_points WHERE session_id=? AND done=0 ORDER BY id", arguments: [id])
                    let list = rows.map { r -> String in let pid: Int64 = r["id"]; let text: String = r["text"]; return "- [\(pid)] \(text)" }
                    prior += "\n\nPOINTS OUVERTS PRÉCÉDENTS\n" + (list.isEmpty ? "(aucun)" : list.joined(separator: "\n"))
                }
                // Repeated retrospective (incremental mode of the session-retrospective skill): the previous one is authoritative
                // for the period it covers, only the transcript after it is sent. `full` forces a full reread.
                if job.type == .retrospective, job.params["full"]?.boolValue != true,
                   let last = try Row.fetchOne(db, sql: """
                       SELECT r.input_last_ts AS ts, a.body_markdown AS body FROM analysis_results a JOIN llm_runs r ON r.id = a.run_id
                       WHERE a.kind='retrospective' AND a.scope=? AND r.status='ok' AND r.input_last_ts IS NOT NULL
                       ORDER BY a.id DESC LIMIT 1
                       """, arguments: [String(decoding: try JSONEncoder().encode([id]), as: UTF8.self)]),
                   let body: String = last["body"], !body.isEmpty {
                    since = last["ts"]
                    prior = "\n\nRÉTROSPECTIVE PRÉCÉDENTE\n\(body)"
                }
                let t = try TaskContext.transcript(db, session: id, since: since, maxChars: max - meta.utf8.count - prior.utf8.count)
                let header = since == nil ? "TRANSCRIPT"
                    : "EXTRAIT DU TRANSCRIPT (messages nouveaux depuis \(job.type == .retrospective ? "la rétrospective précédente" : "le journal précédent"))"
                let user = "MÉTADONNÉES\n\(meta)\(prior)\n\n\(header)\n\(t.text.isEmpty ? "(aucun message nouveau)" : t.text)"
                return Input(system: prompt.text, user: user, promptVersion: prompt.version, truncated: t.truncated,
                             inputMessages: count, inputLastTs: t.lastTs ?? since, sessions: [id], wantsJSON: job.type != .retrospective)
            case .report, .cleanup, .duplicates:
                var ids = job.sessions
                var request: String
                if ids.isEmpty {
                    let days = Int(job.params["days"]?.intValue ?? (job.type == .report ? 7 : 30))
                    let project = job.params["project"]?.stringValue
                    ids = try TaskContext.recentSessions(db, days: days, project: project)
                    request = "période : \(days) derniers jours\(job.params["days"] == nil ? " (valeur par défaut, non choisie)" : "")"
                        + " · projets : \(project.map { "chemin contenant « \($0) »" } ?? "tous")"
                } else {
                    request = "sélection de \(ids.count) session\(ids.count > 1 ? "s" : "") choisie\(ids.count > 1 ? "s" : "")"
                }
                guard !ids.isEmpty else { throw LLMFailure(.configuration, L("no session in the period")) }
                var parts: [String] = ["DEMANDE\n" + request]
                if job.type == .report { parts.append("CHIFFRES CALCULÉS PAR L'APP\n" + (try TaskContext.aggregates(db, sessions: ids))) }
                if job.type == .duplicates {
                    let proofs = try TaskContext.proofs(db, sessions: ids)
                    parts.append("PREUVES MÉCANIQUES\n" + (proofs.isEmpty ? "(aucune)" : proofs.map { "- \($0.session) : \($0.detail)" }.joined(separator: "\n")))
                }
                var cards: [String] = []
                var size = parts.joined().utf8.count
                var truncated = false
                for id in ids {
                    let c = try TaskContext.compactCard(db, session: id, lastExchanges: job.type == .cleanup ? 6 : 0)
                    size += c.utf8.count + 2
                    if size > max { truncated = true; break }
                    cards.append(c)
                }
                parts.append("SESSIONS (\(cards.count)\(truncated ? " sur \(ids.count), la liste a été coupée" : ""))\n\n" + cards.joined(separator: "\n\n"))
                return Input(system: prompt.text, user: parts.joined(separator: "\n\n"), promptVersion: prompt.version, truncated: truncated,
                             inputMessages: nil, inputLastTs: nil, sessions: Array(ids.prefix(cards.count)), wantsJSON: job.type != .report)
            case .search:
                return try NLSearch.input(db, job: job, prompt: prompt, maxChars: max)
            case .export:
                guard let id = job.sessions.first else { throw LLMFailure(.configuration, L("session expected")) }
                let dest = job.params["destination"]?.stringValue ?? "obsidian"
                var parts = ["DESTINATION : \(dest)", "MÉTADONNÉES\n" + (try TaskContext.metadata(db, session: id))]
                // Section headers of the model input, unchanged since the French prompts.
                for (f, header) in [("summary", "RESUME"), ("journal", "JOURNAL"), ("notes", "NOTES")] {
                    if let v = try TaskContext.textValue(db, session: id, field: f) { parts.append(header + "\n" + Outbound.clean(v)) }
                }
                let points = try String.fetchAll(db, sql: "SELECT text FROM open_points WHERE session_id=? AND done=0 ORDER BY id", arguments: [id])
                parts.append("POINTS OUVERTS NON COCHÉS\n" + (points.isEmpty ? "(aucun)" : points.map { "- \($0)" }.joined(separator: "\n")))
                if dest == "obsidian" {
                    let t = try TaskContext.transcript(db, session: id, maxChars: max / 2)
                    parts.append("TRANSCRIPT\n" + t.text)
                }
                return Input(system: prompt.text, user: parts.joined(separator: "\n\n"), promptVersion: prompt.version, truncated: false,
                             inputMessages: nil, inputLastTs: nil, sessions: [id], wantsJSON: true)
            }
        }
    }

    // MARK: Applying the result (two-layer rule, §3.2)

    func apply(_ job: LLMJob, input: Input, response r: LLMResponse, run: Int64) throws -> (Int64?, JSONValue?) {
        let now = nowMs()
        switch job.type {
        case .title, .journal:
            let o = try Self.parseObject(r.text)
            let id = input.sessions[0]
            try db.write { db in
                func put(_ field: String, _ value: String?) throws {
                    guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return }
                    try db.execute(sql: """
                        INSERT INTO text_fields(session_id, field, generated_value, generated_run_id, generated_at) VALUES(?, ?, ?, ?, ?)
                        ON CONFLICT(session_id, field) DO UPDATE SET generated_value=excluded.generated_value,
                          generated_run_id=excluded.generated_run_id, generated_at=excluded.generated_at
                        """, arguments: [id, field, v, run, now])
                }
                try put("title", o["titre"]?.stringValue.map { oneLine($0, max: 120) })
                guard job.type == .journal else { return }
                try put("summary", o["resume"]?.stringValue)
                try put("journal", o["journal"]?.stringValue ?? o["journal"]?.stringArray.joined(separator: "\n"))
                let tags = o["etiquettes"]?.stringArray ?? []
                if !tags.isEmpty { try put("tags", tags.joined(separator: ", ")) }
                // Only unchecked "machine" items are replaced; the user's items never move. An item returned word for
                // word keeps its row: its number must hold while a session works through the list (`/open-items`), which
                // is rewritten every few messages. A reworded one gets a new number, so a check meant for the old
                // wording fails instead of landing on something else.
                // Items the model reports done are checked, not dropped, so the list shows progress.
                // Only ids that were sent and are still unchecked count; a hallucinated id does nothing.
                for v in o["points_faits"]?.arrayValue ?? [] {
                    guard let pid = v.intValue ?? v.stringValue.flatMap({ Int64($0.trimmingCharacters(in: CharacterSet(charactersIn: "[] #"))) }) else { continue }
                    try db.execute(sql: "UPDATE open_points SET done=1, done_at=? WHERE id=? AND session_id=? AND done=0", arguments: [now, pid, id])
                }
                if let points = o["points_ouverts"]?.arrayValue {
                    // The model sometimes returns Markdown bullets, or the whole list in a single string.
                    let texts = points.compactMap(\.stringValue).flatMap { $0.components(separatedBy: "\n") }.map { line -> String in
                        var t = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        while let c = t.first, "-*•".contains(c) { t = String(t.dropFirst()).trimmingCharacters(in: .whitespaces) }
                        if t.hasPrefix("[ ]") { t = String(t.dropFirst(3)).trimmingCharacters(in: .whitespaces) }
                        return Self.withoutNumber(t)
                    }
                    let wanted = Set(texts.map { $0.lowercased() })
                    var kept = Set<String>()
                    for r in try Row.fetchAll(db, sql: "SELECT id, text, origin, done FROM open_points WHERE session_id=? ORDER BY done DESC, id",
                                              arguments: [id]) {
                        let text = (r["text"] as String).lowercased()
                        let replaceable = (r["origin"] as String) == "machine" && (r["done"] as Int) == 0
                        if replaceable && (!wanted.contains(text) || kept.contains(text)) {
                            try db.execute(sql: "DELETE FROM open_points WHERE id=?", arguments: [r["id"] as Int64])
                        } else {
                            kept.insert(text)
                        }
                    }
                    for p in texts where !p.isEmpty && kept.insert(p.lowercased()).inserted {
                        try db.execute(sql: "INSERT INTO open_points(session_id, text, origin, run_id, created_at) VALUES(?, ?, 'machine', ?, ?)",
                                       arguments: [id, p, run, now])
                    }
                }
            }
            return (nil, .object(o))
        case .retrospective, .report:
            let body = Self.stripFence(r.text)
            let id = try storeResult(kind: job.type.rawValue, run: run, scope: input.sessions, body: body, data: nil)
            return (id, nil)
        case .cleanup:
            let o = try Self.parseObject(r.text)
            let data = JSONValue.object(["sessions": o["sessions"] ?? .array([])])
            let id = try storeResult(kind: "cleanup", run: run, scope: input.sessions, body: o["synthese"]?.stringValue ?? "", data: data)
            return (id, data)
        case .duplicates:
            let o = try Self.parseObject(r.text)
            let known = Set(input.sessions)
            // Safeguard: an id invented or shortened by the model is removed; a group of fewer than two sessions disappears.
            let groups: [JSONValue] = (o["groupes"]?.arrayValue ?? []).compactMap { g in
                let ids = g["sessions"]?.stringArray.compactMap { s in known.contains(s) ? s : known.first { $0.hasPrefix(s) && s.count >= 8 } } ?? []
                guard Set(ids).count >= 2 else { return nil }
                var obj = g.objectValue ?? [:]
                obj["sessions"] = .array(Array(NSOrderedSet(array: ids)).compactMap { ($0 as? String).map(JSONValue.string) })
                let pivot = g["pivot"]?.stringValue.flatMap { p in ids.first { $0 == p || $0.hasPrefix(p) } } ?? ids[0]
                obj["pivot"] = .string(pivot)
                return .object(obj)
            }
            let proofs = try db.read { try TaskContext.proofs($0, sessions: input.sessions) }
            let data = JSONValue.object(["groupes": .array(groups), "preuves": try JSONValue.from(proofs)])
            let body = Self.renderDuplicates(groups: groups, proofs: proofs)
            let id = try storeResult(kind: "duplicates", run: run, scope: input.sessions, body: body, data: data)
            return (id, data)
        case .search:
            let o = try Self.parseObject(r.text)
            guard job.params["phase"]?.stringValue == "tri" else { return (nil, try NLSearch.parseQueries(o)) }
            let data = NLSearch.parsePicks(o, job: job, known: input.sessions)
            let id = try storeResult(kind: "search", run: run, scope: input.sessions, body: NLSearch.render(data), data: data)
            return (id, data)
        case .export:
            let o = try Self.parseObject(r.text)
            guard o["titre"]?.stringValue != nil, o["corps"]?.stringValue != nil else { throw LLMFailure(.response, L("incomplete draft (title or body missing)")) }
            return (nil, .object(o))
        }
    }

    func storeResult(kind: String, run: Int64, scope: [String], body: String, data: JSONValue?) throws -> Int64 {
        let scopeJSON = String(decoding: try JSONEncoder().encode(scope), as: UTF8.self)
        let dataJSON = try data.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        return try db.write { db in
            try db.execute(sql: "INSERT INTO analysis_results(run_id, kind, scope, body_markdown, data, created_at) VALUES(?, ?, ?, ?, ?, ?)",
                           arguments: [run, kind, scopeJSON, body, dataJSON, nowMs()])
            return db.lastInsertedRowID
        }
    }

    static func renderDuplicates(groups: [JSONValue], proofs: [TaskContext.Proof]) -> String {
        var out = ["# " + L("Split topics"), "", L(format: "%1$lld proposed group%2$@, %3$lld piece%4$@ of mechanical evidence.", groups.count, groups.count > 1 ? "s" : "", proofs.count, proofs.count > 1 ? "s" : "")]
        for g in groups {
            out.append("")
            out.append("## \(g["sujet"]?.stringValue ?? "?") (\(g["type"]?.stringValue ?? "?"))")
            out.append("- pivot `\(g["pivot"]?.stringValue ?? "?")`")
            for s in g["sessions"]?.stringArray ?? [] where s != g["pivot"]?.stringValue { out.append("- `\(s)`") }
            if let r = g["raison"]?.stringValue { out.append(r) }
        }
        if !proofs.isEmpty {
            out.append("")
            out.append("## " + L("Mechanical evidence"))
            for p in proofs { out.append("- `\(p.session)` : \(p.detail)") }
        }
        return out.joined(separator: "\n")
    }

    /// JSON object of a reply: tolerates a ```json fence and text around it.
    static func parseObject(_ text: String) throws -> [String: JSONValue] {
        let t = stripFence(text)
        guard let a = t.firstIndex(of: "{"), let b = t.lastIndex(of: "}"), a < b,
              let v = try? JSONDecoder().decode(JSONValue.self, from: Data(t[a...b].utf8)), let o = v.objectValue else {
            throw LLMFailure(.response, L("response without a readable JSON object"))
        }
        return o
    }

    /// An open item without the number(s) in brackets it was sent with, which some models copy into its text.
    static func withoutNumber(_ item: String) -> String {
        guard let r = item.range(of: #"^(\[\d+\]\s*)+"#, options: .regularExpression) else { return item }
        return String(item[r.upperBound...])
    }

    static func stripFence(_ text: String) -> String {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("```") {
            if let nl = t.firstIndex(of: "\n") { t = String(t[t.index(after: nl)...]) }
            if t.hasSuffix("```") { t = String(t.dropLast(3)) }
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Background triggers (§7.2: N messages, X minutes idle, end of session)

    public func startBackground(interval: TimeInterval = 60) {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 20, repeating: interval)
        t.setEventHandler { [weak self] in self?.backgroundTick() }
        t.resume()
        timer = t
    }

    /// One pass: queues the logs to recompute. Nothing if the background engine is disabled or has no provider.
    @discardableResult
    public func backgroundTick(now: Int64 = nowMs(), limit: Int = 3) -> [String] {
        guard setting("llm.background.enabled")?.boolValue == true else { return [] }
        let route = self.route(.journal)
        let config = providerConfig()
        guard route.chain.contains(where: { $0.kind.map { isConfigured($0, config) } ?? false }) else { return [] }
        let since = setting("llm.background.since")?.intValue ?? 0
        let every = Int(route.params["every_messages"]?.intValue ?? 20)
        let idleMs = (route.params["idle_minutes"]?.intValue ?? 15) * 60_000
        let busy = queuedSessions
        // A log cut short by the daemon stopping (reinstall, restart) does not count as an attempt:
        // otherwise it would stay failed until the session's next message.
        let rows = (try? db.read { db in
            try Row.fetchAll(db, sql: """
                SELECT s.id, s.message_count, s.last_message_at,
                  (SELECT input_messages FROM llm_runs r WHERE r.session_id=s.id AND r.task_type='journal' AND r.status='ok' ORDER BY r.id DESC LIMIT 1) AS done_n,
                  (SELECT max(started_at) FROM llm_runs r WHERE r.session_id=s.id AND r.task_type='journal'
                     AND coalesce(r.failure_reason,'') != ?1) AS last_try,
                  (SELECT status FROM llm_runs r WHERE r.session_id=s.id AND r.task_type='journal'
                     AND coalesce(r.failure_reason,'') != ?1 ORDER BY r.id DESC LIMIT 1) AS last_status
                FROM sessions s
                WHERE s.deleted_at IS NULL AND s.last_message_at > ?2 AND s.message_count > 0
                ORDER BY s.last_message_at DESC LIMIT 200
                """, arguments: [LLMEngine.interruptedReason, since])
        }) ?? []
        var queued: [String] = []
        for r in rows {
            let id: String = r["id"]
            guard !busy.contains(id) else { continue }
            let n: Int = r["message_count"] ?? 0, done: Int = r["done_n"] ?? 0
            let last: Int64 = r["last_message_at"] ?? 0
            let lastTry: Int64? = r["last_try"]
            let fresh = n - done
            guard fresh > 0 else { continue }
            // Nothing new since the last attempt; after a failure, at least 30 min before retrying.
            if let lt = lastTry {
                if lt > last { continue }
                if (r["last_status"] as String?) == "failed", now - lt < 1_800_000 { continue }
            }
            guard fresh >= every || now - last >= idleMs else { continue }
            if (try? submit(LLMJob(type: .journal, sessions: [id], trigger: "background"))) != nil { queued.append(id) }
            if queued.count >= limit { break }
        }
        return queued
    }
}

/// Two-layer texts and open items (§3.2): the user only writes `user_*` and "user" items.
public enum TwoLayer {
    public static let fields = ["title", "summary", "journal", "tags", "notes"]

    public static func edit(_ db: Database, session: String, field: String, value: String) throws {
        guard fields.contains(field) else { throw LLMFailure(.configuration, L(format: "unknown field: %@", field)) }
        try db.execute(sql: """
            INSERT INTO text_fields(session_id, field, user_value, user_at) VALUES(?, ?, ?, ?)
            ON CONFLICT(session_id, field) DO UPDATE SET user_value=excluded.user_value, user_at=excluded.user_at
            """, arguments: [session, field, value, nowMs()])
    }

    /// "Revert to the generated version": `user_value` set to NULL.
    public static func revert(_ db: Database, session: String, field: String) throws {
        guard fields.contains(field) else { throw LLMFailure(.configuration, L(format: "unknown field: %@", field)) }
        try db.execute(sql: "UPDATE text_fields SET user_value=NULL, user_at=NULL WHERE session_id=? AND field=?", arguments: [session, field])
    }

    @discardableResult
    public static func addPoint(_ db: Database, session: String, text: String) throws -> Int64 {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { throw LLMFailure(.configuration, L("empty item")) }
        try db.execute(sql: "INSERT INTO open_points(session_id, text, origin, created_at) VALUES(?, ?, 'user', ?)", arguments: [session, t, nowMs()])
        return db.lastInsertedRowID
    }

    /// Check or uncheck: allowed on any item (a checked machine item is no longer replaced).
    public static func setDone(_ db: Database, session: String, point: Int64, done: Bool) throws {
        try db.execute(sql: "UPDATE open_points SET done=?, done_at=? WHERE id=? AND session_id=?",
                       arguments: [done ? 1 : 0, done ? nowMs() : nil, point, session])
        guard db.changesCount == 1 else { throw LLMFailure(.configuration, L(format: "item %@ not found for this session", "\(point)")) }
    }

    /// Delete: only an item written by the user.
    public static func deletePoint(_ db: Database, session: String, point: Int64) throws {
        try db.execute(sql: "DELETE FROM open_points WHERE id=? AND session_id=? AND origin='user'", arguments: [point, session])
        guard db.changesCount == 1 else { throw LLMFailure(.configuration, L("only an item you wrote can be deleted")) }
    }

    /// Items of the session in display order (numbered from 1 by the CLI).
    public static func points(_ db: Database, session: String) throws -> [Row] {
        try Row.fetchAll(db, sql: "SELECT * FROM open_points WHERE session_id=? ORDER BY id", arguments: [session])
    }
}
