import AgtCore
import AgtLLM
import ArgumentParser
import Foundation
import GRDB

/// Identifiant ou préfixe unique, avec les codes de sortie du ticket 18.
func resolveArg(_ db: DatabaseQueue, _ s: String) -> String {
    do { return try db.read { try Queries.resolveSession($0, s) } } catch let e as Queries.Resolve {
        if case .ambiguous = e { fail(e.description, code: Exit.error) }
        fail(e.description, code: Exit.notFound)
    } catch { fail("\(error)", code: Exit.error) }
}

// Jalon 4 (ticket 19) : textes à deux couches, points ouverts, analyses, tâches, réglages du moteur.

/// Appel long (analyse attendue) : le délai de réponse de la socket suit la tâche.
func daemonCallLong(_ method: String, _ params: JSONValue) -> JSONValue {
    do {
        return try AgtClient().call(method, params, timeout: 1800)
    } catch AgtClient.Failure.unreachable {
        fail("le démon ne répond pas (\(AgtPaths().socket.path))", code: Exit.unreachable)
    } catch AgtClient.Failure.remote(let e) {
        fail(e.message, code: e.code == "introuvable" ? Exit.notFound : Exit.error)
    } catch {
        fail("\(error)", code: Exit.error)
    }
}

struct EditCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "edit", abstract: "Modifie un texte de la session (couche utilisateur), ou revient au texte généré.")
    @OptionGroup var ref: SessionRef
    @Option(name: .customLong("title"), help: "Titre.") var title: String?
    @Option(help: "Journal.") var journal: String?
    @Option(name: .customLong("summary"), help: "Résumé.") var summary: String?
    @Option(help: "Notes.") var notes: String?
    @Option(help: "Étiquettes, séparées par des virgules.") var tags: String?
    @Option(help: "Revenir à la version générée : title, journal, summary, notes ou tags.") var revert: String?
    @OptionGroup var opts: JSONOption

    static let fieldNames = ["title": "titre", "journal": "journal", "summary": "resume", "notes": "notes", "tags": "etiquettes"]

    func run() throws {
        let id = ref.resolve(openReadOnly())
        var results: [JSONValue] = []
        if let r = revert {
            guard let f = Self.fieldNames[r] ?? (TwoLayer.fields.contains(r) ? r : nil) else { fail("champ inconnu : \(r)", code: ExitCode.validationFailure.rawValue) }
            results.append(daemonCall("text.revert", ["id": .string(id), "field": .string(f)]))
        }
        for (f, v) in [("titre", title), ("journal", journal), ("resume", summary), ("notes", notes), ("etiquettes", tags)] {
            if let v { results.append(daemonCall("text.edit", ["id": .string(id), "field": .string(f), "value": .string(v)])) }
        }
        if results.isEmpty { fail("rien à faire : --title, --journal, --summary, --notes, --tags ou --revert", code: ExitCode.validationFailure.rawValue) }
        if opts.json { printJSON(["schema_version": .int(Int64(AgtSchema.version)), "changes": .array(results)]); return }
        for r in results {
            let what: String
            switch r["origin"]?.stringValue {
            case "utilisateur": what = "modifié par toi"
            case "claude": what = "nom écrit dans Claude Code (\(r["transcripts"]?.intValue ?? 0) transcript(s))"
            default: what = "version générée"
            }
            print("\(r["field"]?.stringValue ?? "?") : \(what)")
        }
    }
}

struct PointCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "point", abstract: "Points ouverts : add \"texte\", done <n>, undo <n>, delete <n> (n = rang affiché par agco show).")
    @OptionGroup var ref: SessionRef
    @Argument(help: "add, done, undo ou delete.") var action: String?
    @Argument(help: "Texte (add) ou rang du point.") var value: String?
    @OptionGroup var opts: JSONOption

    func run() throws {
        var ref = ref, action = action, value = value
        // Avec --self, le premier argument est l'action.
        if ref.current, let s = ref.session { value = action; action = s; ref.session = nil }
        let id = ref.resolve(openReadOnly())
        guard let action, let value else { fail("usage : agco point <session> add \"texte\" | done <n> | undo <n> | delete <n>", code: ExitCode.validationFailure.rawValue) }
        var p: [String: JSONValue] = ["id": .string(id), "action": .string(action)]
        if action == "add" { p["text"] = .string(value) } else {
            guard let n = Int64(value) else { fail("rang attendu : \(value)", code: ExitCode.validationFailure.rawValue) }
            p["index"] = .int(n)
        }
        let r = daemonCall("point.set", .object(p))
        if opts.json { printJSON(r); return }
        print("point \(action == "add" ? "ajouté" : action == "done" ? "coché" : action == "undo" ? "décoché" : "supprimé")")
    }
}

