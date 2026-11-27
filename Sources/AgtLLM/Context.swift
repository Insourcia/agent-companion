import AgtCore
import Foundation
import GRDB

/// Entrées des tâches, tirées de la base seule (jamais des transcripts : les sorties d'outils n'y sont pas).
/// Tout texte de session passe par `Outbound.clean` avant le modèle : blocs privés et système retirés, secrets masqués.
public enum TaskContext {
    public struct Transcript {
        public var text: String
        public var truncated: Bool
        public var messages: Int
        public var lastTs: Int64?
    }

    static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.dateFormat = "dd/MM HH:mm"
        return f
    }()
    static func stamp(_ ms: Int64?) -> String {
        guard let ms else { return "--/-- --:--" }
        return timeFmt.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    /// Transcript abrégé de la session mère : prompts, réponses, une ligne par appel d'outil.
    /// Trop long, il est tronqué **au début**, pour garder la fin de la session (§7.3, point 6).
    public static func transcript(_ db: Database, session id: String, since: Int64? = nil, maxChars: Int) throws -> Transcript {
        var sql = """
            SELECT uuid, type, ts, text FROM messages
            WHERE session_id=? AND subagent_id IS NULL AND type IN ('user','assistant') AND is_meta=0
            """
        var args: [DatabaseValueConvertible] = [id]
        if let since { sql += " AND ts > ?"; args.append(since) }
        sql += " ORDER BY ts, rowid"
        let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))
        var tools: [String: [(String, String)]] = [:]
        let toolSQL = """
            SELECT t.message_uuid, t.tool, t.summary FROM tool_calls t JOIN messages m ON m.uuid=t.message_uuid
            WHERE m.session_id=? AND m.subagent_id IS NULL\(since != nil ? " AND m.ts > ?" : "") ORDER BY t.id
            """
        for r in try Row.fetchAll(db, sql: toolSQL, arguments: StatementArguments(args)) {
            tools[r["message_uuid"], default: []].append((r["tool"] ?? "?", r["summary"] ?? ""))
        }
        var lines: [String] = []
        var count = 0
        var last: Int64?
        for r in rows {
            let uuid: String = r["uuid"], type: String = r["type"] ?? "", ts: Int64? = r["ts"]
            let text: String? = r["text"]
            let calls = tools[uuid] ?? []
            guard (text?.isEmpty == false) || !calls.isEmpty else { continue }
            count += 1
            last = ts ?? last
            if let t = text, !t.isEmpty {
                let who = type == "user" ? "Toi" : "Agent"
                let body = Outbound.clean(type == "user" ? cleanPrompt(t) : t)
                if !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lines.append("[\(stamp(ts))] \(who) : \(String(body.prefix(6_000)))")
                }
            }
            for (tool, summary) in calls { lines.append("  → \(tool) : \(oneLine(Outbound.clean(summary), max: 300))") }
        }
        var text = lines.joined(separator: "\n")
        var truncated = false
        if text.utf8.count > maxChars {
            truncated = true
            var kept: [String] = []
            var size = 0
            for l in lines.reversed() {
                size += l.utf8.count + 1
                if size > maxChars { break }
                kept.append(l)
            }
            text = "[… début de la session tronqué …]\n" + kept.reversed().joined(separator: "\n")
        }
        return Transcript(text: text, truncated: truncated, messages: count, lastTs: last)
    }

    /// Métadonnées d'une session, en lignes « clé : valeur ».
    public static func metadata(_ db: Database, session id: String) throws -> String {
        guard let s = try Queries.summary(db, id: id) else { return "session \(id) inconnue" }
        let tools = try Int.fetchOne(db, sql: "SELECT count(*) FROM tool_calls t JOIN messages m ON m.uuid=t.message_uuid WHERE m.session_id=? AND m.subagent_id IS NULL", arguments: [id]) ?? 0
        let files = try Row.fetchAll(db, sql: "SELECT path, op, count FROM files_touched WHERE session_id=? ORDER BY count DESC LIMIT 30", arguments: [id])
        var out = [
            "identifiant : \(id)",
            "titre actuel : \(Outbound.clean(s.title))",
            "projet : \(s.project ?? "—")",
            "branche git : \(s.gitBranch ?? "—")",
            "période : \(stamp(s.startedAt)) → \(stamp(s.lastMessageAt)) (durée active ≈ \(try activeMinutes(db, session: id)) min)",
            "messages : \(s.messageCount) · appels d'outils : \(tools) · sous-agents : \(s.subagentCount)",
            "modèle : \(s.model ?? "—") · état : \(s.state.rawValue)",
        ]
        if !files.isEmpty {
            out.append("fichiers touchés : " + files.map { "\(Outbound.clean($0["path"] as String? ?? "")) (\($0["op"] as String? ?? "") ×\($0["count"] as Int? ?? 0))" }.joined(separator: ", "))
        }
        return out.joined(separator: "\n")
    }

    /// Somme des écarts de 5 min au plus entre messages consécutifs (même mesure que `multi-session-report`).
    public static func activeMinutes(_ db: Database, session id: String) throws -> Int {
        let ts = try Int64.fetchAll(db, sql: "SELECT ts FROM messages WHERE session_id=? AND subagent_id IS NULL AND ts IS NOT NULL ORDER BY ts", arguments: [id])
        var total: Int64 = 0
        for (a, b) in zip(ts, ts.dropFirst()) where b - a <= 300_000 { total += b - a }
        return Int(total / 60_000)
    }

    public static func textValue(_ db: Database, session id: String, field: String) throws -> String? {
        try String.fetchOne(db, sql: "SELECT COALESCE(user_value, generated_value) FROM text_fields WHERE session_id=? AND field=?", arguments: [id, field])
    }

    static func prompts(_ db: Database, session id: String, first: Bool, limit: Int) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT text FROM messages WHERE session_id=? AND subagent_id IS NULL AND type='user' AND is_meta=0 AND text IS NOT NULL AND text != ''
            ORDER BY ts \(first ? "ASC" : "DESC") LIMIT ?
            """, arguments: [id, limit]).map { oneLine(Outbound.clean(cleanPrompt($0)), max: 300) }
    }

    /// Fiche compacte d'une session pour les tâches multi-sessions.
    public static func compactCard(_ db: Database, session id: String, lastExchanges: Int = 0) throws -> String {
        guard let s = try Queries.summary(db, id: id) else { return "" }
        let edits = try Int.fetchOne(db, sql: """
            SELECT count(*) FROM tool_calls t JOIN messages m ON m.uuid=t.message_uuid
            WHERE m.session_id=? AND m.subagent_id IS NULL AND t.tool IN ('Edit', 'MultiEdit', 'Write', 'NotebookEdit')
            """, arguments: [id]) ?? 0
        let promptCount = try Int.fetchOne(db, sql: "SELECT count(*) FROM messages WHERE session_id=? AND subagent_id IS NULL AND type='user' AND is_meta=0 AND text IS NOT NULL AND text != ''", arguments: [id]) ?? 0
        let tools = try Int.fetchOne(db, sql: "SELECT count(*) FROM tool_calls t JOIN messages m ON m.uuid=t.message_uuid WHERE m.session_id=? AND m.subagent_id IS NULL", arguments: [id]) ?? 0
        var out = ["### \(id)",
                   "titre : \(Outbound.clean(s.title)) · projet : \(s.project ?? "—") · branche : \(s.gitBranch ?? "—")",
                   "période : \(stamp(s.startedAt)) → \(stamp(s.lastMessageAt)) · prompts : \(promptCount) · appels d'outils : \(tools) dont modifications de fichiers : \(edits) · actif ≈ \(try activeMinutes(db, session: id)) min · état : \(s.state.rawValue)"]
        if let r = try textValue(db, session: id, field: "resume") { out.append("résumé : \(oneLine(Outbound.clean(r), max: 500))") }
        if let f = try prompts(db, session: id, first: true, limit: 1).first { out.append("premier prompt : \(f)") }
        if let l = try prompts(db, session: id, first: false, limit: 1).first { out.append("dernier prompt : \(l)") }
        if lastExchanges > 0 {
            let t = try transcript(db, session: id, maxChars: 4_000)
            let tail = t.text.components(separatedBy: "\n").suffix(lastExchanges).map { String($0.prefix(600)) }
            if !tail.isEmpty { out.append("fin de la session :\n" + tail.joined(separator: "\n")) }
        }
        return out.joined(separator: "\n")
    }

    /// Agrégats du rapport : par projet et par jour, calculés ici plutôt que par le modèle.
    public static func aggregates(_ db: Database, sessions ids: [String]) throws -> String {
        var byProject: [String: (n: Int, active: Int)] = [:]
        var byDay: [String: Int] = [:]
        let day = DateFormatter()
        day.locale = Locale(identifier: "fr_FR")
        day.dateFormat = "yyyy-MM-dd (EEE)"
        var total = 0
        var resumed = 0
        var first: Int64?, last: Int64?
        for id in ids {
            guard let s = try Queries.summary(db, id: id) else { continue }
            let a = try activeMinutes(db, session: id)
            total += a
            let p = s.project ?? "—"
            byProject[p, default: (0, 0)].n += 1
            byProject[p, default: (0, 0)].active += a
            if let t = s.lastMessageAt { byDay[day.string(from: Date(timeIntervalSince1970: Double(t) / 1000)), default: 0] += 1 }
            if let st = s.startedAt, let l = s.lastMessageAt, l - st > 12 * 3_600_000 { resumed += 1 }
            if let st = s.startedAt { first = min(first ?? st, st) }
            if let l = s.lastMessageAt { last = max(last ?? l, l) }
        }
        var out = ["période : \(stamp(first)) → \(stamp(last))", "sessions : \(ids.count) · projets : \(byProject.count) · heures actives : \(String(format: "%.1f", Double(total) / 60))",
                   "sessions reprises (plus de 12 h entre premier et dernier message) : \(resumed) sur \(ids.count)", "", "par projet (sessions, heures actives) :"]
        for (p, v) in byProject.sorted(by: { $0.value.active > $1.value.active }) {
            out.append("- \(p) : \(v.n), \(String(format: "%.1f", Double(v.active) / 60)) h")
        }
        out.append("")
        out.append("par jour (sessions actives) :")
        for (d, n) in byDay.sorted(by: { $0.key < $1.key }) { out.append("- \(d) : \(n)") }
        return out.joined(separator: "\n")
    }

    /// Preuves natives des doublons (§7.2, ticket 10) : copies entre profils et sessions ouvertes.
    public struct Proof: Codable, Sendable, Equatable {
        public var session: String
        public var kind: String        // "copie_perimee", "divergee", "ouverte"
        public var detail: String
    }

    public static func proofs(_ db: Database, sessions ids: [String]) throws -> [Proof] {
        var out: [Proof] = []
        for id in ids {
            let copies = try Row.fetchAll(db, sql: """
                SELECT c.state, COALESCE(p.label, p.config_dir) AS profile FROM session_copies c JOIN profiles p ON p.id=c.profile_id
                WHERE c.session_id=? AND c.is_subagent=0 AND c.state IS NOT 'disparu'
                """, arguments: [id])
            if copies.count > 1 {
                for c in copies where (c["state"] as String?) == "en_retard" {
                    out.append(Proof(session: id, kind: "copie_perimee", detail: "copie périmée côté \(c["profile"] as String? ?? "?") : tout ce qu'elle contient existe dans l'autre profil"))
                }
                if copies.contains(where: { ($0["state"] as String?) == "divergente" }) {
                    out.append(Proof(session: id, kind: "divergee", detail: "DIVERGÉE : les copies de \(copies.compactMap { $0["profile"] as String? }.joined(separator: " et ")) ont continué chacune de leur côté"))
                }
            }
            if try Bool.fetchOne(db, sql: "SELECT 1 FROM live_processes WHERE session_id=?", arguments: [id]) == true {
                out.append(Proof(session: id, kind: "ouverte", detail: "OUVERTE : un processus claude la tient, ne pas la fusionner ni la jeter"))
            }
        }
        return out
    }

    /// Sessions d'une période (doublons, nettoyage, rapport sans sélection).
    public static func recentSessions(_ db: Database, days: Int, project: String? = nil) throws -> [String] {
        let since = nowMs() - Int64(days) * 86_400_000
        var sql = """
            SELECT s.id FROM sessions s LEFT JOIN projects p ON p.id=s.project_id
            WHERE s.deleted_at IS NULL AND s.last_message_at >= ? AND s.message_count > 0
            """
        var args: [DatabaseValueConvertible] = [since]
        if let project { sql += " AND p.cwd LIKE ?"; args.append("%\(project)%") }
        sql += " ORDER BY s.last_message_at DESC LIMIT 400"
        return try String.fetchAll(db, sql: sql, arguments: StatementArguments(args))
    }

    /// Projets des sessions, pour la politique « fournisseurs autorisés » (§7.3, point 1).
    public static func allowedProviders(_ db: Database, sessions ids: [String]) throws -> Set<String>? {
        var allowed: Set<String>?
        for id in ids {
            guard let json = try String.fetchOne(db, sql: """
                SELECT pp.allowed_providers FROM sessions s JOIN project_policies pp ON pp.project_id=s.project_id WHERE s.id=?
                """, arguments: [id]),
                  let list = try? JSONDecoder().decode([String].self, from: Data(json.utf8)) else { continue }
            allowed = (allowed ?? Set(list)).intersection(list)
        }
        return allowed
    }
}
