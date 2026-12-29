import AgtCore
import Foundation
import GRDB

/// A task to run: type, target sessions, origin, link forced for this click (P6), parameters.
public struct LLMJob: Codable, Sendable, Equatable {
    public var type: TaskType
    public var sessions: [String]
    /// `background`, `manual` (app), `cli`, `retry`, `export`.
    public var trigger: String
    public var override: ChainLink?
    /// `days`, `project` (report, cleanup, duplicates without a selection), `destination` (export).
    public var params: [String: JSONValue]

    public init(type: TaskType, sessions: [String], trigger: String, override: ChainLink? = nil, params: [String: JSONValue] = [:]) {
        self.type = type; self.sessions = sessions; self.trigger = trigger; self.override = override; self.params = params
    }
}

public struct LLMOutcome: Sendable {
    public var runID: Int64
    public var ok: Bool
    public var failure: String?
    public var resultID: Int64?
    public var output: JSONValue?
}

/// LLM engine (spec §7): one queue, at most two tasks at a time, on-demand tasks first.
/// Each attempt on a link is a row of `llm_runs`; a fallback points to the previous attempt (`fallback_of`).
public final class LLMEngine: @unchecked Sendable {
    public let db: DatabasePool
    let paths: AgtPaths
    public var keys: KeyStore
    public var providerFactory: @Sendable (ProviderKind, ProviderConfig) -> LLMProvider = { Providers.make($0, config: $1) }
    public var isConfigured: @Sendable (ProviderKind, ProviderConfig) -> Bool = { Providers.configured($0, config: $1) }
    public var onChange: (([String]) -> Void)?
    public var onProgress: ((JSONValue) -> Void)?
    /// Called after each successful task (Notion mirror of the logs).
    public var onSuccess: ((LLMJob) -> Void)?
    /// Called when a task failed on every provider of its chain, with the last provider tried (outbound events).
    public var onFailure: ((LLMJob, _ lastProvider: String?) -> Void)?
    public var maxConcurrent = 2

    private let lock = NSLock()
    private var pending: [(row: Int64, job: LLMJob, cancel: LLMCancel?)] = []
    private var runningSessions: [Int64: [String]] = [:]
    private var waiters: [Int64: [(LLMOutcome) -> Void]] = [:]
    var timer: DispatchSourceTimer?

    public init(db: DatabasePool, paths: AgtPaths, keys: KeyStore = KeyStore()) {
        self.db = db; self.paths = paths; self.keys = keys
    }

    // MARK: File

    /// Queues the task and returns the id of its first run (visible right away in `llm_runs`).
    @discardableResult
    public func submit(_ job: LLMJob, cancel: LLMCancel? = nil, completion: ((LLMOutcome) -> Void)? = nil) throws -> Int64 {
        let row = try insertRun(job, fallbackOf: nil)
        lock.lock()
        pending.append((row, job, cancel))
        if let completion { waiters[row, default: []].append(completion) }
        lock.unlock()
        onChange?(["llm_runs"])
        progress(row, job, status: "en_file")
        pump()
        return row
    }

    /// Runs and waits (CLI, tests).
    public func run(_ job: LLMJob, cancel: LLMCancel? = nil) throws -> LLMOutcome {
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var out: LLMOutcome?
        _ = try submit(job, cancel: cancel) { out = $0; sem.signal() }
        sem.wait()
        return out!
    }

