import Foundation
import GRDB

/// « Demander à cette session… » : une question posée à une session, ouverte, endormie ou ancienne, sans la
/// réveiller ni la modifier. La question part dans une copie (`--fork-session`) : le transcript d'origine reste
/// intact. Les questions suivantes reprennent la même copie tant que son cache vit (1 h) : elle se souvient des
/// échanges et relit son contexte depuis le cache, pour environ un centime au lieu de 0,30 $ (mesuré le 23/11 sur
/// 42 k jetons ; sans copie, `--no-session-persistence` réécrivait tout le contexte en cache à chaque question).
/// Les copies sont enregistrées dans `ask_forks` avant d'être créées, pour que l'ingesteur les ignore, et mises à
/// la corbeille une fois le cache expiré.
public enum SessionAsk {
    public static let budgetRange = 0.1...20.0
    /// Plafond par question passé à `--max-budget-usd`.
    public static let defaultMaxUSD = 2.0
    /// Une copie resservie au-delà relirait un cache expiré : on en fait une neuve.
    public static let forkReuseMs: Int64 = 55 * 60_000
    /// Une copie inutilisée depuis plus longtemps part à la corbeille.
    public static let forkKeepMs: Int64 = 65 * 60_000

    /// Texte envoyé à une copie neuve ; une copie déjà interrogée reçoit la question seule.
    public static func prompt(question: String, firstInFork: Bool) -> String {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard firstInFork else { return q }
        return "Question posée depuis Agent Companion, hors de ton onglet : tu n'as aucun outil, réponds depuis ce que tu sais de cette session. Ni la question ni ta réponse ne sont ajoutées à la session.\n\n\(q)"
    }

    /// Arguments de `claude`. Copie neuve : `--fork-session --session-id <copie> --resume <origine>` ; sinon
    /// `--resume <copie>`. `--tools` prend plusieurs valeurs : il précède `--resume` pour ne pas avaler la question.
    /// « -- » avant la question : une question qui commence par un tiret n'est pas lue comme une option.
    public static func arguments(sessionID: String, forkID: String, newFork: Bool, prompt: String, model: String?, maxUSD: Double) -> [String] {
        ["-p", "--safe-mode", "--strict-mcp-config", "--output-format", "json",
         "--max-budget-usd", String(format: "%.2f", maxUSD), "--tools", ""]
            + (model.map { ["--model", $0] } ?? [])
            + (newFork ? ["--fork-session", "--session-id", forkID, "--resume", sessionID] : ["--resume", forkID])
            + ["--", prompt]
    }

    /// Copie à interroger : la plus récente si elle a servi il y a moins de `forkReuseMs`, sinon une neuve,
    /// enregistrée tout de suite. Rend (copie, neuve ?).
    /// `scope` : nil pour les questions de ce Mac, `salle:<invitation>` pour une salle de collègue ; une copie ne
    /// sert qu'à son périmètre.
    public static func fork(_ db: Database, sessionID: String, configDir: String, scope: String? = nil, now: Int64 = nowMs()) throws -> (id: String, new: Bool) {
        if let id = try String.fetchOne(db, sql: """
            SELECT fork_id FROM ask_forks WHERE session_id=? AND config_dir=? AND scope IS ? AND last_used_at > ?
            ORDER BY last_used_at DESC LIMIT 1
            """, arguments: [sessionID, configDir, scope, now - forkReuseMs]) {
            try db.execute(sql: "UPDATE ask_forks SET last_used_at=? WHERE fork_id=?", arguments: [now, id])
            return (id, false)
        }
        let id = UUID().uuidString.lowercased()
        try db.execute(sql: "INSERT INTO ask_forks(fork_id, session_id, config_dir, created_at, last_used_at, scope) VALUES(?, ?, ?, ?, ?, ?)",
                       arguments: [id, sessionID, configDir, now, now, scope])
        return (id, true)
    }

    /// Copies dont le cache a expiré et pas encore nettoyées (une copie nettoyée garde sa ligne, à 0) : (copie, dossier).
    public static func expiredForks(_ db: Database, now: Int64 = nowMs()) throws -> [(id: String, configDir: String)] {
        try Row.fetchAll(db, sql: "SELECT fork_id, config_dir FROM ask_forks WHERE last_used_at > 0 AND last_used_at < ?", arguments: [now - forkKeepMs])
            .map { ($0["fork_id"], $0["config_dir"]) }
    }

