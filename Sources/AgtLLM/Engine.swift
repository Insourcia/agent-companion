import AgtCore
import Foundation
import GRDB

/// Une tâche à exécuter : type, sessions visées, origine, maillon imposé pour ce clic (P6), paramètres.
public struct LLMJob: Codable, Sendable, Equatable {
    public var type: TaskType
    public var sessions: [String]
    /// « fond », « manuel » (app), « cli », « relance ».
    public var trigger: String
    public var override: ChainLink?
    /// `days`, `project` (rapport, nettoyage, doublons sans sélection), `destination` (export).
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

/// Moteur LLM (spec §7) : une file, au plus deux tâches à la fois, les tâches à la demande d'abord.
/// Chaque essai d'un maillon est une ligne de `llm_runs` ; un repli pointe sur l'essai précédent (`fallback_of`).
public final class LLMEngine: @unchecked Sendable {
    public let db: DatabasePool
    let paths: AgtPaths
    public var keys: KeyStore
    public var providerFactory: @Sendable (ProviderKind, ProviderConfig) -> LLMProvider = { Providers.make($0, config: $1) }
    public var isConfigured: @Sendable (ProviderKind, ProviderConfig) -> Bool = { Providers.configured($0, config: $1) }
    public var onChange: (([String]) -> Void)?
    public var onProgress: ((JSONValue) -> Void)?
    /// Appelé après chaque tâche réussie (miroir Notion des journaux).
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

    /// Met la tâche en file et rend l'identifiant de sa première exécution (visible tout de suite dans `llm_runs`).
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

