import AgtCore
import AgtLifecycle
import AgtLLM
import Foundation
import GRDB

/// Jalon 4 : moteur LLM, textes à deux couches, points ouverts, analyses (spec §6, §7).
extension Services {
    nonisolated(unsafe) static var llm: LLMEngine!

    static func startLLM(_ d: Daemon) {
        let engine = LLMEngine(db: d.db, paths: d.paths)
        engine.onChange = { d.server.notifyChanged($0) }
        engine.onProgress = { d.server.broadcast(AgtEvent(event: "task.progress", data: $0)) }
        engine.markInterrupted()
        llm = engine
        let interval = Double(ProcessInfo.processInfo.environment["AGT_LLM_INTERVAL"] ?? "") ?? 60
        engine.startBackground(interval: interval)
        registerLLMMethods(d, engine)
    }

    static func job(_ d: Daemon, _ p: JSONValue?, trigger: String) throws -> LLMJob {
        guard let ts = p?["type"]?.stringValue, let type = TaskType(rawValue: ts == "dedup" ? "doublons" : ts) else {
            throw AgtError.invalid("type attendu : \(TaskType.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        var sessions = (p?["ids"]?.stringArray ?? []) + [p?["id"]?.stringValue, p?["session"]?.stringValue].compactMap { $0 }
        sessions = try sessions.map { try d.resolveSession($0) }
        if [.titre, .journal, .retrospective, .export].contains(type), sessions.count != 1 {
            throw AgtError.invalid("une session attendue pour \(type.rawValue)")
        }
        var override: ChainLink?
        if let prov = p?["provider"]?.stringValue {
            guard let kind = ProviderKind(rawValue: prov) else { throw AgtError.invalid("fournisseur inconnu : \(prov)") }
            let model = p?["model"]?.stringValue ?? Defaults.route(type).chain.first { $0.provider == kind.rawValue }?.model
            guard let model else { throw AgtError.invalid("modèle attendu pour \(kind.label)") }
            override = ChainLink(provider: kind.rawValue, model: model, profile: p?["profile"]?.stringValue)
        }
        var params: [String: JSONValue] = [:]
        for k in ["days", "project", "destination", "full"] { if let v = p?[k] { params[k] = v } }
        return LLMJob(type: type, sessions: sessions, trigger: p?["trigger"]?.stringValue ?? trigger, override: override, params: params)
    }

    static func outcomeJSON(_ o: LLMOutcome) -> JSONValue {
        var r: [String: JSONValue] = ["run": .int(o.runID), "ok": .bool(o.ok)]
        if let f = o.failure { r["failure"] = .string(f) }
        if let id = o.resultID { r["result"] = .int(id) }
        if let out = o.output { r["output"] = out }
        return .object(r)
    }

    static func registerLLMMethods(_ d: Daemon, _ engine: LLMEngine) {
        let s = d.server

        s.register("analyze.run") { p in
            let job = try job(d, p, trigger: "manuel")
            if p?["wait"]?.boolValue == true { return outcomeJSON(try engine.run(job)) }
            return ["run": .int(try engine.submit(job)), "queued": true]
        }
        s.register("tasks.retry") { p in
            guard let id = p?["run"]?.intValue else { throw AgtError.invalid("run attendu") }
            do {
                let row = try engine.retry(run: id)
                return ["run": .int(row), "queued": true]
            } catch let f as LLMFailure { throw AgtError.notFound(f.message) }
        }
        s.register("tasks.queue") { _ in engine.queueState }

        // Recherche par le modèle : une question en langage naturel, deux appels courts, les sessions qui y répondent.
        s.register("search.nl") { p in
            guard let question = p?["question"]?.stringValue, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgtError.invalid("question attendue")
            }
            var o = NLSearchOptions()
            o.project = p?["project"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            o.profile = p?["profile"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            o.since = p?["since"]?.intValue
            o.until = p?["until"]?.intValue
            // Une session pas encore indexée (la session courante, toute neuve) reste écartée par son identifiant brut.
            o.exclude = (p?["exclude"]?.stringArray ?? []).map { (try? d.resolveSession($0)) ?? $0 }
            if let n = p?["limit"]?.intValue, n > 0 { o.limit = Int(min(n, 10)) }
            o.trigger = p?["trigger"]?.stringValue ?? "manuel"
            // Identifiant choisi par l'appelant, pour pouvoir arrêter cette recherche (`search.cancel`).
            let id = p?["id"]?.stringValue
            if let id { o.cancel = runningSearches.start(id) }
            defer { if let id { runningSearches.end(id) } }
            do { return try JSONValue.from(try engine.searchNL(question, options: o)) } catch let f as LLMFailure { throw AgtError.invalid(f.message) }
        }

        // Arrêt d'une recherche par le modèle : tue l'appel en cours ; la recherche rend l'erreur « arrêtée à la demande ».
        s.register("search.cancel") { p in
            guard let id = p?["id"]?.stringValue else { throw AgtError.invalid("id attendu") }
            return ["cancelled": .bool(runningSearches.cancel(id))]
        }

        // Textes à deux couches et points ouverts (§3.2, P8).
        s.register("text.edit") { p in
            let id = try d.resolveSession(try ids(p)[0])
            guard let field = p?["field"]?.stringValue, let value = p?["value"]?.stringValue else { throw AgtError.invalid("field et value attendus") }
            if field == "titre" {
                // Un seul nom : renommer, c'est renommer dans Claude Code (refusé pour une session ouverte).
                let copies = try d.db.write { try ClaudeName.write($0, session: id, name: value) }
                d.server.notifyChanged(["text_fields", "sessions"])
                return ["session": .string(id), "field": .string(field), "origin": "claude", "transcripts": .int(Int64(copies))]
            }
            try wrap { try d.db.write { try TwoLayer.edit($0, session: id, field: field, value: value) } }
            d.server.notifyChanged(["text_fields", "sessions"])
            return ["session": .string(id), "field": .string(field), "origin": "utilisateur"]
        }
        s.register("text.revert") { p in
            let id = try d.resolveSession(try ids(p)[0])
            guard let field = p?["field"]?.stringValue else { throw AgtError.invalid("field attendu") }
            try wrap { try d.db.write { try TwoLayer.revert($0, session: id, field: field) } }
            d.server.notifyChanged(["text_fields", "sessions"])
            return ["session": .string(id), "field": .string(field), "origin": "genere"]
        }
        s.register("point.set") { p in
            let id = try d.resolveSession(try ids(p)[0])
            let action = p?["action"]?.stringValue ?? "add"
            // Un point se désigne par son identifiant (`point`) ou par son rang affiché (`index`, à partir de 1).
            func pointID() throws -> Int64 {
                if let pid = p?["point"]?.intValue { return pid }
                guard let n = p?["index"]?.intValue, n >= 1 else { throw AgtError.invalid("point ou index attendu") }
                let rows = try d.db.read { try TwoLayer.points($0, session: id) }
                guard Int(n) <= rows.count else { throw AgtError.notFound("point n° \(n) introuvable (\(rows.count) points)") }
                return rows[Int(n) - 1]["id"]
            }
            var result: [String: JSONValue] = ["session": .string(id), "action": .string(action)]
            switch action {
            case "add":
                guard let text = p?["text"]?.stringValue else { throw AgtError.invalid("text attendu") }
                let pid = try wrap { try d.db.write { try TwoLayer.addPoint($0, session: id, text: text) } }
                result["point"] = .int(pid)
            case "done", "undo":
                let pid = try pointID()
                try wrap { try d.db.write { try TwoLayer.setDone($0, session: id, point: pid, done: action == "done") } }
                result["point"] = .int(pid)
            case "delete":
                let pid = try pointID()
                try wrap { try d.db.write { try TwoLayer.deletePoint($0, session: id, point: pid) } }
                result["point"] = .int(pid)
            default: throw AgtError.invalid("action : add, done, undo ou delete")
            }
            d.server.notifyChanged(["open_points"])
            return .object(result)
        }

        // Routage, fournisseurs, clés, politique des projets (Réglages › Moteur LLM et Projets).
        s.register("routing.get") { _ in
            var o: [String: JSONValue] = [:]
            for t in TaskType.allCases {
                var r = try JSONValue.from(engine.route(t)).objectValue ?? [:]
                r["custom"] = .bool(try d.db.read { try Bool.fetchOne($0, sql: "SELECT 1 FROM routing WHERE task_type=?", arguments: [t.rawValue]) } ?? false)
                r["label"] = .string(t.label)
                o[t.rawValue] = .object(r)
            }
            return .object(o)
        }
        s.register("llm.providers.set") { p in
            // Ordre d'essai des fournisseurs et fournisseurs coupés, pour toutes les tâches.
            guard let order = p?["order"]?.stringArray else { throw AgtError.invalid("order attendu") }
            let prefs = ProviderPrefs(order: order, off: p?["off"]?.stringArray ?? [])
            try wrap { try engine.setProviderPrefs(prefs) }
            d.server.notifyChanged(["settings", "routing"])
            return ["order": .array(prefs.fullOrder.map { .string($0) }), "off": .array(prefs.off.map { .string($0) })]
        }
        s.register("routing.set") { p in
            guard let ts = p?["type"]?.stringValue, let t = TaskType(rawValue: ts) else { throw AgtError.invalid("type attendu") }
            if p?["reset"]?.boolValue == true { try engine.resetRoute(t); return ["type": .string(ts), "reset": true] }
            var r = engine.route(t)
            if let c = p?["chain"] {
                let chain = try c.decode([ChainLink].self)
                for l in chain where l.kind == nil { throw AgtError.invalid("fournisseur inconnu : \(l.provider)") }
                r.chain = chain
            }
            if let v = p?["max_tokens"] { r.maxTokens = v.intValue.map(Int.init) }
            if let v = p?["max_cost_usd"] { r.maxCostUSD = v.doubleValue }
            if let params = p?["params"]?.objectValue { r.params.merge(params) { $1 } }
            try engine.setRoute(r)
            return try JSONValue.from(engine.route(t))
        }
        s.register("llm.status") { _ in
            var o = engine.providersStatus()
            o["background"] = .bool(engine.setting("llm.background.enabled")?.boolValue ?? false)
            o["background_since"] = engine.setting("llm.background.since") ?? .null
            o["openai_base_url"] = engine.setting("llm.openai.base_url") ?? .null
            o["queue"] = engine.queueState
            o["keychain_service"] = .string(engine.keys.service)
            return .object(o)
        }
        s.register("llm.background.set") { p in
            guard let on = p?["enabled"]?.boolValue else { throw AgtError.invalid("enabled attendu") }
            try d.db.write { db in
                try db.execute(sql: "INSERT INTO settings(key, value) VALUES('llm.background.enabled', ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                               arguments: [on ? "true" : "false"])
                // Point de départ : seules les sessions qui bougent après l'activation sont prises (pas d'arriéré).
                if on, try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key='llm.background.since'") == nil {
                    try db.execute(sql: "INSERT INTO settings(key, value) VALUES('llm.background.since', ?)", arguments: ["\(nowMs())"])
                }
            }
            d.server.notifyChanged(["settings"])
            return ["enabled": .bool(on)]
        }
        s.register("llm.config.set") { p in
            // Réglages simples du moteur : URL du fournisseur compatible OpenAI, chemin du binaire claude.
            var done: [String: JSONValue] = [:]
            try d.db.write { db in
                for (param, key) in [("openai_base_url", "llm.openai.base_url"), ("claude_path", "llm.claude_path")] {
                    guard let v = p?[param] else { continue }
                    if let str = v.stringValue, !str.trimmingCharacters(in: .whitespaces).isEmpty {
                        let raw = String(decoding: try JSONEncoder().encode(str.trimmingCharacters(in: .whitespaces)), as: UTF8.self)
                        try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                                       arguments: [key, raw])
                    } else {
                        try db.execute(sql: "DELETE FROM settings WHERE key=?", arguments: [key])
                    }
                    done[param] = v
                }
            }
            d.server.notifyChanged(["settings"])
            return .object(done)
        }
        s.register("llm.key.set") { p in
            guard let prov = p?["provider"]?.stringValue, let kind = ProviderKind(rawValue: prov) else { throw AgtError.invalid("provider attendu") }
            let key = p?["key"]?.stringValue ?? ""
            try wrap { key.isEmpty ? try engine.keys.deleteKey(for: kind.rawValue) : try engine.keys.setKey(key, for: kind.rawValue) }
            AgtLog.shared.info("clé \(kind.rawValue) \(key.isEmpty ? "retirée du" : "rangée dans le") trousseau")
            d.server.notifyChanged(["settings"])
            return ["provider": .string(prov), "configured": .bool(engine.keys.hasKey(for: kind.rawValue))]
        }
        s.register("project.policy.set") { p in
            guard let proj = p?["project"]?.stringValue else { throw AgtError.invalid("project attendu (chemin)") }
            let cwd = normalizeCwd(proj)
            let providers = p?["providers"]
            let pid = try d.db.write { db -> Int64 in
                guard let pid = try Int64.fetchOne(db, sql: "SELECT id FROM projects WHERE cwd=?", arguments: [cwd]) else {
                    throw AgtError.notFound("projet \(cwd) inconnu")
                }
                if let list = providers?.arrayValue {
                    let names = list.compactMap(\.stringValue)
                    for n in names where ProviderKind(rawValue: n) == nil { throw AgtError.invalid("fournisseur inconnu : \(n)") }
                    try db.execute(sql: "INSERT INTO project_policies(project_id, allowed_providers) VALUES(?, ?) ON CONFLICT(project_id) DO UPDATE SET allowed_providers=excluded.allowed_providers",
                                   arguments: [pid, String(decoding: try JSONEncoder().encode(names), as: UTF8.self)])
                } else {
                    try db.execute(sql: "DELETE FROM project_policies WHERE project_id=?", arguments: [pid])
                }
                return pid
            }
            d.server.notifyChanged(["project_policies"])
            return ["project": .string(cwd), "id": .int(pid), "providers": providers ?? .null]
        }
    }

    /// Les échecs du moteur deviennent des refus lisibles côté client.
    @discardableResult
    static func wrap<T>(_ f: () throws -> T) throws -> T {
        do { return try f() } catch let e as LLMFailure { throw AgtError.refused(e.message) }
    }
}

/// Recherches par le modèle en cours, par identifiant d'appelant.
final class RunningSearches: @unchecked Sendable {
    private let lock = NSLock()
    private var byID: [String: LLMCancel] = [:]

    func start(_ id: String) -> LLMCancel {
        let c = LLMCancel()
        lock.lock(); byID[id] = c; lock.unlock()
        return c
    }

    func end(_ id: String) {
        lock.lock(); byID[id] = nil; lock.unlock()
    }

    func cancel(_ id: String) -> Bool {
        lock.lock(); let c = byID[id]; lock.unlock()
        c?.cancel()
        return c != nil
    }
}

let runningSearches = RunningSearches()
