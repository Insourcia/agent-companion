import Foundation
import GRDB

/// État d'une session tel que l'affichent la liste, la fiche et le CLI.
public enum SessionState: String, Codable, Sendable, CaseIterable {
    /// Processus vivant, actif récemment.
    case vivante
    /// Processus vivant, sans message depuis plus d'une heure.
    case inactive
    /// Endormie par l'app (commande de reprise mémorisée).
    case endormie
    /// Aucun processus ; transcript présent, donc reprenable.
    case arretee = "arretee"
    /// Tous les transcripts ont disparu : consultable, plus reprenable.
    case archivee

    public var label: String {
        switch self {
        case .vivante: return L("Vivante")
        case .inactive: return L("Inactive")
        case .endormie: return L("Endormie")
        case .arretee: return L("Arrêtée")
        case .archivee: return L("Archivée")
        }
    }
    public var isLive: Bool { self == .vivante || self == .inactive }
    public var isResumable: Bool { self != .archivee }
}

/// Libellés de l'attente d'une session (valeurs de `waitingFor` écrites par Claude Code dans son registre).
public enum Waiting {
    public static func label(_ waitingFor: String) -> String {
        switch waitingFor {
        case "permission prompt": return L("Attend une permission")
        case "dialog open": return L("Boîte de dialogue ouverte")
        case "sandbox request": return L("Attend une autorisation du bac à sable")
        case "worker request": return L("Attend une validation")
        default: return L("Attend ta réponse")
        }
    }

    /// « Attend une permission depuis 3 min » : la durée vient de `statusUpdatedAt`.
    public static func label(_ waitingFor: String, since: Int64?, now: Int64 = nowMs()) -> String {
        let base = label(waitingFor)
        guard let since, now > since else { return base }
        let min = Int((now - since) / 60_000)
        if min < 1 { return base }
        if min < 60 { return L(format: "%@ depuis %lld min", base, min) }
        return L(format: "%@ depuis %lld h", base, min / 60)
    }

    /// « attend · 7 min » : la colonne d'activité de la liste, étroite, où le motif ne tient pas (il reste dans la
    /// bulle d'aide).
    public static func short(since: Int64?, now: Int64 = nowMs()) -> String {
        guard let since, now > since else { return L("attend") }
        let min = Int((now - since) / 60_000)
        if min < 1 { return L("attend") }
        if min < 60 { return L(format: "attend · %lld min", min) }
        return L(format: "attend · %lld h", min / 60)
    }
}

public enum TextOrigin: String, Codable, Sendable {
    case utilisateur, genere, claude, premierPrompt = "premier_prompt", aucun
}

public struct SessionSummary: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var title: String
    public var titleOrigin: TextOrigin
    public var state: SessionState
    public var project: String?
    public var startedAt: Int64?
    public var lastMessageAt: Int64?
    public var messageCount: Int
    public var subagentCount: Int
    public var model: String?
    public var profiles: [String]
    public var pinned: Bool
    public var costUSD: Double?
    public var tokensIn: Int64
    public var tokensOut: Int64
    public var gitBranch: String?
    public var rssBytes: Int64?
    public var pid: Int32?
    public var tty: String?
    public var itermSessionID: String?
    public var itermWindow: Int?
    public var itermTab: Int?
    public var liveStatus: String?
    public var sleptAt: Int64?
    public var cwd: String?

    /// Les autres noms de la session (titre généré par l'app, titre de Claude Code, premier prompt) : le filtre
    /// les trouve aussi, pour qu'un nom vu ailleurs retrouve la session.
    public var otherNames: [String]? = nil
    /// Ce que la session vivante attend de l'utilisateur (`permission prompt`, `input needed`…), sinon nil.
    public var waitingFor: String? = nil
    /// Depuis quand l'état du registre (`busy`, `idle`, `waiting`) n'a pas changé (ms).
    public var statusSince: Int64? = nil
    public var isWaiting: Bool { waitingFor != nil }
    /// Ce que les hooks de Claude Code (`agco hook`) ajoutent au registre, pour une session vivante.
    public struct HookFlags: Codable, Sendable, Hashable {
        /// Un tour s'est fini depuis le dernier passage de l'onglet au premier plan.
        public var unread: Bool
        /// Le dernier tour a échoué sur la limite d'usage (`rate_limit`).
        public var blockedByQuota: Bool
        /// Le dernier tour a laissé des tâches de fond en cours.
        public var backgroundWork: Bool
    }
    public var hook: HookFlags? = nil
    public var isUnread: Bool { hook?.unread == true }
    public var projectName: String { project.map { ($0 as NSString).lastPathComponent } ?? "—" }

    /// Filtre tapé : nom affiché, autres noms, projet, début de l'identifiant ; sans casse ni accents.
    public func matches(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return true }
        func has(_ s: String?) -> Bool { s?.range(of: t, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        return has(title) || (otherNames ?? []).contains(where: has) || has(project) || id.hasPrefix(t.lowercased())
    }
}

public struct SessionFilter: Sendable {
    public enum Scope: String, Sendable { case all, live, asleep, archived }
    public var scope: Scope = .all
    public var profile: String?
    public var project: String?
    public var since: Int64?
    public var pinnedOnly = false
    public var limit: Int?
    public var text: String?
    public init() {}
}

public struct CopyInfo: Codable, Sendable, Hashable {
    public var profile: String
    public var configDir: String
    public var path: String
    public var state: String
    public var size: Int64
    public var isSubagent: Bool
    public var ccVersion: String?
}