    /// Exécute et attend (CLI, tests).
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
            let i = pending.firstIndex { $0.job.type.isOnDemand || $0.job.trigger != "fond" } ?? 0
            let p = pending.remove(at: i)
            runningSessions[p.row] = p.job.sessions
            started.append((p.row, p.job, p.cancel))
        }
        lock.unlock()
        for (row, job, cancel) in started {
            // Un thread à soi par tâche (au plus `maxConcurrent`) : l'appel au modèle bloque longtemps, et `run` attend
            // sur un sémaphore. Sur une file GCD partagée, des appelants bloqués (pool coopératif de Swift, requêtes
            // du démon) peuvent épuiser les threads et la tâche attendue ne démarre jamais.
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

    // MARK: Exécution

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
            fail(firstRow, "entrée impossible : \(error)")
            onFailure?(job, nil)
            return LLMOutcome(runID: firstRow, ok: false, failure: "\(error)")
        }
        var pendingRow: Int64? = firstRow
        var previous: Int64?
        var reasons: [String] = []
        var lastProvider: String?
        for link in chain {
            // Arrêt demandé : ni ce maillon ni les suivants (un repli relancerait la tâche qu'on vient d'arrêter).
            if cancel?.isCancelled == true {
                if let r = pendingRow { fail(r, LLMCancel.reason); pendingRow = nil }
                reasons = [LLMCancel.reason]
                break
            }
            guard let kind = link.kind else { reasons.append("fournisseur inconnu \(link.provider)"); continue }
            if let allowed, !allowed.contains(kind.rawValue) { reasons.append("\(kind.label) exclu par la politique du projet"); continue }
            guard isConfigured(kind, config) else { reasons.append("\(kind.label) non configuré"); continue }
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
                let m = "\(kind.label) : \(estimate) tokens estimés, au-delà du plafond de \(max)"
                fail(row, m); reasons.append(m); continue
            }
            if kind == .anthropic, let max = route.maxCostUSD,
               let c = AnthropicPricing.cost(model: link.model, tokensIn: estimate - route.maxOutputTokens, tokensOut: route.maxOutputTokens), c > max {
                let m = "API Anthropic : coût estimé \(String(format: "%.2f", c)) $, au-delà du plafond de \(max) $"
                fail(row, m); reasons.append(m); continue
            }
            progress(row, job, status: "en_cours", link: link)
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
        let summary = reasons.isEmpty ? "aucun fournisseur dans la chaîne" : reasons.joined(separator: ", puis ")
        if let r = pendingRow { fail(r, "aucun fournisseur utilisable : \(summary)") }
        let last = pendingRow ?? previous ?? firstRow
        onChange?(["llm_runs"])
        progress(last, job, status: "echec", message: summary)
        if cancel?.isCancelled != true { onFailure?(job, lastProvider) }
        return LLMOutcome(runID: last, ok: false, failure: summary)
    }

    // MARK: Lignes de llm_runs

    func insertRun(_ job: LLMJob, fallbackOf: Int64?) throws -> Int64 {
        let data = String(decoding: try JSONEncoder().encode(job), as: UTF8.self)
        return try db.write { db in
            try db.execute(sql: """
                INSERT INTO llm_runs(task_type, session_id, status, fallback_of, trigger, started_at, job)
                VALUES(?, ?, 'en_cours', ?, ?, ?, ?)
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
            try db.execute(sql: "UPDATE llm_runs SET status='echec', failure_reason=?, duration_ms=?, finished_at=? WHERE id=?",
                           arguments: [String(reason.prefix(400)), ms, nowMs(), row])
        }
        onChange?(["llm_runs"])
    }

    /// Raison d'une exécution coupée par l'arrêt du démon : la tâche n'a pas échoué, la passe de fond la refait.
    public static let interruptedReason = "interrompue (démon arrêté)"

    /// Au démarrage du démon : une exécution restée « en cours » a été interrompue ; elle reste relançable.
    public func markInterrupted() {
        _ = try? db.write { db in
            try db.execute(sql: "UPDATE llm_runs SET status='echec', failure_reason=?, finished_at=? WHERE status='en_cours'",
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

    /// Relance (§7.3, point 4) : la même tâche, depuis le début de la chaîne.
    public func retry(run id: Int64) throws -> Int64 {
        guard let data = try db.read({ db in try String.fetchOne(db, sql: "SELECT job FROM llm_runs WHERE id=?", arguments: [id]) }),
              var job = try? JSONDecoder().decode(LLMJob.self, from: Data(data.utf8)) else {
            throw LLMFailure(.configuration, "exécution \(id) introuvable ou sans description de tâche")
        }
        job.trigger = "relance"
        return try submit(job)
    }

    // MARK: Réglages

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

    /// Ordre et fournisseurs coupés choisis dans Réglages › Moteur LLM (réglage `llm.providers`).
    public func providerPrefs() -> ProviderPrefs? {
        guard let v = setting("llm.providers"), let d = try? JSONEncoder().encode(v) else { return nil }
        return try? JSONDecoder().decode(ProviderPrefs.self, from: d)
    }

    public func setProviderPrefs(_ p: ProviderPrefs) throws {
        let unknown = (p.order + p.off).filter { ProviderKind(rawValue: $0) == nil }
        guard unknown.isEmpty else { throw LLMFailure(.configuration, "fournisseur inconnu : \(unknown.joined(separator: ", "))") }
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
            // Le profil le plus récemment actif d'abord : c'est celui qui est connecté. Un dossier de profil qui ne sert plus
            // (ex. ~/.claude gardé pour ses liens partagés) tomberait sinon en tête de l'ordre alphabétique.
            try Row.fetchAll(db, sql: """
                SELECT p.label, p.config_dir FROM profiles p WHERE p.enabled=1
                ORDER BY (SELECT max(s.last_message_at) FROM session_copies c JOIN sessions s ON s.id=c.session_id WHERE c.profile_id=p.id) DESC,
                         p.config_dir
                """)
        })?.map { (label: ($0["label"] as String?) ?? (($0["config_dir"] as String) as NSString).lastPathComponent, configDir: $0["config_dir"] as String) } ?? []
        return ProviderConfig(keys: keys, openaiBaseURL: setting("llm.openai.base_url")?.stringValue.flatMap { $0.isEmpty ? nil : $0 },
                              claudePath: setting("llm.claude_path")?.stringValue, profiles: profiles, runsDir: paths.llmRunsDir)
    }

    /// État de chaque fournisseur, pour Réglages › Moteur LLM et `agco llm status`.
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
