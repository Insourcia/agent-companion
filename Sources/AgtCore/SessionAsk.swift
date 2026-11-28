import Foundation
import GRDB

/// "Demander à cette session…" (ask this session): a question asked to a session, open, asleep or old, without
/// waking or modifying it. The question goes to a copy (`--fork-session`): the original transcript stays
/// intact. Follow-up questions reuse the same copy while its cache is alive (1 h): it remembers the
/// exchanges and rereads its context from the cache, for about one cent instead of $0.30 (measured on 11/23 on
/// 42k tokens; without a copy, `--no-session-persistence` rewrote the whole context to the cache on every question).
/// Copies are recorded in `ask_forks` before being created, so the ingester ignores them, and moved to
/// the trash once the cache has expired.
public enum SessionAsk {
    public static let budgetRange = 0.1...20.0
    /// Per-question cap passed to `--max-budget-usd`.
    public static let defaultMaxUSD = 2.0
    /// A copy reused after this would reread an expired cache: a new one is made.
    public static let forkReuseMs: Int64 = 55 * 60_000
    /// A copy unused for longer than this goes to the trash.
    public static let forkKeepMs: Int64 = 65 * 60_000

    /// Text sent to a new copy; a copy already questioned receives the question alone.
    public static func prompt(question: String, firstInFork: Bool) -> String {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard firstInFork else { return q }
        return "Question posée depuis Agent Companion, hors de ton onglet : tu n'as aucun outil, réponds depuis ce que tu sais de cette session. Ni la question ni ta réponse ne sont ajoutées à la session.\n\n\(q)"
    }

    /// `claude` arguments. New copy: `--fork-session --session-id <copy> --resume <origin>`; otherwise
    /// `--resume <copy>`. `--tools` takes several values: it comes before `--resume` so it does not swallow the question.
    /// "--" before the question: a question starting with a dash is not read as an option.
    public static func arguments(sessionID: String, forkID: String, newFork: Bool, prompt: String, model: String?, maxUSD: Double) -> [String] {
        ["-p", "--safe-mode", "--strict-mcp-config", "--output-format", "json",
         "--max-budget-usd", String(format: "%.2f", maxUSD), "--tools", ""]
            + (model.map { ["--model", $0] } ?? [])
            + (newFork ? ["--fork-session", "--session-id", forkID, "--resume", sessionID] : ["--resume", forkID])
            + ["--", prompt]
    }

    /// Copy to question: the most recent one if it was used less than `forkReuseMs` ago, otherwise a new one,
    /// recorded right away. Returns (copy, new?).
    /// `scope`: nil for questions from this Mac, `salle:<invitation>` for a colleague's room; a copy only
    /// serves its own scope.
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

    /// Copies whose cache has expired and not cleaned up yet (a cleaned-up copy keeps its row, at 0): (copy, folder).
    public static func expiredForks(_ db: Database, now: Int64 = nowMs()) throws -> [(id: String, configDir: String)] {
        try Row.fetchAll(db, sql: "SELECT fork_id, config_dir FROM ask_forks WHERE last_used_at > 0 AND last_used_at < ?", arguments: [now - forkKeepMs])
            .map { ($0["fork_id"], $0["config_dir"]) }
    }

    /// Files of a copy: its transcript and its folder (tool results), in any project.
    public static func forkFiles(id: String, configDir: String) -> [String] {
        let projects = (configDir as NSString).appendingPathComponent("projects")
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: projects)) ?? []).flatMap { dir -> [String] in
            let base = ((projects as NSString).appendingPathComponent(dir) as NSString).appendingPathComponent(id)
            return [base + ".jsonl", base].filter { fm.fileExists(atPath: $0) }
        }
    }

    /// Tokens of the call itself. `total_cost_usd` will not do: on resume, the CLI adds to it the cost
    /// already accumulated by the original session (seen on 11/23: $1.18 reported for a $0.33 question).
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
        // The response's model: the modelUsage key that carries the call's tokens ("[1m]" suffix stripped).
        let models = (o["modelUsage"] as? [String: [String: Any]]) ?? [:]
        let model = models.first { (($0.value["cacheCreationInputTokens"] as? NSNumber)?.int64Value ?? -1) == u.cacheWrite5m + u.cacheWrite1h }?.key
            ?? models.keys.sorted().first
        let text = ((o["result"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let isError = (o["is_error"] as? Bool) == true || text.isEmpty
        return Answer(text: isError && text.isEmpty ? ((o["subtype"] as? String) ?? L("empty response")) : text, isError: isError,
                      usage: u, model: model.map { $0.replacingOccurrences(of: "[1m]", with: "") })
    }

    /// Size of the session's context: input tokens of its last response, and its model.
    public static func context(_ db: Database, sessionID: String) throws -> (tokens: Int64, model: String?) {
        let row = try Row.fetchOne(db, sql: """
            SELECT tokens_in, model FROM messages
            WHERE session_id=? AND role='assistant' AND subagent_id IS NULL AND tokens_in > 0
            ORDER BY ts DESC LIMIT 1
            """, arguments: [sessionID])
        let main: String? = try String.fetchOne(db, sql: "SELECT model_main FROM sessions WHERE id=?", arguments: [sessionID])
        return (row?["tokens_in"] ?? 0, (row?["model"] as String?) ?? main)
    }

    /// Records the question as an app task (Quotas › App tasks) and stores the answer in
    /// the session's analyses (its detail page).
    @discardableResult
    public static func record(_ db: Database, sessionID: String, question: String, answer: Answer?, failure: String?,
                              costUSD: Double?, startedAt: Int64, finishedAt: Int64) throws -> Int64 {
        try db.execute(sql: """
            INSERT INTO llm_runs(task_type, session_id, provider, model, tokens_in, tokens_out, cost_usd, duration_ms,
                                 status, failure_reason, trigger, started_at, finished_at)
            VALUES('question', ?, 'claude-p', ?, ?, ?, ?, ?, ?, ?, 'manual', ?, ?)
            """, arguments: [sessionID, answer?.model, answer?.usage.context, answer?.usage.output, costUSD,
                             finishedAt - startedAt, failure == nil ? "ok" : "failed", failure, startedAt, finishedAt])
        let run = db.lastInsertedRowID
        guard failure == nil, let answer else { return run }
        let scope = String(decoding: try JSONEncoder().encode([sessionID]), as: UTF8.self)
        let data = String(decoding: try JSONSerialization.data(withJSONObject: ["question": question]), as: UTF8.self)
        try db.execute(sql: "INSERT INTO analysis_results(run_id, kind, scope, body_markdown, data, created_at) VALUES(?, 'question', ?, ?, ?, ?)",
                       arguments: [run, scope, answer.text, data, finishedAt])
        return run
    }

    /// Question that has a session draft a reply to a team bus thread. Nothing is sent:
    /// the draft goes into the reply box of the Threads view, and the user sends it themselves.
    public static func busDraftQuestion(thread: [(sender: String, text: String)], me: String, remote: String) -> String {
        // Explicit type: without it, GRDB (imported here) turns the closure into an interpolated SQL expression.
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