    public var queuedSessions: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return Set(pending.flatMap(\.job.sessions) + runningSessions.values.flatMap { $0 })
    }

    public var queueState: JSONValue {
        lock.lock(); defer { lock.unlock() }
        return ["pending": .array(pending.map { ["run": .int($0.row), "type": .string($0.job.type.rawValue)] }),
                "running": .int(Int64(runningSessions.count))]
    }

    private func pump() {
        lock.lock()
        var started: [(Int64, LLMJob, LLMCancel?)] = []
        while runningSessions.count < maxConcurrent, !pending.isEmpty {
            let i = pending.firstIndex { $0.job.type.isOnDemand || $0.job.trigger != "background" } ?? 0
            let p = pending.remove(at: i)
            runningSessions[p.row] = p.job.sessions
            started.append((p.row, p.job, p.cancel))
        }
        lock.unlock()
        for (row, job, cancel) in started {
            // One dedicated thread per task (at most `maxConcurrent`): the model call blocks for a long time, and `run` waits
            // on a semaphore. On a shared GCD queue, blocked callers (Swift's cooperative pool, daemon requests) can
            // exhaust the threads, and the awaited task never starts.
            let t = Thread { [self] in
                let outcome = execute(row: row, job: job, cancel: cancel)
                lock.lock()
                runningSessions[row] = nil
                let ws = waiters.removeValue(forKey: row) ?? []
                lock.unlock()
                for w in ws { w(outcome) }
                pump()
            }
            t.name = "agco.llm.job.\(row)"
            t.qualityOfService = .utility
            t.start()
        }
    }

    // MARK: Execution

    struct Input {
        var system: String
        var user: String
        var promptVersion: String
        var truncated: Bool
        var inputMessages: Int?
        var inputLastTs: Int64?
        var sessions: [String]
        var wantsJSON: Bool
    }

    func execute(row firstRow: Int64, job: LLMJob, cancel: LLMCancel? = nil) -> LLMOutcome {
        let route = self.route(job.type)
        let config = providerConfig()
        var chain = route.chain
        if let o = job.override { chain = [o] + chain.filter { $0 != o } }
        let allowed = (try? db.read { try TaskContext.allowedProviders($0, sessions: job.sessions) }) ?? nil
        let input: Input
        do { input = try buildInput(job, route) } catch {
            fail(firstRow, L(format: "could not build the input: %@", "\(error)"))
            onFailure?(job, nil)
            return LLMOutcome(runID: firstRow, ok: false, failure: "\(error)")
        }
        var pendingRow: Int64? = firstRow
        var previous: Int64?
        var reasons: [String] = []
        var lastProvider: String?
        for link in chain {
            // Stop requested: neither this link nor the following ones (a fallback would restart the task just stopped).
            if cancel?.isCancelled == true {
                if let r = pendingRow { fail(r, LLMCancel.reason); pendingRow = nil }
                reasons = [LLMCancel.reason]
                break
            }
            guard let kind = link.kind else { reasons.append(L(format: "unknown provider %@", link.provider)); continue }
            if let allowed, !allowed.contains(kind.rawValue) { reasons.append(L(format: "%@ excluded by the project policy", kind.label)); continue }
            guard isConfigured(kind, config) else { reasons.append(L(format: "%@ not configured", kind.label)); continue }
            let row: Int64
            if let r = pendingRow { row = r; pendingRow = nil } else {
                guard let r = try? insertRun(job, fallbackOf: previous) else { continue }
                row = r
            }
            start(row, link: link, input: input, fallbackOf: previous)
            previous = row
            lastProvider = kind.rawValue
            let estimate = estimateTokens(input.system) + estimateTokens(input.user) + route.maxOutputTokens
            if let max = route.maxTokens, estimate > max {
                let m = L(format: "%@: %@ estimated tokens, above the cap of %@", kind.label, "\(estimate)", "\(max)")
                fail(row, m); reasons.append(m); continue
            }
            if kind == .anthropic, let max = route.maxCostUSD,
               let c = AnthropicPricing.cost(model: link.model, tokensIn: estimate - route.maxOutputTokens, tokensOut: route.maxOutputTokens), c > max {
                let m = L(format: "Anthropic API: estimated cost $%@, above the cap of $%@", String(format: "%.2f", c), "\(max)")
                fail(row, m); reasons.append(m); continue
            }
            progress(row, job, status: "in_progress", link: link)
            let t0 = Date()
            do {
                let resp = try providerFactory(kind, config).complete(
                    LLMRequest(system: input.system, user: input.user, maxOutputTokens: route.maxOutputTokens, wantsJSON: input.wantsJSON,
                               reasoning: route.params["reasoning"]?.boolValue ?? true, cancel: cancel), link: link)
                let (resultID, output) = try apply(job, input: input, response: resp, run: row)
                finish(row, resp, ms: Int(Date().timeIntervalSince(t0) * 1000))
                onChange?(["llm_runs", "text_fields", "open_points", "analysis_results", "sessions"])
                progress(row, job, status: "ok", link: link)
                onSuccess?(job)
                AgtLog.shared.info("tâche \(job.type.rawValue) ok (exécution \(row), \(kind.rawValue), \(resp.tokensIn)+\(resp.tokensOut) tokens)")
                return LLMOutcome(runID: row, ok: true, failure: nil, resultID: resultID, output: output)
            } catch {
                let m = cancel?.isCancelled == true ? LLMCancel.reason : (error as? LLMFailure)?.message ?? "\(error)"
                fail(row, m, ms: Int(Date().timeIntervalSince(t0) * 1000))
                reasons.append(m)
                AgtLog.shared.info("tâche \(job.type.rawValue) : échec du maillon \(kind.rawValue) (exécution \(row))")
            }
        }
        let summary = reasons.isEmpty ? L("no provider in the chain") : reasons.joined(separator: L(", then "))
        if let r = pendingRow { fail(r, L(format: "no usable provider: %@", summary)) }
        let last = pendingRow ?? previous ?? firstRow
        onChange?(["llm_runs"])
        progress(last, job, status: "failed", message: summary)
        if cancel?.isCancelled != true { onFailure?(job, lastProvider) }
        return LLMOutcome(runID: last, ok: false, failure: summary)
    }

    // MARK: llm_runs rows

    func insertRun(_ job: LLMJob, fallbackOf: Int64?) throws -> Int64 {
        let data = String(decoding: try JSONEncoder().encode(job), as: UTF8.self)
        return try db.write { db in
            try db.execute(sql: """
                INSERT INTO llm_runs(task_type, session_id, status, fallback_of, trigger, started_at, job)
                VALUES(?, ?, 'in_progress', ?, ?, ?, ?)
                """, arguments: [job.type.rawValue, job.sessions.count == 1 ? job.sessions[0] : nil, fallbackOf, job.trigger, nowMs(), data])
            return db.lastInsertedRowID
        }
    }

    func start(_ row: Int64, link: ChainLink, input: Input, fallbackOf: Int64?) {
        _ = try? db.write { db in
            try db.execute(sql: """
                UPDATE llm_runs SET provider=?, model=?, prompt_version=?, truncated=?, input_messages=?, input_last_ts=?,
                  fallback_of=COALESCE(fallback_of, ?), started_at=? WHERE id=?
                """, arguments: [link.provider + (link.profile.map { ":\($0)" } ?? ""), link.model, input.promptVersion, input.truncated ? 1 : 0,
                                 input.inputMessages, input.inputLastTs, fallbackOf, nowMs(), row])
        }
        onChange?(["llm_runs"])
    }

    func finish(_ row: Int64, _ r: LLMResponse, ms: Int) {
        _ = try? db.write { db in
            try db.execute(sql: """
                UPDATE llm_runs SET status='ok', model=?, tokens_in=?, tokens_out=?, cost_usd=?, duration_ms=?, finished_at=? WHERE id=?
                """, arguments: [r.model, r.tokensIn, r.tokensOut, r.costUSD, ms, nowMs(), row])
        }
    }

    func fail(_ row: Int64, _ reason: String, ms: Int? = nil) {
        _ = try? db.write { db in
            try db.execute(sql: "UPDATE llm_runs SET status='failed', failure_reason=?, duration_ms=?, finished_at=? WHERE id=?",
                           arguments: [String(reason.prefix(400)), ms, nowMs(), row])
        }
        onChange?(["llm_runs"])
    }

    /// Reason for a run cut short by the daemon stopping: the task did not fail, the background pass redoes it.
    public static let interruptedReason = "interrupted (daemon stopped)"

    /// At daemon startup: a run left "running" was interrupted; it can still be retried.
    public func markInterrupted() {
        _ = try? db.write { db in
            try db.execute(sql: "UPDATE llm_runs SET status='failed', failure_reason=?, finished_at=? WHERE status='in_progress'",
                           arguments: [Self.interruptedReason, nowMs()])
        }
    }

    func progress(_ row: Int64, _ job: LLMJob, status: String, link: ChainLink? = nil, message: String? = nil) {
        var d: [String: JSONValue] = ["run": .int(row), "type": .string(job.type.rawValue), "status": .string(status),
                                      "sessions": .array(job.sessions.map { .string($0) })]
        if let link { d["provider"] = .string(link.label) }
        if let message { d["message"] = .string(message) }
        onProgress?(.object(d))
    }

    /// Retry (§7.3, point 4): the same task, from the start of the chain.
    public func retry(run id: Int64) throws -> Int64 {
        guard let data = try db.read({ db in try String.fetchOne(db, sql: "SELECT job FROM llm_runs WHERE id=?", arguments: [id]) }),
              var job = try? JSONDecoder().decode(LLMJob.self, from: Data(data.utf8)) else {
            throw LLMFailure(.configuration, L(format: "run %@ not found or without a task description", "\(id)"))
        }
        job.trigger = "retry"
        return try submit(job)
    }

    // MARK: Settings

    public func setting(_ key: String) -> JSONValue? {
        guard let s = try? db.read({ db in try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [key]) }) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: Data(s.utf8))
    }

    public func route(_ t: TaskType) -> Route {
        var r = Defaults.route(t)
        var custom = false
        if let row = try? db.read({ db in try Row.fetchOne(db, sql: "SELECT * FROM routing WHERE task_type=?", arguments: [t.rawValue]) }) {
            if let c: String = row["chain"], let chain = try? JSONDecoder().decode([ChainLink].self, from: Data(c.utf8)) { r.chain = chain; custom = true }
            r.maxTokens = row["max_tokens"]
            r.maxCostUSD = row["max_cost_usd"]
            if let p: String = row["params"], let params = try? JSONDecoder().decode([String: JSONValue].self, from: Data(p.utf8)) {
                r.params.merge(params) { $1 }
            }
        }
        if let prefs = providerPrefs() { r.chain = prefs.apply(to: r.chain, task: t, custom: custom) }
        return r
    }

    /// Order and disabled providers chosen in Settings › LLM Engine (`llm.providers` setting).
    public func providerPrefs() -> ProviderPrefs? {
        guard let v = setting("llm.providers"), let d = try? JSONEncoder().encode(v) else { return nil }
        return try? JSONDecoder().decode(ProviderPrefs.self, from: d)
    }

    public func setProviderPrefs(_ p: ProviderPrefs) throws {
        let unknown = (p.order + p.off).filter { ProviderKind(rawValue: $0) == nil }
        guard unknown.isEmpty else { throw LLMFailure(.configuration, L(format: "unknown provider: %@", unknown.joined(separator: ", "))) }
        let raw = String(decoding: try JSONEncoder().encode(ProviderPrefs(order: p.fullOrder, off: p.off)), as: UTF8.self)
        try db.write { db in
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES('llm.providers', ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                           arguments: [raw])
        }
        onChange?(["settings", "routing"])
    }

    public func setRoute(_ r: Route) throws {
        let chain = String(decoding: try JSONEncoder().encode(r.chain), as: UTF8.self)
        let params = String(decoding: try JSONEncoder().encode(r.params), as: UTF8.self)
        try db.write { db in
            try db.execute(sql: """
                INSERT INTO routing(task_type, chain, max_tokens, max_cost_usd, params) VALUES(?, ?, ?, ?, ?)
                ON CONFLICT(task_type) DO UPDATE SET chain=excluded.chain, max_tokens=excluded.max_tokens,
                  max_cost_usd=excluded.max_cost_usd, params=excluded.params
                """, arguments: [r.taskType.rawValue, chain, r.maxTokens, r.maxCostUSD, params])
        }
        onChange?(["routing"])
    }

    public func resetRoute(_ t: TaskType) throws {
        try db.write { db in try db.execute(sql: "DELETE FROM routing WHERE task_type=?", arguments: [t.rawValue]) }
        onChange?(["routing"])
    }

    public func providerConfig() -> ProviderConfig {
        let profiles = (try? db.read { db in
            // Most recently active profile first: it is the one that is signed in. A profile folder no longer in use
            // (e.g. ~/.claude kept for its shared links) would otherwise come first in alphabetical order.
            try Row.fetchAll(db, sql: """
                SELECT p.label, p.config_dir FROM profiles p WHERE p.enabled=1 AND p.agent='claude-code'
                ORDER BY (SELECT max(s.last_message_at) FROM session_copies c JOIN sessions s ON s.id=c.session_id WHERE c.profile_id=p.id) DESC,
                         p.config_dir
                """)
        })?.map { (label: ($0["label"] as String?) ?? (($0["config_dir"] as String) as NSString).lastPathComponent, configDir: $0["config_dir"] as String) } ?? []
        return ProviderConfig(keys: keys, openaiBaseURL: setting("llm.openai.base_url")?.stringValue.flatMap { $0.isEmpty ? nil : $0 },
                              claudePath: setting("llm.claude_path")?.stringValue, profiles: profiles, runsDir: paths.llmRunsDir)
    }

    /// State of each provider, for Settings › LLM Engine and `agco llm status`.
    public func providersStatus() -> [String: JSONValue] {
        let c = providerConfig()
        var o: [String: JSONValue] = [:]
        for k in ProviderKind.allCases { o[k.rawValue] = .bool(isConfigured(k, c)) }
        let prefs = providerPrefs() ?? ProviderPrefs(order: ProviderPrefs.defaultOrder)
        o["order"] = .array(prefs.fullOrder.map { .string($0) })
        o["off"] = .array(prefs.off.map { .string($0) })
        o["profiles"] = .array(c.profiles.map { .string($0.label) })
        return o
    }
}