public struct SubagentInfo: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var type: String?
    public var model: String?
    public var messageCount: Int
    public var firstAt: Int64?
    public var lastAt: Int64?
    /// Description donnée au lancement (« Market size and structure »), et l'appel d'outil qui l'a lancé.
    public var description: String? = nil
    public var toolUseID: String? = nil
}

public struct TextFieldValue: Codable, Sendable, Hashable {
    public var field: String
    public var value: String?
    public var origin: TextOrigin
    public var generatedValue: String?
    public var generatedAt: Int64?
    public var generatedModel: String?
    public var userValue: String?
    public var userAt: Int64?

    public init(field: String, value: String?, origin: TextOrigin, generatedValue: String? = nil, generatedAt: Int64? = nil,
                generatedModel: String? = nil, userValue: String? = nil, userAt: Int64? = nil) {
        self.field = field; self.value = value; self.origin = origin; self.generatedValue = generatedValue
        self.generatedAt = generatedAt; self.generatedModel = generatedModel; self.userValue = userValue; self.userAt = userAt
    }
}

public struct OpenPoint: Codable, Sendable, Hashable, Identifiable {
    public var id: Int64
    public var text: String
    public var origin: String
    public var done: Bool
}

public struct FileTouched: Codable, Sendable, Hashable {
    public var path: String
    public var op: String
    public var count: Int
    public var lastAt: Int64?
}

public struct SessionDetail: Codable, Sendable {
    public var summary: SessionSummary
    public var copies: [CopyInfo]
    public var subagents: [SubagentInfo]
    public var texts: [TextFieldValue]
    public var openPoints: [OpenPoint]
    public var files: [FileTouched]
    public var toolCallCount: Int
    public var resumeCommand: String?
    public var sleepNote: String?
    public var children: Int64?
    /// Liste de tâches native (`TaskCreate`, `TaskUpdate`, `TodoWrite`), reconstituée sans modèle.
    public var tasks: TaskListSummary? = nil
}

public struct SearchHit: Codable, Sendable, Hashable, Identifiable {
    public var id: Int64          // rowid du document
    public var sessionID: String
    public var messageUUID: String
    public var kind: String
    public var ts: Int64?
    public var snippet: String
}

public struct SearchResult: Codable, Sendable {
    public var query: String
    public var elapsedMs: Double
    public var total: Int
    public var groups: [SearchGroup]
}

public struct SearchGroup: Codable, Sendable, Identifiable {
    public var id: String { session.id }
    public var session: SessionSummary
    public var hits: [SearchHit]
}

/// Une session trouvée par son contenu : nombre de messages trouvés et le meilleur d'entre eux.
public struct SessionMatch: Codable, Sendable, Hashable {
    public var sessionID: String
    public var count: Int
    /// Score FTS du meilleur message (bm25 : plus petit = plus pertinent).
    public var rank: Double
    public var messageUUID: String
    public var kind: String
    public var ts: Int64?
    /// Extrait du meilleur message, termes trouvés entre crochets.
    public var snippet: String
}

public struct SessionMatches: Codable, Sendable {
    public var query: String
    public var elapsedMs: Double
    /// Messages trouvés, toutes sessions confondues.
    public var total: Int
    /// Par pertinence du meilleur message.
    public var matches: [SessionMatch]
}

/// Requêtes en lecture, partagées par l'app et le CLI (spec §2 : lecture seule, sans passer par le démon).
public enum Queries {
    /// Seuil au-delà duquel une session vivante sans message est « inactive ».
    public static let inactiveAfterMs: Int64 = 3_600_000

    static let summarySelect = """
        SELECT s.*, p.cwd AS project_cwd,
          (SELECT user_value FROM text_fields WHERE session_id=s.id AND field='titre') AS t_user,
          (SELECT generated_value FROM text_fields WHERE session_id=s.id AND field='titre') AS t_gen,
          (SELECT group_concat(DISTINCT COALESCE(pr.label, pr.config_dir)) FROM session_copies c JOIN profiles pr ON pr.id=c.profile_id
             WHERE c.session_id=s.id AND c.is_subagent=0) AS profile_labels,
          (SELECT count(*) FROM session_copies c WHERE c.session_id=s.id AND c.is_subagent=0 AND c.state IS NOT 'disparu') AS alive_copies,
          lp.pid AS lp_pid, lp.tty AS lp_tty, lp.status AS lp_status, lp.iterm_session_id AS lp_iterm,
          lp.iterm_window AS lp_iwin, lp.iterm_tab AS lp_itab, lp.waiting_for AS lp_waiting, lp.status_since AS lp_since,
          (lp.rss_bytes + COALESCE(lp.children_rss_bytes, 0)) AS lp_rss,
          ss.slept_at AS ss_slept_at,
          sh.stop_at AS sh_stop, sh.focused_at AS sh_focus, sh.prompt_at AS sh_prompt, sh.failure AS sh_failure,
          sh.background_tasks AS sh_bg
        FROM sessions s
        LEFT JOIN projects p ON p.id=s.project_id
        LEFT JOIN live_processes lp ON lp.session_id=s.id
        LEFT JOIN sleep_states ss ON ss.session_id=s.id
        LEFT JOIN session_hooks sh ON sh.session_id=s.id
        """