    /// Fichiers d'une copie : son transcript et son dossier (résultats d'outils), dans n'importe quel projet.
    public static func forkFiles(id: String, configDir: String) -> [String] {
        let projects = (configDir as NSString).appendingPathComponent("projects")
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: projects)) ?? []).flatMap { dir -> [String] in
            let base = ((projects as NSString).appendingPathComponent(dir) as NSString).appendingPathComponent(id)
            return [base + ".jsonl", base].filter { fm.fileExists(atPath: $0) }
        }
    }

    /// Jetons de l'appel lui-même. `total_cost_usd` ne convient pas : à la reprise, la CLI y ajoute le coût
    /// déjà cumulé par la session d'origine (vu le 23/11 : 1,18 $ annoncés pour une question à 0,33 $).
    public struct Usage: Codable, Sendable, Equatable {
        public var input: Int64 = 0, output: Int64 = 0, cacheWrite5m: Int64 = 0, cacheWrite1h: Int64 = 0, cacheRead: Int64 = 0
        public var context: Int64 { input + cacheWrite5m + cacheWrite1h + cacheRead }
        public init() {}
    }

    public struct Answer: Sendable, Equatable {
        public var text: String
        public var isError: Bool
        public var usage: Usage
        public var model: String?
    }

    public static func parse(_ data: Data) -> Answer? {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var u = Usage()
        if let raw = o["usage"] as? [String: Any] {
            func n(_ k: String, _ d: [String: Any]? = nil) -> Int64 { ((d ?? raw)[k] as? NSNumber)?.int64Value ?? 0 }
            u.input = n("input_tokens"); u.output = n("output_tokens"); u.cacheRead = n("cache_read_input_tokens")
            if let c = raw["cache_creation"] as? [String: Any] {
                u.cacheWrite5m = n("ephemeral_5m_input_tokens", c); u.cacheWrite1h = n("ephemeral_1h_input_tokens", c)
            } else {
                u.cacheWrite5m = n("cache_creation_input_tokens")
            }
        }
        // Le modèle de la réponse : la clé de modelUsage qui porte les jetons de l'appel (suffixe « [1m] » ôté).
        let models = (o["modelUsage"] as? [String: [String: Any]]) ?? [:]
        let model = models.first { (($0.value["cacheCreationInputTokens"] as? NSNumber)?.int64Value ?? -1) == u.cacheWrite5m + u.cacheWrite1h }?.key
            ?? models.keys.sorted().first
        let text = ((o["result"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let isError = (o["is_error"] as? Bool) == true || text.isEmpty
        return Answer(text: isError && text.isEmpty ? ((o["subtype"] as? String) ?? "réponse vide") : text, isError: isError,
                      usage: u, model: model.map { $0.replacingOccurrences(of: "[1m]", with: "") })
    }

    /// Taille du contexte de la session : jetons d'entrée de sa dernière réponse, et son modèle.
    public static func context(_ db: Database, sessionID: String) throws -> (tokens: Int64, model: String?) {
        let row = try Row.fetchOne(db, sql: """
            SELECT tokens_in, model FROM messages
            WHERE session_id=? AND role='assistant' AND subagent_id IS NULL AND tokens_in > 0
            ORDER BY ts DESC LIMIT 1
            """, arguments: [sessionID])
        let main: String? = try String.fetchOne(db, sql: "SELECT model_main FROM sessions WHERE id=?", arguments: [sessionID])
        return (row?["tokens_in"] ?? 0, (row?["model"] as String?) ?? main)
    }

    /// Enregistre la question comme une tâche de l'app (Quotas › Tâches de l'app) et range la réponse dans
    /// les analyses de la session (sa fiche).
    @discardableResult
    public static func record(_ db: Database, sessionID: String, question: String, answer: Answer?, failure: String?,
                              costUSD: Double?, startedAt: Int64, finishedAt: Int64) throws -> Int64 {
        try db.execute(sql: """
            INSERT INTO llm_runs(task_type, session_id, provider, model, tokens_in, tokens_out, cost_usd, duration_ms,
                                 status, failure_reason, trigger, started_at, finished_at)
            VALUES('question', ?, 'claude-p', ?, ?, ?, ?, ?, ?, ?, 'manuel', ?, ?)
            """, arguments: [sessionID, answer?.model, answer?.usage.context, answer?.usage.output, costUSD,
                             finishedAt - startedAt, failure == nil ? "ok" : "echec", failure, startedAt, finishedAt])
        let run = db.lastInsertedRowID
        guard failure == nil, let answer else { return run }
        let scope = String(decoding: try JSONEncoder().encode([sessionID]), as: UTF8.self)
        let data = String(decoding: try JSONSerialization.data(withJSONObject: ["question": question]), as: UTF8.self)
        try db.execute(sql: "INSERT INTO analysis_results(run_id, kind, scope, body_markdown, data, created_at) VALUES(?, 'question', ?, ?, ?, ?)",
                       arguments: [run, scope, answer.text, data, finishedAt])
        return run
    }

    /// Question qui fait rédiger à une session un brouillon de réponse à un fil du bus d'équipe. Rien ne part :
    /// le brouillon va dans la zone de réponse de la vue Fils, et l'utilisateur l'envoie lui-même.
    public static func busDraftQuestion(thread: [(sender: String, text: String)], me: String, remote: String) -> String {
        // Type explicite : sans lui, GRDB (importé ici) fait de la fermeture une expression SQL interpolée.
        let recent = thread.suffix(8).map { m -> String in
            let t = m.text.count > 3000 ? String(m.text.prefix(3000)) + "…" : m.text
            return "[\(m.sender)] \(t)"
        }.joined(separator: "\n\n")
        return """
        \(remote) m'écrit par le bus d'équipe (moi : \(me)). Voici le fil, du plus ancien au plus récent :

        \(recent)

        Rédige la réponse que je lui enverrai, depuis ce que tu sais de cette session. Écris uniquement le texte du message, sans préambule ni signature, en quelques paragraphes au plus. N'y mets aucun secret (jeton, mot de passe, clé). Si tu ne sais pas répondre, dis-le en une phrase et propose ce qu'il faudrait vérifier.
        """
    }
}
