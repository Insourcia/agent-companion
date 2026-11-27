import AgtCore
import AgtQuota
import Foundation
import GRDB

/// « Demander à cette session… » (`sessions.ask`) : voir `SessionAsk`.
extension Services {
    nonisolated(unsafe) static var askSweep: DispatchSourceTimer?

    static func cost(_ u: SessionAsk.Usage, model: String?) -> Double? {
        guard let model, let p = ApiPricing.price(model, promptTokens: u.context) else { return nil }
        return ApiPricing.cost(p, input: u.input, output: u.output, cacheWrite5m: u.cacheWrite5m, cacheWrite1h: u.cacheWrite1h, cacheRead: u.cacheRead)
    }

    /// Met à la corbeille les copies dont le cache a expiré (à chaque question et toutes les 10 minutes).
    static func sweepAskForks(_ d: Daemon) {
        // Lignes vides qu'un relevé aurait créées pour une copie pendant qu'elle tournait.
        _ = try? d.db.write {
            try $0.execute(sql: "DELETE FROM sessions WHERE message_count=0 AND id IN (SELECT fork_id FROM ask_forks)")
        }
        guard let old = try? d.db.read({ try SessionAsk.expiredForks($0) }), !old.isEmpty else { return }
        for f in old {
            for path in SessionAsk.forkFiles(id: f.id, configDir: f.configDir) {
                try? FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
            }
            // La ligne reste : l'ingesteur doit continuer d'ignorer la copie si elle revenait de la corbeille.
            _ = try? d.db.write { try $0.execute(sql: "UPDATE ask_forks SET last_used_at=0 WHERE fork_id=?", arguments: [f.id]) }
        }
        AgtLog.shared.info("questions : \(old.count) copie(s) expirée(s) mise(s) à la corbeille")
    }

    /// Coût au plus d'une première question : tout le contexte écrit en cache (1 h), plus une réponse courte.
    static func estimateUSD(_ d: Daemon, id: String) -> Double? {
        guard let (tokens, model) = try? d.db.read({ try SessionAsk.context($0, sessionID: id) }) else { return nil }
        var u = SessionAsk.Usage()
        u.cacheWrite1h = tokens; u.output = 1_000
        return cost(u, model: model)
    }

    static func registerAskMethods(_ d: Daemon) {
        let s = d.server
        let sweep = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        sweep.schedule(deadline: .now() + 60, repeating: 600)
        sweep.setEventHandler { sweepAskForks(d) }
        sweep.resume()
        askSweep = sweep

        /// Coût au plus d'une première question : tout le contexte écrit en cache (1 h, ce que fait la CLI),
        /// plus une réponse courte. Les suivantes, dans l'heure, relisent ce cache pour bien moins.
        s.register("sessions.ask.estimate") { p in
            let id = try d.resolveSession(p?["id"]?.stringValue ?? "")
            let (tokens, model) = try d.db.read { try SessionAsk.context($0, sessionID: id) }
            var o: [String: JSONValue] = ["session": .string(id), "context_tokens": .int(tokens)]
            if let model { o["model"] = .string(model) }
            if let c = estimateUSD(d, id: id) { o["estimate_usd"] = .double(c) }
            // Une copie servie il y a moins de 55 min relit son cache : la question coûte alors bien moins.
            let warm = try d.db.read { try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM ask_forks WHERE session_id=? AND last_used_at > ?)",
                                                         arguments: [id, nowMs() - SessionAsk.forkReuseMs]) } ?? false
            o["warm"] = .bool(warm)
            return .object(o)
        }

        s.register("sessions.ask") { p in
            let id = try d.resolveSession(p?["id"]?.stringValue ?? "")
            guard let question = p?["question"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty else {
                throw AgtError.invalid("question attendue")
            }
            return try askSession(d, id: id, question: question, maxUSD: p?["max_usd"]?.doubleValue)
        }
    }

    /// Pose une question à une session par une copie (voir `SessionAsk`), l'enregistre et rend la réponse.
    /// `scope` : périmètre de la copie (`SessionAsk.fork`), nil pour les questions de ce Mac.
    static func askSession(_ d: Daemon, id: String, question: String, maxUSD wanted: Double?, scope: String? = nil) throws -> JSONValue {
            // Sans plafond demandé : de quoi couvrir la première question d'une grosse session (265 k jetons de
            // contexte ≈ 2,15 $ au plus), qui échouerait sinon au plafond après avoir dépensé.
            let floor = wanted ?? max(SessionAsk.defaultMaxUSD, (estimateUSD(d, id: id) ?? 0) * 1.25)
            let maxUSD = min(max(floor, SessionAsk.budgetRange.lowerBound), SessionAsk.budgetRange.upperBound)
            let target = try lifecycle.target(id)
            let model = try d.db.read { try SessionAsk.context($0, sessionID: id).model }
            sweepAskForks(d)
            var fork = try d.db.write { try SessionAsk.fork($0, sessionID: id, configDir: target.configDir, scope: scope) }
            if !fork.new && SessionAsk.forkFiles(id: fork.id, configDir: target.configDir).isEmpty {
                // Copie disparue (corbeille vidée à la main) : on en refait une.
                try d.db.write { db in
                    try db.execute(sql: "UPDATE ask_forks SET last_used_at=0 WHERE fork_id=?", arguments: [fork.id])
                    fork = try SessionAsk.fork(db, sessionID: id, configDir: target.configDir, scope: scope)
                }
            }
            let args = SessionAsk.arguments(sessionID: id, forkID: fork.id, newFork: fork.new,
                                            prompt: SessionAsk.prompt(question: question, firstInFork: fork.new),
                                            model: model, maxUSD: maxUSD)
            let started = nowMs()
            var answer: SessionAsk.Answer?
            var failure: String?
            do {
                let r = try ClaudeCLI.run(args, cwd: target.cwd ?? NSHomeDirectory(), configDir: target.configDir, timeout: 600,
                                          binary: llm?.setting("llm.claude_path")?.stringValue)
                answer = SessionAsk.parse(Data(r.stdout.utf8))
                if r.timedOut { failure = "pas de réponse au bout de 10 minutes" }
                else if let a = answer, a.isError { failure = a.text }
                else if answer == nil {
                    let e = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    failure = e.isEmpty ? "sortie illisible (code \(r.status))" : String(e.prefix(400))
                }
            } catch {
                failure = "\(error)"
            }
            if failure != nil && fork.new {
                // Une copie dont la première question a échoué n'est pas resservie : le ménage la nettoie.
                _ = try? d.db.write { try $0.execute(sql: "UPDATE ask_forks SET last_used_at=1 WHERE fork_id=?", arguments: [fork.id]) }
            }
            let costUSD = answer.flatMap { cost($0.usage, model: $0.model ?? model) }
            let finished = nowMs()
            try d.db.write { db in
                try SessionAsk.record(db, sessionID: id, question: question, answer: answer, failure: failure,
                                      costUSD: costUSD, startedAt: started, finishedAt: finished)
            }
            d.server.notifyChanged(["llm_runs", "analysis_results"])
            if let failure { throw AgtError.refused(failure) }
            var o: [String: JSONValue] = ["session": .string(id), "answer": .string(answer?.text ?? ""),
                                          "context_tokens": .int(answer?.usage.context ?? 0), "seconds": .double(Double(finished - started) / 1000)]
            if let costUSD { o["cost_usd"] = .double(costUSD) }
            if let m = answer?.model ?? model { o["model"] = .string(m) }
            o["reused_fork"] = .bool(!fork.new)
            return .object(o)
    }
}