    static func summary(_ r: Row, now: Int64 = nowMs()) -> SessionSummary {
        let tUser: String? = r["t_user"], tGen: String? = r["t_gen"]
        let custom: String? = r["cc_custom_title"], ai: String? = r["cc_ai_title"], first: String? = r["first_prompt"]
        // Un seul nom partout : celui de Claude Code (`/rename`, `-n`, un hook, sinon le titre qu'il génère).
        // Le titre généré par l'app ne sert que si Claude Code n'en a aucun. Un renommage fait dans l'app est
        // écrit dans Claude Code (`ClaudeName`) ; `t_user` ne reste que le temps d'y arriver (session ouverte).
        let prompt = first.flatMap { $0.isEmpty ? nil : oneLine(cleanPrompt($0), max: 120) }
        let candidates: [(String?, TextOrigin)] = [(tUser, .utilisateur), (custom, .claude), (ai, .claude), (tGen, .genere), (prompt, .premierPrompt)]
        var title = "Session sans titre", origin = TextOrigin.aucun
        if let hit = candidates.first(where: { !($0.0 ?? "").isEmpty }) { title = hit.0!; origin = hit.1 }
        var names: [String] = []
        for case let (n?, _) in candidates where !n.isEmpty && n != title && !names.contains(n) { names.append(n) }
        let pid: Int64? = r["lp_pid"]
        let last: Int64? = r["last_message_at"]
        let alive: Int = r["alive_copies"] ?? 0
        let state: SessionState
        if pid != nil {
            state = (last.map { now - $0 > inactiveAfterMs } ?? false) ? .inactive : .vivante
        } else if (r["ss_slept_at"] as Int64?) != nil {
            state = .endormie
        } else if alive == 0 {
            state = .archivee
        } else {
            state = .arretee
        }
        let labels: String? = r["profile_labels"]
        return SessionSummary(
            id: r["id"], title: title, titleOrigin: origin, state: state, project: r["project_cwd"],
            startedAt: r["started_at"], lastMessageAt: last, messageCount: r["message_count"] ?? 0,
            subagentCount: r["subagent_count"] ?? 0, model: r["model_main"],
            profiles: labels.map { $0.split(separator: ",").map(String.init).sorted() } ?? [],
            pinned: (r["pinned"] as Int?) == 1, costUSD: r["cost_usd"], tokensIn: r["tokens_in"] ?? 0,
            tokensOut: r["tokens_out"] ?? 0, gitBranch: r["git_branch"], rssBytes: r["lp_rss"],
            pid: (pid).map { Int32($0) }, tty: r["lp_tty"], itermSessionID: r["lp_iterm"], itermWindow: r["lp_iwin"], itermTab: r["lp_itab"], liveStatus: r["lp_status"],
            sleptAt: r["ss_slept_at"], cwd: r["cwd"], otherNames: names.isEmpty ? nil : names,
            waitingFor: r["lp_waiting"], statusSince: r["lp_since"],
            hook: pid == nil ? nil : hookFlags(r))
    }

    /// Ce que les hooks disent d'une session vivante (non lue, bloquée par le quota, tâches de fond).
    static func hookFlags(_ r: Row) -> SessionSummary.HookFlags? {
        var h = HookState(sessionID: "")
        h.stopAt = r["sh_stop"]; h.focusedAt = r["sh_focus"]; h.promptAt = r["sh_prompt"]; h.failure = r["sh_failure"]
        h.backgroundTasks = r["sh_bg"] ?? 0
        let f = SessionSummary.HookFlags(unread: h.unread, blockedByQuota: h.blockedByQuota, backgroundWork: h.hasBackgroundWork)
        return f.unread || f.blockedByQuota || f.backgroundWork ? f : nil
    }

