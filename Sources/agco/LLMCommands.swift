import AgtCore
import AgtLLM
import ArgumentParser
import Foundation
import GRDB

/// Unique identifier or prefix, with the exit codes from ticket 18.
func resolveArg(_ db: DatabaseQueue, _ s: String) -> String {
    do { return try db.read { try Queries.resolveSession($0, s) } } catch let e as Queries.Resolve {
        if case .ambiguous = e { fail(e.description, code: Exit.error) }
        fail(e.description, code: Exit.notFound)
    } catch { fail("\(error)", code: Exit.error) }
}

// Milestone 4 (ticket 19): two-layer texts, open points, analyses, tasks, engine settings.

/// Long call (analysis expected): the socket's response timeout follows the task.
func daemonCallLong(_ method: String, _ params: JSONValue) -> JSONValue {
    do {
        return try AgtClient().call(method, params, timeout: 1800)
    } catch AgtClient.Failure.unreachable {
        fail(L(format: "the daemon is not responding (%@)", AgtPaths().socket.path), code: Exit.unreachable)
    } catch AgtClient.Failure.remote(let e) {
        fail(e.message, code: e.code == "not_found" ? Exit.notFound : Exit.error)
    } catch {
        fail("\(error)", code: Exit.error)
    }
}

struct EditCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "edit", abstract: L("Edit a session text (user layer), or go back to the generated text."))
    @OptionGroup var ref: SessionRef
    @Option(name: .customLong("title"), help: ArgumentHelp(L("Title."))) var title: String?
    @Option(help: "Journal.") var journal: String?
    @Option(name: .customLong("summary"), help: ArgumentHelp(L("Summary."))) var summary: String?
    @Option(help: "Notes.") var notes: String?
    @Option(help: ArgumentHelp(L("Tags, separated by commas."))) var tags: String?
    @Option(help: ArgumentHelp(L("Go back to the generated version: title, journal, summary, notes or tags."))) var revert: String?
    @OptionGroup var opts: JSONOption

    /// Field names the command accepts: the stored ones, and the French ones used before v27.
    static let fieldNames = ["titre": "title", "resume": "summary", "etiquettes": "tags"]

    func run() throws {
        let id = ref.resolve(openReadOnly())
        var results: [JSONValue] = []
        if let r = revert {
            guard let f = Self.fieldNames[r] ?? (TwoLayer.fields.contains(r) ? r : nil) else { fail(L(format: "unknown field: %@", r), code: ExitCode.validationFailure.rawValue) }
            results.append(daemonCall("text.revert", ["id": .string(id), "field": .string(f)]))
        }
        for (f, v) in [("title", title), ("journal", journal), ("summary", summary), ("notes", notes), ("tags", tags)] {
            if let v { results.append(daemonCall("text.edit", ["id": .string(id), "field": .string(f), "value": .string(v)])) }
        }
        if results.isEmpty { fail(L("nothing to do: --title, --journal, --summary, --notes, --tags or --revert"), code: ExitCode.validationFailure.rawValue) }
        if opts.json { printJSON(["schema_version": .int(Int64(AgtSchema.version)), "changes": .array(results)]); return }
        for r in results {
            let what: String
            switch r["origin"]?.stringValue {
            case "utilisateur": what = L("edited by you")
            case "claude": what = L(format: "name written in Claude Code (%lld transcript(s))", r["transcripts"]?.intValue ?? 0)
            default: what = L("generated version")
            }
            let field = r["field"]?.stringValue ?? "?"
            print(L(format: "%@: %@", Self.fieldNames.first(where: { $0.value == field })?.key ?? field, what))
        }
    }
}

