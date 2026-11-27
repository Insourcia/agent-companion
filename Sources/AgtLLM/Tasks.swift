import AgtCore
import Foundation
import GRDB

extension LLMEngine {
    // MARK: Entrées par type

    func buildInput(_ job: LLMJob, _ route: Route) throws -> Input {
        let prompt = Prompts.prompt(job.type)
        let max = route.maxInputChars
        return try db.read { db -> Input in
            switch job.type {
            case .titre, .journal, .retrospective:
                guard let id = job.sessions.first else { throw LLMFailure(.configuration, "session attendue") }
                let meta = try TaskContext.metadata(db, session: id)
                let count = try Int.fetchOne(db, sql: "SELECT message_count FROM sessions WHERE id=?", arguments: [id]) ?? 0
                var since: Int64?
                var prior = ""
                if job.type == .journal, job.trigger == "fond",
                   let last = try Row.fetchOne(db, sql: """
                       SELECT input_last_ts FROM llm_runs WHERE session_id=? AND task_type='journal' AND status='ok' AND input_last_ts IS NOT NULL
                       ORDER BY id DESC LIMIT 1
                       """, arguments: [id]),
                   let journal = try TaskContext.textValue(db, session: id, field: "journal") {
                    since = last["input_last_ts"]
                    let points = try String.fetchAll(db, sql: "SELECT text FROM open_points WHERE session_id=? AND done=0 ORDER BY id", arguments: [id])
                    prior = "\n\nJOURNAL PRÉCÉDENT\n\(journal)\n\nPOINTS OUVERTS PRÉCÉDENTS\n" + (points.isEmpty ? "(aucun)" : points.map { "- \($0)" }.joined(separator: "\n"))
                }
                // Rétrospective répétée (mode incrémental du skill session-retrospective) : la précédente fait foi
                // pour la période qu'elle couvre, seul le transcript d'après est envoyé. `full` force la relecture.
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
            case .rapport, .nettoyage, .doublons:
                var ids = job.sessions
                var request: String
                if ids.isEmpty {
                    let days = Int(job.params["days"]?.intValue ?? (job.type == .rapport ? 7 : 30))
                    let project = job.params["project"]?.stringValue
                    ids = try TaskContext.recentSessions(db, days: days, project: project)
                    request = "période : \(days) derniers jours\(job.params["days"] == nil ? " (valeur par défaut, non choisie)" : "")"
                        + " · projets : \(project.map { "chemin contenant « \($0) »" } ?? "tous")"
                } else {
                    request = "sélection de \(ids.count) session\(ids.count > 1 ? "s" : "") choisie\(ids.count > 1 ? "s" : "")"
                }
                guard !ids.isEmpty else { throw LLMFailure(.configuration, "aucune session dans la période") }
                var parts: [String] = ["DEMANDE\n" + request]
                if job.type == .rapport { parts.append("CHIFFRES CALCULÉS PAR L'APP\n" + (try TaskContext.aggregates(db, sessions: ids))) }
                if job.type == .doublons {
                    let proofs = try TaskContext.proofs(db, sessions: ids)
                    parts.append("PREUVES MÉCANIQUES\n" + (proofs.isEmpty ? "(aucune)" : proofs.map { "- \($0.session) : \($0.detail)" }.joined(separator: "\n")))
                }
                var cards: [String] = []
                var size = parts.joined().utf8.count
                var truncated = false
                for id in ids {
                    let c = try TaskContext.compactCard(db, session: id, lastExchanges: job.type == .nettoyage ? 6 : 0)
                    size += c.utf8.count + 2
                    if size > max { truncated = true; break }
                    cards.append(c)
                }
                parts.append("SESSIONS (\(cards.count)\(truncated ? " sur \(ids.count), la liste a été coupée" : ""))\n\n" + cards.joined(separator: "\n\n"))
                return Input(system: prompt.text, user: parts.joined(separator: "\n\n"), promptVersion: prompt.version, truncated: truncated,
                             inputMessages: nil, inputLastTs: nil, sessions: Array(ids.prefix(cards.count)), wantsJSON: job.type != .rapport)
            case .recherche:
                return try NLSearch.input(db, job: job, prompt: prompt, maxChars: max)
            case .export:
                guard let id = job.sessions.first else { throw LLMFailure(.configuration, "session attendue") }
                let dest = job.params["destination"]?.stringValue ?? "obsidian"
                var parts = ["DESTINATION : \(dest)", "MÉTADONNÉES\n" + (try TaskContext.metadata(db, session: id))]
                for f in ["resume", "journal", "notes"] {
                    if let v = try TaskContext.textValue(db, session: id, field: f) { parts.append(f.uppercased() + "\n" + Outbound.clean(v)) }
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

    // MARK: Application du résultat (règle des deux couches, §3.2)

    func apply(_ job: LLMJob, input: Input, response r: LLMResponse, run: Int64) throws -> (Int64?, JSONValue?) {
        let now = nowMs()
        switch job.type {
        case .titre, .journal:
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
                try put("titre", o["titre"]?.stringValue.map { oneLine($0, max: 120) })
                guard job.type == .journal else { return }
                try put("resume", o["resume"]?.stringValue)
                try put("journal", o["journal"]?.stringValue ?? o["journal"]?.stringArray.joined(separator: "\n"))
                let tags = o["etiquettes"]?.stringArray ?? []
                if !tags.isEmpty { try put("etiquettes", tags.joined(separator: ", ")) }
                // Seuls les points « machine » non cochés sont remplacés ; ceux de l'utilisateur ne bougent jamais.
                if let points = o["points_ouverts"]?.arrayValue {
                    try db.execute(sql: "DELETE FROM open_points WHERE session_id=? AND origin='machine' AND done=0", arguments: [id])
                    let kept = Set(try String.fetchAll(db, sql: "SELECT lower(text) FROM open_points WHERE session_id=?", arguments: [id]))
                    // Le modèle rend parfois des puces Markdown, ou toute la liste dans une seule chaîne.
                    let texts = points.compactMap(\.stringValue).flatMap { $0.components(separatedBy: "\n") }.map { line -> String in
                        var t = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        while let c = t.first, "-*•".contains(c) { t = String(t.dropFirst()).trimmingCharacters(in: .whitespaces) }
                        if t.hasPrefix("[ ]") { t = String(t.dropFirst(3)).trimmingCharacters(in: .whitespaces) }
                        return t
                    }
                    for p in texts where !p.isEmpty && !kept.contains(p.lowercased()) {
                        try db.execute(sql: "INSERT INTO open_points(session_id, text, origin, run_id, created_at) VALUES(?, ?, 'machine', ?, ?)",
                                       arguments: [id, p, run, now])
                    }
                }
            }
            return (nil, .object(o))
        case .retrospective, .rapport:
            let body = Self.stripFence(r.text)
            let id = try storeResult(kind: job.type.rawValue, run: run, scope: input.sessions, body: body, data: nil)
            return (id, nil)
        case .nettoyage:
            let o = try Self.parseObject(r.text)
            let data = JSONValue.object(["sessions": o["sessions"] ?? .array([])])
            let id = try storeResult(kind: "nettoyage", run: run, scope: input.sessions, body: o["synthese"]?.stringValue ?? "", data: data)
            return (id, data)
        case .doublons:
            let o = try Self.parseObject(r.text)
            let known = Set(input.sessions)
            // Garde-fou : un identifiant inventé ou abrégé par le modèle est retiré ; un groupe de moins de deux sessions disparaît.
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
            let body = Self.renderDoublons(groups: groups, proofs: proofs)
            let id = try storeResult(kind: "doublons", run: run, scope: input.sessions, body: body, data: data)
            return (id, data)
        case .recherche:
            let o = try Self.parseObject(r.text)
            guard job.params["phase"]?.stringValue == "tri" else { return (nil, try NLSearch.parseQueries(o)) }
            let data = NLSearch.parsePicks(o, job: job, known: input.sessions)
            let id = try storeResult(kind: "recherche", run: run, scope: input.sessions, body: NLSearch.render(data), data: data)
            return (id, data)
        case .export:
            let o = try Self.parseObject(r.text)
            guard o["titre"]?.stringValue != nil, o["corps"]?.stringValue != nil else { throw LLMFailure(.reponse, "rédaction incomplète (titre ou corps manquant)") }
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

    static func renderDoublons(groups: [JSONValue], proofs: [TaskContext.Proof]) -> String {
        var out = ["# Sujets éclatés", "", "\(groups.count) groupe\(groups.count > 1 ? "s" : "") proposé\(groups.count > 1 ? "s" : ""), \(proofs.count) preuve\(proofs.count > 1 ? "s" : "") mécanique\(proofs.count > 1 ? "s" : "")."]
        for g in groups {
            out.append("")
            out.append("## \(g["sujet"]?.stringValue ?? "?") (\(g["type"]?.stringValue ?? "?"))")
            out.append("- pivot `\(g["pivot"]?.stringValue ?? "?")`")
            for s in g["sessions"]?.stringArray ?? [] where s != g["pivot"]?.stringValue { out.append("- `\(s)`") }
            if let r = g["raison"]?.stringValue { out.append(r) }
        }
        if !proofs.isEmpty {
            out.append("")
            out.append("## Preuves mécaniques")
            for p in proofs { out.append("- `\(p.session)` : \(p.detail)") }
        }
        return out.joined(separator: "\n")
    }

    /// Objet JSON d'une réponse : tolère une clôture ```json et du texte autour.
    static func parseObject(_ text: String) throws -> [String: JSONValue] {
        let t = stripFence(text)
        guard let a = t.firstIndex(of: "{"), let b = t.lastIndex(of: "}"), a < b,
              let v = try? JSONDecoder().decode(JSONValue.self, from: Data(t[a...b].utf8)), let o = v.objectValue else {
            throw LLMFailure(.reponse, "réponse sans objet JSON lisible")
        }
        return o
    }

    static func stripFence(_ text: String) -> String {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("```") {
            if let nl = t.firstIndex(of: "\n") { t = String(t[t.index(after: nl)...]) }
            if t.hasSuffix("```") { t = String(t.dropLast(3)) }
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Déclencheurs de fond (§7.2 : N messages, X minutes d'inactivité, fin de session)

    public func startBackground(interval: TimeInterval = 60) {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 20, repeating: interval)
        t.setEventHandler { [weak self] in self?.backgroundTick() }
        t.resume()
        timer = t
    }

    /// Une passe : met en file les journaux à recalculer. Rien si le moteur de fond est désactivé ou sans fournisseur.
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
        // Un journal coupé par l'arrêt du démon (réinstallation, redémarrage) ne compte pas comme un essai :
        // sinon il resterait en échec jusqu'au prochain message de la session.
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
            // Rien de nouveau depuis le dernier essai ; après un échec, au moins 30 min avant de réessayer.
            if let lt = lastTry {
                if lt > last { continue }
                if (r["last_status"] as String?) == "echec", now - lt < 1_800_000 { continue }
            }
            guard fresh >= every || now - last >= idleMs else { continue }
            if (try? submit(LLMJob(type: .journal, sessions: [id], trigger: "fond"))) != nil { queued.append(id) }
            if queued.count >= limit { break }
        }
        return queued
    }
}

/// Textes à deux couches et points ouverts (§3.2) : l'utilisateur n'écrit que `user_*` et les points « utilisateur ».
public enum TwoLayer {
    public static let fields = ["titre", "resume", "journal", "etiquettes", "notes"]

    public static func edit(_ db: Database, session: String, field: String, value: String) throws {
        guard fields.contains(field) else { throw LLMFailure(.configuration, "champ inconnu : \(field)") }
        try db.execute(sql: """
            INSERT INTO text_fields(session_id, field, user_value, user_at) VALUES(?, ?, ?, ?)
            ON CONFLICT(session_id, field) DO UPDATE SET user_value=excluded.user_value, user_at=excluded.user_at
            """, arguments: [session, field, value, nowMs()])
    }

    /// « Revenir à la version générée » : `user_value` à NULL.
    public static func revert(_ db: Database, session: String, field: String) throws {
        guard fields.contains(field) else { throw LLMFailure(.configuration, "champ inconnu : \(field)") }
        try db.execute(sql: "UPDATE text_fields SET user_value=NULL, user_at=NULL WHERE session_id=? AND field=?", arguments: [session, field])
    }

    @discardableResult
    public static func addPoint(_ db: Database, session: String, text: String) throws -> Int64 {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { throw LLMFailure(.configuration, "point vide") }
        try db.execute(sql: "INSERT INTO open_points(session_id, text, origin, created_at) VALUES(?, ?, 'utilisateur', ?)", arguments: [session, t, nowMs()])
        return db.lastInsertedRowID
    }

    /// Cocher ou décocher : permis sur tout point (un point machine coché n'est plus remplacé).
    public static func setDone(_ db: Database, session: String, point: Int64, done: Bool) throws {
        try db.execute(sql: "UPDATE open_points SET done=?, done_at=? WHERE id=? AND session_id=?",
                       arguments: [done ? 1 : 0, done ? nowMs() : nil, point, session])
        guard db.changesCount == 1 else { throw LLMFailure(.configuration, "point \(point) introuvable pour cette session") }
    }

    /// Supprimer : seulement un point écrit par l'utilisateur.
    public static func deletePoint(_ db: Database, session: String, point: Int64) throws {
        try db.execute(sql: "DELETE FROM open_points WHERE id=? AND session_id=? AND origin='utilisateur'", arguments: [point, session])
        guard db.changesCount == 1 else { throw LLMFailure(.configuration, "seul un point écrit par toi se supprime") }
    }

    /// Points de la session dans l'ordre d'affichage (numérotés à partir de 1 par le CLI).
    public static func points(_ db: Database, session: String) throws -> [Row] {
        try Row.fetchAll(db, sql: "SELECT * FROM open_points WHERE session_id=? ORDER BY id", arguments: [session])
    }
}