    public static func sessions(_ db: Database, filter f: SessionFilter = SessionFilter()) throws -> [SessionSummary] {
        var sql = summarySelect + " WHERE s.deleted_at IS NULL AND (s.last_message_at IS NOT NULL OR lp.pid IS NOT NULL)"
        var args: [DatabaseValueConvertible?] = []
        if let p = f.profile {
            sql += " AND EXISTS (SELECT 1 FROM session_copies c JOIN profiles pr ON pr.id=c.profile_id WHERE c.session_id=s.id AND (pr.label=? OR pr.config_dir=?))"
            args += [p, normalizeCwd(p)]
        }
        if let d = f.project {
            sql += " AND (p.cwd=? OR p.cwd LIKE ?)"
            args += [normalizeCwd(d), "%" + d + "%"]
        }
        if let since = f.since { sql += " AND s.last_message_at >= ?"; args.append(since) }
        if f.pinnedOnly { sql += " AND s.pinned=1" }
        sql += " GROUP BY s.id ORDER BY COALESCE(s.last_message_at, s.started_at) DESC"
        var out = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args)!).map { summary($0) }
        switch f.scope {
        case .all: break
        case .live: out = out.filter { $0.state.isLive }
        case .asleep: out = out.filter { $0.state == .endormie }
        case .archived: out = out.filter { $0.state == .arretee || $0.state == .archivee }
        }
        if let t = f.text?.lowercased(), !t.isEmpty {
            out = out.filter { $0.matches(t) }
        }
        if let l = f.limit { out = Array(out.prefix(l)) }
        return out
    }

    public static func summary(_ db: Database, id: String) throws -> SessionSummary? {
        try Row.fetchOne(db, sql: summarySelect + " WHERE s.id=? GROUP BY s.id", arguments: [id]).map { summary($0) }
    }

    public enum Resolve: Error, CustomStringConvertible {
        case notFound(String), ambiguous(String, [String])
        public var description: String {
            switch self {
            case .notFound(let s): return "session \(s) introuvable"
            case .ambiguous(let s, let ids): return "préfixe \(s) ambigu : \(ids.prefix(5).joined(separator: ", "))"
            }
        }
    }

    /// Identifiant complet ou préfixe unique.
    public static func resolveSession(_ db: Database, _ s: String) throws -> String {
        let ids = try String.fetchAll(db, sql: "SELECT id FROM sessions WHERE id LIKE ? || '%' AND deleted_at IS NULL LIMIT 6", arguments: [s.lowercased()])
        if ids.count == 1 { return ids[0] }
        if ids.isEmpty { throw Resolve.notFound(s) }
        if ids.contains(s) { return s }
        throw Resolve.ambiguous(s, ids)
    }

    public static func detail(_ db: Database, id: String) throws -> SessionDetail? {
        guard let s = try summary(db, id: id) else { return nil }
        let copies = try Row.fetchAll(db, sql: """
            SELECT c.*, pr.label, pr.config_dir FROM session_copies c JOIN profiles pr ON pr.id=c.profile_id
            WHERE c.session_id=? ORDER BY c.is_subagent, c.uuid_count DESC
            """, arguments: [id]).map {
            CopyInfo(profile: ($0["label"] as String?) ?? $0["config_dir"], configDir: $0["config_dir"], path: $0["transcript_path"],
                     state: ($0["state"] as String?) ?? "identique", size: $0["size"] ?? 0,
                     isSubagent: ($0["is_subagent"] as Int?) == 1, ccVersion: $0["cc_version"])
        }
        let subs = try Row.fetchAll(db, sql: """
            SELECT subagent_id, max(subagent_type) AS t,
              (SELECT model FROM messages m2 WHERE m2.session_id=?1 AND m2.subagent_id=m.subagent_id AND m2.model IS NOT NULL AND m2.model NOT LIKE '<%' LIMIT 1) AS model,
              sum(CASE WHEN type IN ('user','assistant') AND is_meta=0 THEN 1 ELSE 0 END) AS n, min(ts) AS a, max(ts) AS b,
              (SELECT description FROM subagent_links l WHERE l.session_id=?1 AND l.subagent_id=m.subagent_id) AS d,
              (SELECT tool_use_id FROM subagent_links l WHERE l.session_id=?1 AND l.subagent_id=m.subagent_id) AS tu
            FROM messages m WHERE session_id=?1 AND subagent_id IS NOT NULL GROUP BY subagent_id ORDER BY a
            """, arguments: [id]).map {
            SubagentInfo(id: $0["subagent_id"], type: $0["t"], model: $0["model"], messageCount: $0["n"] ?? 0, firstAt: $0["a"], lastAt: $0["b"],
                         description: $0["d"], toolUseID: $0["tu"])
        }
        let texts = try Row.fetchAll(db, sql: """
            SELECT t.*, r.model AS run_model FROM text_fields t LEFT JOIN llm_runs r ON r.id=t.generated_run_id WHERE t.session_id=?
            """, arguments: [id]).map { r -> TextFieldValue in
            let u: String? = r["user_value"], g: String? = r["generated_value"]
            return TextFieldValue(field: r["field"], value: u ?? g, origin: u != nil ? .utilisateur : (g != nil ? .genere : .aucun),
                                  generatedValue: g, generatedAt: r["generated_at"], generatedModel: r["run_model"],
                                  userValue: u, userAt: r["user_at"])
        }
        let points = try Row.fetchAll(db, sql: "SELECT * FROM open_points WHERE session_id=? ORDER BY id", arguments: [id]).map {
            OpenPoint(id: $0["id"], text: $0["text"], origin: $0["origin"], done: ($0["done"] as Int?) == 1)
        }
        let files = try Row.fetchAll(db, sql: "SELECT * FROM files_touched WHERE session_id=? ORDER BY last_at DESC LIMIT 500", arguments: [id]).map {
            FileTouched(path: $0["path"], op: $0["op"], count: $0["count"] ?? 0, lastAt: $0["last_at"])
        }
        let tools = try Int.fetchOne(db, sql: "SELECT count(*) FROM tool_calls t JOIN messages m ON m.uuid=t.message_uuid WHERE m.session_id=? AND m.subagent_id IS NULL", arguments: [id]) ?? 0
        let sleep = try Row.fetchOne(db, sql: "SELECT resume_command, note FROM sleep_states WHERE session_id=?", arguments: [id])
        var resume: String? = sleep?["resume_command"]
        if resume == nil, s.state.isResumable, let c = copies.first(where: { !$0.isSubagent && $0.state != "disparu" }) {
            resume = resumeCommand(sessionID: id, configDir: c.configDir, cwd: s.cwd ?? s.project)
        }
        return SessionDetail(summary: s, copies: copies, subagents: subs, texts: texts, openPoints: points, files: files,
                             toolCallCount: tools, resumeCommand: resume, sleepNote: sleep?["note"], children: nil,
                             tasks: try tasks(db, session: id))
    }

    /// Commande de reprise d'une session, sans charger toute sa fiche : celle de l'endormissement, sinon celle de la
    /// première copie encore présente (même règle que `detail`).
    public static func resumeCommand(_ db: Database, summary s: SessionSummary) throws -> String? {
        if let r = try String.fetchOne(db, sql: "SELECT resume_command FROM sleep_states WHERE session_id=?", arguments: [s.id]) { return r }
        guard s.state.isResumable, let dir = try String.fetchOne(db, sql: """
            SELECT pr.config_dir FROM session_copies c JOIN profiles pr ON pr.id=c.profile_id
            WHERE c.session_id=? AND c.is_subagent=0 AND c.state IS NOT 'disparu' ORDER BY c.uuid_count DESC LIMIT 1
            """, arguments: [s.id]) else { return nil }
        return resumeCommand(sessionID: s.id, configDir: dir, cwd: s.cwd ?? s.project)
    }

    /// Commande de reprise Claude Code (la source d'agent du démon produit la même).
    public static func resumeCommand(sessionID: String, configDir: String, cwd: String?) -> String {
        var cmd = ""
        if let cwd { cmd += "cd \(shellQuoted(cwd)) && " }
        return cmd + "CLAUDE_CONFIG_DIR=\(shellQuoted(configDir)) claude --resume \(shellQuoted(sessionID))"
    }

    // MARK: Recherche

    /// Transforme une saisie libre en requête FTS5 : chaque terme est cité (les « - . / » des chemins sont
    /// des caractères de mot), les phrases entre guillemets et les opérateurs AND/OR/NOT sont gardés.
    /// Un terme libre cherche les mots qui commencent par lui (« soutenan » trouve « soutenance ») : la recherche
    /// suit la frappe. Le mot exact s'écrit entre guillemets. Un terme d'un seul caractère reste exact.
    public static func ftsQuery(_ input: String) -> String {
        var out: [String] = []
        var i = input.startIndex
        while i < input.endIndex {
            let c = input[i]
            if c.isWhitespace { i = input.index(after: i); continue }
            if c == "\"" {
                let start = input.index(after: i)
                let end = input[start...].firstIndex(of: "\"") ?? input.endIndex
                let phrase = input[start..<end]
                if !phrase.isEmpty { out.append("\"" + phrase.replacingOccurrences(of: "\"", with: "") + "\"") }
                i = end < input.endIndex ? input.index(after: end) : end
                continue
            }
            var j = i
            while j < input.endIndex, !input[j].isWhitespace { j = input.index(after: j) }
            var word = String(input[i..<j])
            i = j
            if ["AND", "OR", "NOT"].contains(word) { out.append(word); continue }
            var prefix = false
            if word.hasSuffix("*") { prefix = true; word.removeLast() }
            word = word.replacingOccurrences(of: "\"", with: "")
            guard !word.isEmpty else { continue }
            if prefix || word.count > 1 {
                // Le préfixe couvre aussi le mot indexé avec son point final (`.` est un caractère de mot, spec §3).
                out.append("\"\(word)\"*")
            } else {
                out.append("\"\(word)\"")
            }
        }
        // Un opérateur en tête ou en queue rend la requête invalide.
        while let f = out.first, ["AND", "OR", "NOT"].contains(f) { out.removeFirst() }
        while let l = out.last, ["AND", "OR", "NOT"].contains(l) { out.removeLast() }
        return out.joined(separator: " ")
    }

    public struct SearchOptions: Sendable {
        public var kinds: [String]? = nil
        public var profile: String?
        public var project: String?
        public var since: Int64?
        /// Borne de fin (exclue), en millisecondes : la recherche par le modèle la tire d'une date dite dans la question.
        public var until: Int64?
        public var limit = 200
        public var includeArchived = true
        /// Correspondances d'une seule session (onglet Correspondances de la fiche).
        public var sessionID: String?
        public init() {}
    }

    /// Filtres communs aux deux recherches, sur `search_docs d` : type, date, projet, profil, session.
    static func searchFilters(_ o: SearchOptions) -> (sql: String, args: [DatabaseValueConvertible?]) {
        var sql = ""
        var args: [DatabaseValueConvertible?] = []
        if let k = o.kinds, !k.isEmpty {
            sql += " AND d.kind IN (\(k.map { _ in "?" }.joined(separator: ",")))"
            args += k
        }
        if let since = o.since { sql += " AND d.ts >= ?"; args.append(since) }
        if let until = o.until { sql += " AND d.ts < ?"; args.append(until) }
        if let p = o.project {
            sql += " AND d.session_id IN (SELECT id FROM sessions WHERE project_id IN (SELECT id FROM projects WHERE cwd=? OR cwd LIKE ?))"
            args += [normalizeCwd(p), "%" + p + "%"]
        }
        if let p = o.profile {
            sql += " AND EXISTS (SELECT 1 FROM session_copies c JOIN profiles pr ON pr.id=c.profile_id WHERE c.session_id=d.session_id AND (pr.label=? OR pr.config_dir=?))"
            args += [p, normalizeCwd(p)]
        }
        if let id = o.sessionID { sql += " AND d.session_id = ?"; args.append(id) }
        return (sql, args)
    }

    /// Recherche plein texte regroupée par session, sans plafond de correspondances : combien de messages trouvés,
    /// et le meilleur, avec un extrait. Sert la liste des sessions, qui compte toutes les sessions trouvées (la
    /// recherche par messages s'arrête aux 200 premiers). Les sessions supprimées sont écartées ; l'état (archivée)
    /// est laissé à l'appelant, qui l'a déjà.
    ///
    /// L'extrait est fait ici depuis le texte indexé (`SearchTerms.snippet`) : `snippet()` de FTS5 coûtait près
    /// d'une seconde pour 241 sessions sur un préfixe courant, contre 40 ms pour tout le reste de la requête.
    public static func searchSessions(_ db: Database, query: String, options o: SearchOptions = SearchOptions()) throws -> SessionMatches {
        let q = ftsQuery(query)
        let t0 = DispatchTime.now()
        guard !q.isEmpty else { return SessionMatches(query: query, elapsedMs: 0, total: 0, matches: []) }
        let f = searchFilters(o)
        // `rank` se lit dans la sous-requête, au contact de la table FTS ; un agrégat ne peut pas l'appeler lui-même.
        // Avec `min()`, SQLite prend les autres colonnes dans la ligne du minimum : le meilleur message de la session.
        let sql = """
            SELECT sid, count(*) AS n, min(r) AS best, rid, uuid, kind, ts FROM (
              SELECT d.session_id AS sid, d.rowid AS rid, d.message_uuid AS uuid, d.kind AS kind, d.ts AS ts, search_fts.rank AS r
              FROM search_fts JOIN search_docs d ON d.rowid=search_fts.rowid
              WHERE search_fts MATCH ?\(f.sql)
                AND d.session_id IN (SELECT id FROM sessions WHERE deleted_at IS NULL))
            GROUP BY sid ORDER BY best
            """
        let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments([q] + f.args)!)
        var bodies: [Int64: String] = [:]
        let ids: [Int64] = rows.map { $0["rid"] }
        for chunk in stride(from: 0, to: ids.count, by: 500).map({ Array(ids[$0..<min($0 + 500, ids.count)]) }) {
            let marks = chunk.map { _ in "?" }.joined(separator: ",")
            for r in try Row.fetchAll(db, sql: "SELECT rowid, body FROM search_docs WHERE rowid IN (\(marks))", arguments: StatementArguments(chunk)) {
                bodies[r["rowid"]] = r["body"] ?? ""
            }
        }
        let terms = SearchTerms.parse(query)
        var total = 0
        let matches = rows.map { r -> SessionMatch in
            let n: Int = r["n"]
            total += n
            let rid: Int64 = r["rid"]
            return SessionMatch(sessionID: r["sid"], count: n, rank: r["best"] ?? 0, messageUUID: r["uuid"], kind: r["kind"] ?? "",
                                ts: r["ts"], snippet: SearchTerms.snippet(bodies[rid] ?? "", terms: terms))
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
        return SessionMatches(query: query, elapsedMs: ms, total: total, matches: matches)
    }

    public static func search(_ db: Database, query: String, options o: SearchOptions = SearchOptions()) throws -> SearchResult {
        let q = ftsQuery(query)
        let t0 = DispatchTime.now()
        guard !q.isEmpty else { return SearchResult(query: query, elapsedMs: 0, total: 0, groups: []) }
        var sql = """
            SELECT d.rowid, d.session_id, d.message_uuid, d.kind, d.ts,
                   snippet(search_fts, 0, '[', ']', '…', 14) AS snip
            FROM search_fts JOIN search_docs d ON d.rowid=search_fts.rowid
            JOIN sessions s ON s.id=d.session_id
            WHERE search_fts MATCH ? AND s.deleted_at IS NULL
            """
        let f = searchFilters(o)
        sql += f.sql
        var args: [DatabaseValueConvertible?] = [q] + f.args
        let countSQL = "SELECT count(*) FROM (" + sql + ")"
        sql += " ORDER BY rank LIMIT ?"
        let total = try Int.fetchOne(db, sql: countSQL, arguments: StatementArguments(args)!) ?? 0
        args.append(o.limit)
        let hits = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args)!).map {
            SearchHit(id: $0["rowid"], sessionID: $0["session_id"], messageUUID: $0["message_uuid"], kind: $0["kind"],
                      ts: $0["ts"], snippet: oneLine($0["snip"] ?? "", max: 400))
        }
        var order: [String] = []
        var bySession: [String: [SearchHit]] = [:]
        for h in hits {
            if bySession[h.sessionID] == nil { order.append(h.sessionID) }
            bySession[h.sessionID, default: []].append(h)
        }
        var groups: [SearchGroup] = []
        for sid in order {
            guard let s = try summary(db, id: sid) else { continue }
            if !o.includeArchived && s.state == .archivee { continue }
            groups.append(SearchGroup(session: s, hits: bySession[sid] ?? []))
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
        return SearchResult(query: query, elapsedMs: ms, total: total, groups: groups)
    }

    // MARK: Transcript

    public struct TranscriptItem: Codable, Sendable, Identifiable, Hashable {
        public var id: String { uuid }
        public var uuid: String
        public var type: String
        public var role: String?
        public var ts: Int64?
        public var model: String?
        public var text: String?
        public var isMeta: Bool
        public var toolResultLen: Int
        public var toolError: Bool
        public var tools: [ToolCallInfo]
        public var byteOffset: Int64?
        public var transcriptPath: String?
        public var subagentID: String?
    }

    public struct ToolCallInfo: Codable, Sendable, Hashable {
        public var toolUseID: String?
        public var tool: String
        public var summary: String
    }

    /// Messages d'une session (ou d'un sous-agent), dans l'ordre, par pages.
    public static func transcript(_ db: Database, sessionID: String, subagentID: String? = nil,
                                  offset: Int = 0, limit: Int = 400) throws -> [TranscriptItem] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT m.*, c.transcript_path FROM messages m LEFT JOIN session_copies c ON c.id=m.copy_id
            WHERE m.session_id=? AND \(subagentID == nil ? "m.subagent_id IS NULL" : "m.subagent_id=?")
            ORDER BY m.ts, m.byte_offset LIMIT ? OFFSET ?
            """, arguments: subagentID == nil ? [sessionID, limit, offset] : [sessionID, subagentID, limit, offset])
        let uuids = rows.map { $0["uuid"] as String }
        var tools: [String: [ToolCallInfo]] = [:]
        if !uuids.isEmpty {
            let marks = uuids.map { _ in "?" }.joined(separator: ",")
            for r in try Row.fetchAll(db, sql: "SELECT * FROM tool_calls WHERE message_uuid IN (\(marks)) ORDER BY id",
                                      arguments: StatementArguments(uuids)) {
                tools[r["message_uuid"], default: []].append(ToolCallInfo(toolUseID: r["tool_use_id"], tool: r["tool"], summary: r["summary"] ?? ""))
            }
        }
        return rows.map { r in
            TranscriptItem(uuid: r["uuid"], type: r["type"], role: r["role"], ts: r["ts"], model: r["model"], text: r["text"],
                           isMeta: (r["is_meta"] as Int?) == 1, toolResultLen: r["tool_result_len"] ?? 0,
                           toolError: (r["tool_error"] as Int?) == 1, tools: tools[r["uuid"]] ?? [],
                           byteOffset: r["byte_offset"], transcriptPath: r["transcript_path"], subagentID: r["subagent_id"])
        }
    }

    public static func profiles(_ db: Database) throws -> [ProfileRow] { try ProfileRow.fetchAll(db) }

    /// Sous-agents de toutes les sessions, groupés par session mère (index partiel `messages_subagent`).
    public static func subagentsBySession(_ db: Database) throws -> [String: [SubagentInfo]] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT session_id, subagent_id, max(subagent_type) AS t, max(model) AS model, count(*) AS n, min(ts) AS a, max(ts) AS b
            FROM messages INDEXED BY messages_subagent WHERE subagent_id IS NOT NULL GROUP BY session_id, subagent_id ORDER BY a
            """)
        var links: [String: (String?, String?)] = [:]
        for r in try Row.fetchAll(db, sql: "SELECT session_id, subagent_id, description, tool_use_id FROM subagent_links") {
            links["\(r["session_id"] as String)/\(r["subagent_id"] as String)"] = (r["description"], r["tool_use_id"])
        }
        var out: [String: [SubagentInfo]] = [:]
        for r in rows {
            let model: String? = r["model"]
            let sid: String = r["session_id"], aid: String = r["subagent_id"]
            let l = links["\(sid)/\(aid)"]
            out[sid, default: []].append(SubagentInfo(id: aid, type: r["t"],
                model: (model?.hasPrefix("<") ?? false) ? nil : model, messageCount: r["n"] ?? 0, firstAt: r["a"], lastAt: r["b"],
                description: l?.0 ?? nil, toolUseID: l?.1 ?? nil))
        }
        return out
    }

    /// Filtres de rôle de la visionneuse (document UX §4.3).
    public enum RoleFilter: String, CaseIterable, Sendable {
        case all, user, agent, tools, errors
        var predicate: String {
            switch self {
            case .all: return "1"
            case .user: return "m.role='user' AND m.tool_result_len=0 AND COALESCE(m.text,'')<>''"
            case .agent: return "m.role='assistant' AND COALESCE(m.text,'')<>''"
            case .tools: return "(m.tool_result_len>0 OR EXISTS (SELECT 1 FROM tool_calls t WHERE t.message_uuid=m.uuid))"
            case .errors: return "m.tool_error=1"
            }
        }
    }

    /// Comptes par rôle pour les puces du transcript.
    public struct RoleCounts: Codable, Sendable, Equatable {
        public var all = 0, user = 0, agent = 0, tools = 0, errors = 0, meta = 0
        public init() {}
        public subscript(_ f: RoleFilter) -> Int {
            switch f { case .all: return all; case .user: return user; case .agent: return agent; case .tools: return tools; case .errors: return errors }
        }
    }

    public static func roleCounts(_ db: Database, sessionID: String) throws -> RoleCounts {
        var c = RoleCounts()
        let base = "FROM messages m WHERE m.session_id=? AND m.subagent_id IS NULL AND m.type IN ('user','assistant')"
        func n(_ p: String) throws -> Int { try Int.fetchOne(db, sql: "SELECT count(*) \(base) AND \(p)", arguments: [sessionID]) ?? 0 }
        c.all = try n("m.is_meta=0"); c.meta = try n("m.is_meta=1")
        c.user = try n("m.is_meta=0 AND " + RoleFilter.user.predicate)
        c.agent = try n(RoleFilter.agent.predicate)
        c.tools = try n(RoleFilter.tools.predicate)
        c.errors = try n(RoleFilter.errors.predicate)
        return c
    }

    /// Page de transcript filtrée par rôle ; les messages injectés par le harnais restent masqués sauf `showMeta`.
    public static func transcriptPage(_ db: Database, sessionID: String, filter: RoleFilter, showMeta: Bool,
                                      offset: Int, limit: Int) throws -> [TranscriptItem] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT m.*, c.transcript_path FROM messages m LEFT JOIN session_copies c ON c.id=m.copy_id
            WHERE m.session_id=? AND m.subagent_id IS NULL AND m.type IN ('user','assistant')
              AND \(showMeta ? "1" : "m.is_meta=0") AND \(filter.predicate)
            ORDER BY m.ts, m.byte_offset LIMIT ? OFFSET ?
            """, arguments: [sessionID, limit, offset])
        return try items(db, rows)
    }

    /// Rang d'un message dans la liste filtrée « Tout » (pour ouvrir la page qui le contient).
    public static func pageOffset(_ db: Database, sessionID: String, uuid: String, showMeta: Bool) throws -> Int? {
        guard let r = try Row.fetchOne(db, sql: "SELECT ts, byte_offset FROM messages WHERE uuid=? AND session_id=?", arguments: [uuid, sessionID]) else { return nil }
        return try Int.fetchOne(db, sql: """
            SELECT count(*) FROM messages m WHERE m.session_id=? AND m.subagent_id IS NULL AND m.type IN ('user','assistant')
              AND \(showMeta ? "1" : "m.is_meta=0") AND (m.ts < ? OR (m.ts = ? AND m.byte_offset < ?))
            """, arguments: [sessionID, r["ts"] as Int64?, r["ts"] as Int64?, r["byte_offset"] as Int64?])
    }

    static func items(_ db: Database, _ rows: [Row]) throws -> [TranscriptItem] {
        let uuids = rows.map { $0["uuid"] as String }
        var tools: [String: [ToolCallInfo]] = [:]
        if !uuids.isEmpty {
            let marks = uuids.map { _ in "?" }.joined(separator: ",")
            for r in try Row.fetchAll(db, sql: "SELECT * FROM tool_calls WHERE message_uuid IN (\(marks)) ORDER BY id",
                                      arguments: StatementArguments(uuids)) {
                tools[r["message_uuid"], default: []].append(ToolCallInfo(toolUseID: r["tool_use_id"], tool: r["tool"], summary: r["summary"] ?? ""))
            }
        }
        return rows.map { r in
            TranscriptItem(uuid: r["uuid"], type: r["type"], role: r["role"], ts: r["ts"], model: r["model"], text: r["text"],
                           isMeta: (r["is_meta"] as Int?) == 1, toolResultLen: r["tool_result_len"] ?? 0,
                           toolError: (r["tool_error"] as Int?) == 1, tools: tools[r["uuid"]] ?? [],
                           byteOffset: r["byte_offset"], transcriptPath: r["transcript_path"], subagentID: r["subagent_id"])
        }
    }

    /// Ligne brute du transcript à un décalage donné (sorties d'outils, jamais stockées dans la base).
    public static func rawLine(path: String, offset: Int64) -> Data? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        do { try h.seek(toOffset: UInt64(offset)) } catch { return nil }
        var out = Data()
        while true {
            guard let chunk = try? h.read(upToCount: 65536), !chunk.isEmpty else { break }
            if let nl = chunk.firstIndex(of: 0x0A) { out.append(chunk[chunk.startIndex..<nl]); break }
            out.append(chunk)
            if out.count > 32_000_000 { break }
        }
        return out
    }

    /// Texte des sorties d'outils d'une ligne `tool_result`, et indicateur d'erreur.
    public static func toolOutputs(path: String, offset: Int64) -> [(toolUseID: String?, text: String, isError: Bool)] {
        guard let d = rawLine(path: path, offset: offset),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let msg = o["message"] as? [String: Any], let content = msg["content"] as? [[String: Any]] else { return [] }
        var out: [(String?, String, Bool)] = []
        for b in content where (b["type"] as? String) == "tool_result" {
            var text = ""
            if let s = b["content"] as? String { text = s }
            else if let parts = b["content"] as? [[String: Any]] {
                text = parts.compactMap { p in (p["type"] as? String) == "text" ? p["text"] as? String : ((p["type"] as? String).map { "[\($0)]" }) }.joined(separator: "\n")
            }
            out.append((b["tool_use_id"] as? String, text, (b["is_error"] as? Bool) ?? false))
        }
        return out
    }
}

/// Rend lisible un premier prompt : une commande slash brute (`<command-name>/goal</command-name>
/// <command-args>…</command-args>`) devient « /goal … ».
public func cleanPrompt(_ s: String) -> String {
    func tag(_ name: String) -> String? {
        guard let a = s.range(of: "<\(name)>"), let b = s.range(of: "</\(name)>", range: a.upperBound..<s.endIndex) else { return nil }
        return String(s[a.upperBound..<b.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let cmd = tag("command-name") {
        let args = tag("command-args") ?? ""
        return args.isEmpty ? cmd : "\(cmd) \(args)"
    }
    return s
}

public func oneLine(_ s: String, max: Int) -> String {
    var t = s.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
    while t.contains("  ") { t = t.replacingOccurrences(of: "  ", with: " ") }
    t = t.trimmingCharacters(in: .whitespaces)
    if t.count > max { t = String(t.prefix(max - 1)) + "…" }
    return t
}

/// Texte pris au pied de la lettre dans un motif LIKE (`ESCAPE '\\'`) : « % » et « _ » n'y sont plus des jokers.
public func likeLiteral(_ s: String) -> String {
    s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
}

/// Cite une valeur pour un shell. Le résultat ne contient que de l'imprimable : ces commandes sont aussi tapées dans
/// un terminal (`write text`, `do script`), où l'éditeur de ligne obéit à ^U, ^C ou Entrée avant toute analyse des
/// apostrophes. Une valeur qui porte un caractère de contrôle passe donc en `$'…'`, octets en `\xNN`.
public func shellQuoted(_ s: String) -> String {
    let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:@%+=")
    if !s.isEmpty, s.unicodeScalars.allSatisfy({ safe.contains($0) }) { return s }
    func isControl(_ u: Unicode.Scalar) -> Bool { u.value < 0x20 || (0x7F...0x9F).contains(u.value) || u.value == 0x2028 || u.value == 0x2029 }
    guard s.unicodeScalars.contains(where: isControl) else {
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
    var out = "$'"
    for u in s.unicodeScalars {
        if isControl(u) {
            for b in String(u).utf8 { out += String(format: "\\x%02x", b) }
        } else if u == "\\" || u == "'" {
            out += "\\" + String(u)
        } else {
            out.unicodeScalars.append(u)
        }
    }
    return out + "'"
}