struct AnalyzeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "analyze",
        abstract: "Analyse par le moteur LLM : journal, titre, retrospective, rapport, nettoyage, dedup.",
        discussion: "journal, titre et retrospective visent une session ; rapport, nettoyage et dedup une sélection, ou les sessions de la période (--days).")
    @Argument(help: "journal, titre, retrospective, rapport, nettoyage ou dedup.") var type: String
    @Argument(help: "Sessions (identifiant ou préfixe).") var sessions: [String] = []
    @Flag(name: .customLong("self"), help: "Session courante.") var current = false
    @Option(help: "Période en jours, sans sélection (7 pour rapport, 30 sinon).") var days: Int?
    @Option(help: "Filtre de projet (sous-chaîne du chemin), sans sélection.") var project: String?
    @Option(help: "Fournisseur pour cette fois : openrouter, claude-p, anthropic, openai.") var provider: String?
    @Option(help: "Modèle pour cette fois.") var model: String?
    @Option(help: "Profil pour claude -p.") var profile: String?
    @Flag(name: .customLong("no-wait"), help: "Met en file et rend la main.") var noWait = false
    @Flag(name: .long, help: "Rétrospective : relit toute la session au lieu de compléter la précédente.") var full = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        let db = openReadOnly()
        var ids = sessions.map { resolveArg(db, $0) }
        if current {
            guard let c = currentSessionID(db) else { fail("session courante introuvable", code: Exit.notFound) }
            ids.append(c)
        }
        var p: [String: JSONValue] = ["type": .string(type), "ids": .array(ids.map { .string($0) }), "trigger": "cli", "wait": .bool(!noWait)]
        if let days { p["days"] = .int(Int64(days)) }
        if full { p["full"] = .bool(true) }
        if let project { p["project"] = .string(project) }
        if let provider { p["provider"] = .string(provider) }
        if let model { p["model"] = .string(model) }
        if let profile { p["profile"] = .string(profile) }
        let r = daemonCallLong("analyze.run", .object(p))
        if noWait {
            if opts.json { printJSON(r) } else { print("tâche en file (exécution \(r["run"]?.intValue ?? 0)) : agco tasks pour suivre") }
            return
        }
        guard r["ok"]?.boolValue == true else {
            if opts.json { printJSON(r) }
            fail("échec : \(r["failure"]?.stringValue ?? "?") (relancer : agco tasks retry \(r["run"]?.intValue ?? 0))", code: Exit.error)
        }
        let result = r["result"]?.intValue
        let row = try result.flatMap { id in try db.read { try Row.fetchOne($0, sql: "SELECT body_markdown, data FROM analysis_results WHERE id=?", arguments: [id]) } }
        if opts.json {
            var o: [String: JSONValue] = ["schema_version": .int(Int64(AgtSchema.version)), "run": r["run"] ?? .null]
            if type == "dedup" || type == "doublons" {
                o["groups"] = r["output"]?["groupes"] ?? .array([])
                o["proofs"] = r["output"]?["preuves"] ?? .array([])
            } else if let out = r["output"] { o["output"] = out }
            if let body: String = row?["body_markdown"] { o["markdown"] = .string(body) }
            if let result { o["result"] = .int(result) }
            printJSON(.object(o)); return
        }
        if let body: String = row?["body_markdown"] { print(body); return }
        if let o = r["output"] {
            if let t = o["titre"]?.stringValue { print(t) }
            if let s = o["resume"]?.stringValue { print("\n\(s)") }
            if let j = o["journal"]?.stringValue { print("\n\(j)") }
            let pts = o["points_ouverts"]?.stringArray ?? []
            if !pts.isEmpty { print("\nPOINTS OUVERTS"); pts.forEach { print("  - \($0)") } }
        }
    }
}

struct TasksCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "tasks", abstract: "Exécutions du moteur LLM (coût, tokens, replis).",
                                                    subcommands: [TasksListCommand.self, TasksRetryCommand.self], defaultSubcommand: TasksListCommand.self)
}