struct PointCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "point", abstract: L("Open items: list, add \"text\", done <n>, undo <n>, delete <n>."),
        discussion: L("<n> is the rank shown by agco show, which moves when the list is rewritten in the background; --id takes the number shown by list, which does not."))
    @OptionGroup var ref: SessionRef
    @Argument(help: ArgumentHelp(L("list (default), add, done, undo or delete."))) var action: String?
    @Argument(help: ArgumentHelp(L("Text (add) or rank of the item."))) var value: String?
    @Option(help: ArgumentHelp(L("Number of the item, as shown by list, instead of its rank."))) var id: Int64?
    @Flag(name: .long, help: ArgumentHelp(L("list: checked items too."))) var all = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        var ref = ref, action = action, value = value
        // With --self, the first argument is the action.
        if ref.current, let s = ref.session { value = action; action = s; ref.session = nil }
        let db = openReadOnly()
        let session = ref.resolve(db)
        guard let action, action != "list" else { return try list(db, session) }
        var p: [String: JSONValue] = ["id": .string(session), "action": .string(action)]
        if action != "add", let id {
            p["point"] = .int(id)
        } else {
            guard let value else { fail(L("usage: agco point <session> list | add \"text\" | done <n> | undo <n> | delete <n>"), code: ExitCode.validationFailure.rawValue) }
            if action == "add" { p["text"] = .string(value) } else {
                guard let n = Int64(value) else { fail(L(format: "rank expected: %@", value), code: ExitCode.validationFailure.rawValue) }
                p["index"] = .int(n)
            }
        }
        let r = daemonCall("point.set", .object(p))
        if opts.json { printJSON(r); return }
        print(action == "add" ? L("point added") : action == "done" ? L("point checked") : action == "undo" ? L("point unchecked") : L("point deleted"))
    }

    /// Items with their number, which a rewrite of the list does not move. Read from the database: works without the daemon.
    func list(_ db: DatabaseQueue, _ session: String) throws {
        let (points, readAt) = try db.read { (try Queries.openPoints($0, session: session), try Queries.openPointsReadAt($0, session: session)) }
        if opts.json {
            let shown = all ? points : points.filter { !$0.done }
            printJSON(["schema_version": 1, "session": .string(session), "read_at": readAt.map { .int($0) } ?? .null,
                       "points": .array(try shown.map { try JSONValue.from($0) })])
            return
        }
        print(OpenItems.listing(points, readAt: readAt, all: all))
    }
}

struct AnalyzeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "analyze",
        abstract: L("Analysis by the LLM engine: journal, title, retrospective, report, cleanup, dedup."),
        discussion: L("journal, title and retrospective target a session; report, cleanup and dedup a selection, or the sessions of the period (--days)."))
    @Argument(help: ArgumentHelp(L("journal, title, retrospective, report, cleanup or dedup."))) var type: String
    @Argument(help: ArgumentHelp(L("Sessions (ID or prefix)."))) var sessions: [String] = []
    @Flag(name: .customLong("self"), help: ArgumentHelp(L("Current session."))) var current = false
    @Option(help: ArgumentHelp(L("Period in days, without a selection (7 for rapport, 30 otherwise)."))) var days: Int?
    @Option(help: ArgumentHelp(L("Project filter (substring of the path), without a selection."))) var project: String?
    @Option(help: ArgumentHelp(L("Provider for this time: openrouter, claude-p, anthropic, openai."))) var provider: String?
    @Option(help: ArgumentHelp(L("Model for this time."))) var model: String?
    @Option(help: ArgumentHelp(L("Profile for claude -p."))) var profile: String?
    @Flag(name: .customLong("no-wait"), help: ArgumentHelp(L("Queue it and return."))) var noWait = false
    @Flag(name: .long, help: ArgumentHelp(L("Retrospective: reread the whole session instead of completing the previous one."))) var full = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        let db = openReadOnly()
        var ids = sessions.map { resolveArg(db, $0) }
        if current {
            guard let c = currentSessionID(db) else { fail(L("current session not found"), code: Exit.notFound) }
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
            if opts.json { printJSON(r) } else { print(L(format: "task queued (run %lld): agco tasks to follow it", r["run"]?.intValue ?? 0)) }
            return
        }
        guard r["ok"]?.boolValue == true else {
            if opts.json { printJSON(r) }
            fail(L(format: "failed: %@ (retry: agco tasks retry %lld)", r["failure"]?.stringValue ?? "?", r["run"]?.intValue ?? 0), code: Exit.error)
        }
        let result = r["result"]?.intValue
        let row = try result.flatMap { id in try db.read { try Row.fetchOne($0, sql: "SELECT body_markdown, data FROM analysis_results WHERE id=?", arguments: [id]) } }
        if opts.json {
            var o: [String: JSONValue] = ["schema_version": .int(Int64(AgtSchema.version)), "run": r["run"] ?? .null]
            if TaskType(parsing: type) == .duplicates {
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
            if !pts.isEmpty { print(L("\nOPEN POINTS")); pts.forEach { print("  - \($0)") } }
        }
    }
}

