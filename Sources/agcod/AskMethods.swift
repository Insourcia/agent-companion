import AgtCore
import AgtQuota
import Foundation
import GRDB

/// "Ask this session…" (`sessions.ask`): see `SessionAsk`.
extension Services {
    nonisolated(unsafe) static var askSweep: DispatchSourceTimer?

    static func cost(_ u: SessionAsk.Usage, model: String?) -> Double? {
        guard let model, let p = ApiPricing.price(model, promptTokens: u.context) else { return nil }
        return ApiPricing.cost(p, input: u.input, output: u.output, cacheWrite5m: u.cacheWrite5m, cacheWrite1h: u.cacheWrite1h, cacheRead: u.cacheRead)
    }

    /// Moves to the trash the copies whose cache has expired (on every question and every 10 minutes).
    static func sweepAskForks(_ d: Daemon) {
        // Empty rows a reading would have created for a copy while it was running.
        _ = try? d.db.write {
            try $0.execute(sql: "DELETE FROM sessions WHERE message_count=0 AND id IN (SELECT fork_id FROM ask_forks)")
        }
        guard let old = try? d.db.read({ try SessionAsk.expiredForks($0) }), !old.isEmpty else { return }
        for f in old {
            for path in SessionAsk.forkFiles(id: f.id, configDir: f.configDir) {
                try? FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
            }
            // The row stays: the ingester must keep ignoring the copy if it came back from the trash.
            _ = try? d.db.write { try $0.execute(sql: "UPDATE ask_forks SET last_used_at=0 WHERE fork_id=?", arguments: [f.id]) }
        }
        AgtLog.shared.info("questions : \(old.count) copie(s) expirée(s) mise(s) à la corbeille")
    }

    /// Maximum cost of a first question: the whole context written to cache (1 h), plus a short answer.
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

        /// Maximum cost of a first question: the whole context written to cache (1 h, as the CLI does),
        /// plus a short answer. Subsequent ones, within the hour, read this cache back for much less.
        s.register("sessions.ask.estimate") { p in
            let id = try d.resolveSession(p?["id"]?.stringValue ?? "")
            let (tokens, model) = try d.db.read { try SessionAsk.context($0, sessionID: id) }
            var o: [String: JSONValue] = ["session": .string(id), "context_tokens": .int(tokens)]
            if let model { o["model"] = .string(model) }
            if let c = estimateUSD(d, id: id) { o["estimate_usd"] = .double(c) }
            // A copy served less than 55 min ago reads its cache back: the question then costs much less.
            let warm = try d.db.read { try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM ask_forks WHERE session_id=? AND last_used_at > ?)",
                                                         arguments: [id, nowMs() - SessionAsk.forkReuseMs]) } ?? false
            o["warm"] = .bool(warm)
            return .object(o)
        }

        s.register("sessions.ask") { p in
            let id = try d.resolveSession(p?["id"]?.stringValue ?? "")
            guard let question = p?["question"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty else {
                throw AgtError.invalid(L("question expected"))
            }
            return try askSession(d, id: id, question: question, maxUSD: p?["max_usd"]?.doubleValue)
        }
    }

    /// Asks a session a question through a copy (see `SessionAsk`), records it and returns the answer.
    /// `scope`: scope of the copy (`SessionAsk.fork`), nil for questions from this Mac.
    static func askSession(_ d: Daemon, id: String, question: String, maxUSD wanted: Double?, scope: String? = nil) throws -> JSONValue {
            // No cap requested: enough to cover the first question of a large session (265k tokens of
            // context ≈ $2.15 at most), which would otherwise fail at the cap after having spent.
            let floor = wanted ?? max(SessionAsk.defaultMaxUSD, (estimateUSD(d, id: id) ?? 0) * 1.25)
            let maxUSD = min(max(floor, SessionAsk.budgetRange.lowerBound), SessionAsk.budgetRange.upperBound)
            let target = try lifecycle.target(id)
            let model = try d.db.read { try SessionAsk.context($0, sessionID: id).model }
            sweepAskForks(d)
            var fork = try d.db.write { try SessionAsk.fork($0, sessionID: id, configDir: target.configDir, scope: scope) }
            if !fork.new && SessionAsk.forkFiles(id: fork.id, configDir: target.configDir).isEmpty {
                // Copy gone (trash emptied by hand): make a new one.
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
                if r.timedOut { failure = L("no answer after 10 minutes") }
                else if let a = answer, a.isError { failure = a.text }
                else if answer == nil {
                    let e = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    failure = e.isEmpty ? L(format: "unreadable output (code %@)", "\(r.status)") : String(e.prefix(400))
                }
            } catch {
                failure = "\(error)"
            }
            if failure != nil && fork.new {
                // A copy whose first question failed is not served again: the cleanup removes it.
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