struct TasksListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "Dernières exécutions.")
    @Flag(help: "Seulement les tâches en échec (fin de chaîne).") var failed = false
    @Option(help: "Session (identifiant ou préfixe).") var session: String?
    @Option(help: "Nombre de lignes.") var limit = 30
    @OptionGroup var opts: JSONOption

    func run() throws {
        let db = openReadOnly()
        var sql = "SELECT r.*, (SELECT count(*) FROM llm_runs c WHERE c.fallback_of=r.id) AS children FROM llm_runs r WHERE 1"
        var args: [DatabaseValueConvertible] = []
        if let session { sql += " AND r.session_id=?"; args.append(resolveArg(db, session)) }
        if failed { sql += " AND r.status='echec' AND NOT EXISTS (SELECT 1 FROM llm_runs c WHERE c.fallback_of=r.id)" }
        sql += " ORDER BY r.id DESC LIMIT ?"
        args.append(limit)
        let rows = try db.read { try Row.fetchAll($0, sql: sql, arguments: StatementArguments(args)) }
        if opts.json {
            let list: [JSONValue] = rows.map { r in
                var o: [String: JSONValue] = [:]
                for k in ["id", "fallback_of", "tokens_in", "tokens_out", "duration_ms", "started_at", "finished_at", "input_messages"] {
                    if let v: Int64 = r[k] { o[k] = .int(v) }
                }
                for k in ["task_type", "session_id", "provider", "model", "prompt_version", "status", "failure_reason", "trigger"] {
                    if let v: String = r[k] { o[k] = .string(v) }
                }
                if let c: Double = r["cost_usd"] { o["cost_usd"] = .double(c) }
                o["truncated"] = .bool((r["truncated"] as Int?) == 1)
                return .object(o)
            }
            printJSON(["schema_version": .int(Int64(AgtSchema.version)), "runs": .array(list)]); return
        }
        if rows.isEmpty { print("aucune exécution"); return }
        for r in rows {
            let status: String = r["status"] ?? "?"
            let sym = status == "ok" ? "✓" : status == "echec" ? "✗" : "…"
            let cost = (r["cost_usd"] as Double?).map { String(format: "%.4f $", $0) } ?? "—"
            let tokens = "\(r["tokens_in"] as Int? ?? 0)+\(r["tokens_out"] as Int? ?? 0)"
            let sid = (r["session_id"] as String?).map { String($0.prefix(8)) } ?? "sélection"
            var line = "\(sym) \(pad(String(r["id"] as Int64), 5)) \(pad(r["task_type"] ?? "?", 13)) \(pad(sid, 9)) \(pad(r["provider"] ?? "—", 18)) \(pad(r["model"] ?? "—", 34)) \(pad(tokens, 12)) \(pad(cost, 10)) \(dateString(r["started_at"]))"
            if let f: Int64 = r["fallback_of"] { line += " · repli de \(f)" }
            print(line)
            if let reason: String = r["failure_reason"] { print("        \(reason)") }
        }
    }
}

struct TasksRetryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "retry", abstract: "Relance une tâche depuis le début de sa chaîne.")
    @Argument(help: "Identifiant d'exécution (agco tasks).") var runID: Int64
    func run() throws {
        let r = daemonCall("tasks.retry", ["run": .int(runID)])
        print("relancée : exécution \(r["run"]?.intValue ?? 0)")
    }
}

struct LLMCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "llm", abstract: "Réglages du moteur LLM : état, clés, routage, tâches de fond, politique des projets.",
        subcommands: [LLMStatusCommand.self, LLMKeyCommand.self, LLMProvidersCommand.self, LLMBackgroundCommand.self, LLMRouteCommand.self, LLMPolicyCommand.self],
        defaultSubcommand: LLMStatusCommand.self)
}

struct LLMStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Fournisseurs configurés et tâches de fond.")
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("llm.status")
        if opts.json { printJSON(r); return }
        let off = r["off"]?.stringArray ?? []
        let order = r["order"]?.stringArray.compactMap(ProviderKind.init(rawValue:)) ?? ProviderKind.allCases
        for (i, k) in order.enumerated() {
            let state = off.contains(k.rawValue) ? "coupé" : r[k.rawValue]?.boolValue == true ? "configuré" : "non configuré"
            print("\(i + 1). \(pad(k.label, 20)) \(state)")
        }
        print("profils pour claude -p : \(r["profiles"]?.stringArray.joined(separator: ", ") ?? "—")")
        print("journaux en fond : \(r["background"]?.boolValue == true ? "activés" : "désactivés")")
    }
}

struct LLMKeyCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "key", abstract: "Range la clé d'un fournisseur dans le trousseau (lue sur l'entrée standard).")
    @Argument(help: "openrouter, anthropic ou openai.") var provider: String
    @Flag(help: "Retire la clé.") var delete = false
    func run() throws {
        var key = ""
        if !delete {
            if isatty(0) != 0 { FileHandle.standardError.write("clé (entrée standard, puis Entrée) : ".data(using: .utf8)!) }
            key = (readLine(strippingNewline: true) ?? "").trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { fail("clé vide", code: ExitCode.validationFailure.rawValue) }
        }
        let r = daemonCall("llm.key.set", ["provider": .string(provider), "key": .string(key)])
        print("\(provider) : \(r["configured"]?.boolValue == true ? "clé rangée" : "sans clé")")
    }
}