struct TasksCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "tasks", abstract: L("LLM engine runs (cost, tokens, fallbacks)."),
                                                    subcommands: [TasksListCommand.self, TasksRetryCommand.self], defaultSubcommand: TasksListCommand.self)
}

struct TasksListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: L("Latest runs."))
    @Flag(help: ArgumentHelp(L("Only failed tasks (end of chain)."))) var failed = false
    @Option(help: ArgumentHelp(L("Session (ID or prefix)."))) var session: String?
    @Option(help: ArgumentHelp(L("Number of lines."))) var limit = 30
    @OptionGroup var opts: JSONOption

    func run() throws {
        let db = openReadOnly()
        var sql = "SELECT r.*, (SELECT count(*) FROM llm_runs c WHERE c.fallback_of=r.id) AS children FROM llm_runs r WHERE 1"
        var args: [DatabaseValueConvertible] = []
        if let session { sql += " AND r.session_id=?"; args.append(resolveArg(db, session)) }
        if failed { sql += " AND r.status='failed' AND NOT EXISTS (SELECT 1 FROM llm_runs c WHERE c.fallback_of=r.id)" }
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
        if rows.isEmpty { print(L("no runs")); return }
        for r in rows {
            let status: String = r["status"] ?? "?"
            let sym = status == "ok" ? "✓" : status == "failed" ? "✗" : "…"
            let cost = (r["cost_usd"] as Double?).map { String(format: "%.4f $", $0) } ?? "—"
            let tokens = "\(r["tokens_in"] as Int? ?? 0)+\(r["tokens_out"] as Int? ?? 0)"
            let sid = (r["session_id"] as String?).map { String($0.prefix(8)) } ?? L("selection")
            var line = "\(sym) \(pad(String(r["id"] as Int64), 5)) \(pad(r["task_type"] ?? "?", 13)) \(pad(sid, 9)) \(pad(r["provider"] ?? "—", 18)) \(pad(r["model"] ?? "—", 34)) \(pad(tokens, 12)) \(pad(cost, 10)) \(dateString(r["started_at"]))"
            if let f: Int64 = r["fallback_of"] { line += L(format: " · fallback of %lld", f) }
            print(line)
            if let reason: String = r["failure_reason"] { print("        \(reason)") }
        }
    }
}

struct TasksRetryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "retry", abstract: L("Retry a task from the start of its chain."))
    @Argument(help: ArgumentHelp(L("Run ID (agco tasks)."))) var runID: Int64
    func run() throws {
        let r = daemonCall("tasks.retry", ["run": .int(runID)])
        print(L(format: "retried: run %lld", r["run"]?.intValue ?? 0))
    }
}

struct LLMCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "llm", abstract: L("LLM engine settings: state, keys, routing, background tasks, project policy."),
        subcommands: [LLMStatusCommand.self, LLMKeyCommand.self, LLMProvidersCommand.self, LLMBackgroundCommand.self, LLMRouteCommand.self, LLMPolicyCommand.self],
        defaultSubcommand: LLMStatusCommand.self)
}

struct LLMStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: L("Configured providers and background tasks."))
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("llm.status")
        if opts.json { printJSON(r); return }
        let off = r["off"]?.stringArray ?? []
        let order = r["order"]?.stringArray.compactMap(ProviderKind.init(rawValue:)) ?? ProviderKind.allCases
        for (i, k) in order.enumerated() {
            let state = off.contains(k.rawValue) ? L("off") : r[k.rawValue]?.boolValue == true ? L("configured") : L("not configured")
            print("\(i + 1). \(pad(k.label, 20)) \(state)")
        }
        print(L(format: "profiles for claude -p: %@", r["profiles"]?.stringArray.joined(separator: ", ") ?? "—"))
        print(r["background"]?.boolValue == true ? L("background journals: on") : L("background journals: off"))
    }
}

struct LLMKeyCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "key", abstract: L("Store a provider key in the keychain (read from standard input)."))
    @Argument(help: ArgumentHelp(L("openrouter, anthropic or openai."))) var provider: String
    @Flag(help: ArgumentHelp(L("Remove the key."))) var delete = false
    func run() throws {
        var key = ""
        if !delete {
            if isatty(0) != 0 { FileHandle.standardError.write(L("key (standard input, then Return): ").data(using: .utf8)!) }
            key = (readLine(strippingNewline: true) ?? "").trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { fail(L("empty key"), code: ExitCode.validationFailure.rawValue) }
        }
        let r = daemonCall("llm.key.set", ["provider": .string(provider), "key": .string(key)])
        print(L(format: "%@: %@", provider, r["configured"]?.boolValue == true ? L("key stored") : L("no key")))
    }
}