struct LLMProvidersCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "providers",
        abstract: "Ordre d'essai des fournisseurs et fournisseurs coupés, pour toutes les tâches.",
        discussion: "Exemple : agco llm providers claude-p openrouter --off openrouter. Une chaîne réglée à la main (agco llm route) garde son ordre ; un fournisseur coupé n'est jamais appelé, sa clé reste au trousseau.")
    @Argument(help: "Fournisseurs dans l'ordre voulu : openrouter, claude-p, anthropic, openai. Les absents suivent.") var order: [String] = []
    @Option(parsing: .upToNextOption, help: "Fournisseurs à couper.") var off: [String] = []
    @Option(parsing: .upToNextOption, help: "Fournisseurs à rallumer.") var on: [String] = []
    func run() throws {
        let cur = daemonCall("llm.status")
        let newOrder = order.isEmpty ? (cur["order"]?.stringArray ?? []) : order
        var newOff = Set(cur["off"]?.stringArray ?? []).union(off)
        newOff.subtract(on)
        let r = daemonCall("llm.providers.set", ["order": .array(newOrder.map { .string($0) }), "off": .array(newOff.sorted().map { .string($0) })])
        let o = r["off"]?.stringArray ?? []
        for (i, p) in (r["order"]?.stringArray ?? []).enumerated() {
            print("\(i + 1). \(pad(ProviderKind(rawValue: p)?.label ?? p, 20)) \(o.contains(p) ? "coupé" : "")")
        }
    }
}

struct LLMBackgroundCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "background", abstract: "Journaux recalculés en fond : on ou off.")
    @Argument(help: "on ou off.") var state: String
    func run() throws {
        guard state == "on" || state == "off" else { fail("on ou off", code: ExitCode.validationFailure.rawValue) }
        _ = daemonCall("llm.background.set", ["enabled": .bool(state == "on")])
        print("journaux en fond : \(state == "on" ? "activés (sessions qui bougent à partir de maintenant)" : "désactivés")")
    }
}

struct LLMRouteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "route", abstract: "Affiche ou règle la chaîne de repli d'un type de tâche.")
    @Argument(help: "Type de tâche.") var type: String?
    @Option(help: "Chaîne : fournisseur:modèle[@profil], séparés par des virgules.") var chain: String?
    @Option(name: .customLong("max-tokens"), help: "Plafond estimé de tokens.") var maxTokens: Int?
    @Option(name: .customLong("max-cost"), help: "Plafond de coût en dollars.") var maxCost: Double?
    @Flag(help: "Revient au réglage par défaut.") var reset = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        if let type, chain != nil || maxTokens != nil || maxCost != nil || reset {
            var p: [String: JSONValue] = ["type": .string(type), "reset": .bool(reset)]
            if let chain {
                let links: [JSONValue] = chain.split(separator: ",").map { item in
                    let parts = item.split(separator: "@", maxSplits: 1)
                    let pm = parts[0].split(separator: ":", maxSplits: 1)
                    var o: [String: JSONValue] = ["provider": .string(String(pm[0])), "model": .string(pm.count > 1 ? String(pm[1]) : "")]
                    if parts.count > 1 { o["profile"] = .string(String(parts[1])) }
                    return .object(o)
                }
                p["chain"] = .array(links)
            }
            if let maxTokens { p["max_tokens"] = .int(Int64(maxTokens)) }
            if let maxCost { p["max_cost_usd"] = .double(maxCost) }
            _ = daemonCall("routing.set", .object(p))
        }
        let all = daemonCall("routing.get")
        if opts.json { printJSON(all); return }
        for t in TaskType.allCases where type == nil || type == t.rawValue {
            guard let r = all[t.rawValue] else { continue }
            let chain = (r["chain"]?.arrayValue ?? []).map { "\($0["provider"]?.stringValue ?? "?"):\($0["model"]?.stringValue ?? "?")\($0["profile"]?.stringValue.map { "@\($0)" } ?? "")" }
            print("\(pad(t.rawValue, 14)) \(chain.joined(separator: " → "))\(r["custom"]?.boolValue == true ? "" : "  (défaut)")")
        }
    }
}

struct LLMPolicyCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "policy", abstract: "Fournisseurs autorisés pour un projet.")
    @Argument(help: "Chemin du projet.") var project: String
    @Option(help: "Fournisseurs autorisés, séparés par des virgules.") var providers: String?
    @Flag(help: "Tous les fournisseurs (retire la règle).") var all = false
    func run() throws {
        guard providers != nil || all else { fail("--providers a,b ou --all", code: ExitCode.validationFailure.rawValue) }
        let list: JSONValue = all ? .null : .array(providers!.split(separator: ",").map { .string(String($0)) })
        let r = daemonCall("project.policy.set", ["project": .string(project), "providers": list])
        print("\(r["project"]?.stringValue ?? project) : \(all ? "tous les fournisseurs" : providers!)")
    }
}