struct LLMProvidersCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "providers",
        abstract: L("Order in which providers are tried, and providers turned off, for all tasks."),
        discussion: L("Example: agco llm providers claude-p openrouter --off openrouter. A chain set by hand (agco llm route) keeps its order; a provider turned off is never called, its key stays in the keychain."))
    @Argument(help: ArgumentHelp(L("Providers in the wanted order: openrouter, claude-p, anthropic, openai. Missing ones follow."))) var order: [String] = []
    @Option(parsing: .upToNextOption, help: ArgumentHelp(L("Providers to turn off."))) var off: [String] = []
    @Option(parsing: .upToNextOption, help: ArgumentHelp(L("Providers to turn back on."))) var on: [String] = []
    func run() throws {
        let cur = daemonCall("llm.status")
        let newOrder = order.isEmpty ? (cur["order"]?.stringArray ?? []) : order
        var newOff = Set(cur["off"]?.stringArray ?? []).union(off)
        newOff.subtract(on)
        let r = daemonCall("llm.providers.set", ["order": .array(newOrder.map { .string($0) }), "off": .array(newOff.sorted().map { .string($0) })])
        let o = r["off"]?.stringArray ?? []
        for (i, p) in (r["order"]?.stringArray ?? []).enumerated() {
            print("\(i + 1). \(pad(ProviderKind(rawValue: p)?.label ?? p, 20)) \(o.contains(p) ? L("off") : "")")
        }
    }
}

struct LLMBackgroundCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "background", abstract: L("Journals recomputed in the background: on or off."))
    @Argument(help: ArgumentHelp(L("on or off."))) var state: String
    func run() throws {
        guard state == "on" || state == "off" else { fail(L("on or off"), code: ExitCode.validationFailure.rawValue) }
        _ = daemonCall("llm.background.set", ["enabled": .bool(state == "on")])
        print(state == "on" ? L("background journals: on (sessions that change from now on)") : L("background journals: off"))
    }
}

struct LLMRouteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "route", abstract: L("Show or set the fallback chain of a task type."))
    @Argument(help: ArgumentHelp(L("Task type."))) var type: String?
    @Option(help: ArgumentHelp(L("Chain: provider:model[@profile], separated by commas."))) var chain: String?
    @Option(name: .customLong("max-tokens"), help: ArgumentHelp(L("Estimated token cap."))) var maxTokens: Int?
    @Option(name: .customLong("max-cost"), help: ArgumentHelp(L("Cost cap in dollars."))) var maxCost: Double?
    @Flag(help: ArgumentHelp(L("Go back to the default setting."))) var reset = false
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
        for t in TaskType.allCases where type == nil || TaskType(parsing: type!) == t {
            guard let r = all[t.rawValue] else { continue }
            let chain = (r["chain"]?.arrayValue ?? []).map { "\($0["provider"]?.stringValue ?? "?"):\($0["model"]?.stringValue ?? "?")\($0["profile"]?.stringValue.map { "@\($0)" } ?? "")" }
            print("\(pad(t.rawValue, 14)) \(chain.joined(separator: " → "))\(r["custom"]?.boolValue == true ? "" : L("  (default)"))")
        }
    }
}

struct LLMPolicyCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "policy", abstract: L("Allowed providers for a project."))
    @Argument(help: ArgumentHelp(L("Project path."))) var project: String
    @Option(help: ArgumentHelp(L("Allowed providers, separated by commas."))) var providers: String?
    @Flag(help: ArgumentHelp(L("All providers (removes the rule)."))) var all = false
    func run() throws {
        guard providers != nil || all else { fail(L("--providers a,b or --all"), code: ExitCode.validationFailure.rawValue) }
        let list: JSONValue = all ? .null : .array(providers!.split(separator: ",").map { .string(String($0)) })
        let r = daemonCall("project.policy.set", ["project": .string(project), "providers": list])
        print(L(format: "%@: %@", r["project"]?.stringValue ?? project, all ? L("all providers") : providers!))
    }
}
