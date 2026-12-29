import AgtCore
import ArgumentParser
import Foundation

/// Post-v1: `agco costs`, `agco mcp`, `agco hooks`.
struct CostsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "costs",
        abstract: L("Cost per project over a period (session cost split pro rata to the period's tokens)."))
    @Option(name: .long, help: ArgumentHelp(L("Period in days."))) var days = 30
    @Option(name: .long, help: ArgumentHelp(L("Number of projects."))) var limit = 15
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("costs.projects", ["days": .int(Int64(days))])
        if opts.json { printJSON(r); return }
        let rows = (r.arrayValue ?? []).prefix(limit)
        let total = (r.arrayValue ?? []).compactMap { $0["costUSD"]?.doubleValue }.reduce(0, +)
        print(L(format: "Cost per project, last %lld days: $%@ total", days, String(format: "%.2f", total)))
        for p in rows {
            let name = (p["project"]?.stringValue.map { ($0 as NSString).lastPathComponent } ?? L("no project")).padding(toLength: 28, withPad: " ", startingAt: 0)
            let cost = p["costUSD"]?.doubleValue.map { String(format: "%9.2f $", $0) } ?? "        — "
            let tok = Double(p["tokens"]?.intValue ?? 0) / 1_000_000
            print("  \(name) \(cost)  \(String(format: "%8.1f", tok)) M tokens  \(p["sessions"]?.intValue ?? 0) sessions")
        }
    }
}

struct MCPCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mcp",
        abstract: L("MCP servers declared in the profiles and the projects, with their usage over 30 days (read-only)."),
        discussion: L("Env and header values are never shown: only their names."))
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("tools.mcp", .object([:]))
        if opts.json { printJSON(r); return }
        // A server declared identically in several profiles fits on one line.
        var seen: [String: [String]] = [:]
        var order: [JSONValue] = []
        for s in r["servers"]?.arrayValue ?? [] {
            let k = [s["name"], s["transport"], s["target"]].map { $0?.stringValue ?? "" }.joined(separator: "|")
            if seen[k] == nil { order.append(s) }
            let place = s["scope"]?.stringValue == "utilisateur" ? (s["profile"]?.stringValue ?? "?")
                : s["scope"]?.stringValue == "fichier" ? L(format: "repo %@", (s["project"]?.stringValue as NSString?)?.lastPathComponent ?? "?")
                : L(format: "project %@", (s["project"]?.stringValue as NSString?)?.lastPathComponent ?? "?")
            if seen[k]?.contains(place) != true { seen[k, default: []].append(place) }
        }
        for s in order {
            let k = [s["name"], s["transport"], s["target"]].map { $0?.stringValue ?? "" }.joined(separator: "|")
            let calls = s["calls30d"]?.intValue ?? 0
            let used = calls > 0 ? L(format: "%lld call%@ in 30 days, last %@", calls, calls > 1 ? "s" : "", formatAgo(s["lastUsedAt"]?.intValue ?? 0)) : L("unused for 30 d")
            print("\(s["name"]?.stringValue ?? "?") · \(s["transport"]?.stringValue ?? "?") · \(seen[k]!.joined(separator: ", ")) · \(used)")
            print("  \(String((s["target"]?.stringValue ?? "").prefix(110)))")
            var secrets: [String] = []
            let env = s["envKeys"]?.stringArray ?? [], headers = s["headerKeys"]?.stringArray ?? []
            if !env.isEmpty { secrets.append(L(format: "env: %@", env.joined(separator: ", "))) }
            if !headers.isEmpty { secrets.append(L(format: "headers: %@", headers.joined(separator: ", "))) }
            if s["headersHelper"]?.boolValue == true { secrets.append(L("headers via headersHelper")) }
            if !secrets.isEmpty { print("  \(secrets.joined(separator: " · "))") }
        }
        let und = r["undeclared"]?.arrayValue ?? []
        if !und.isEmpty {
            print("\n" + L("Called without a declaration in the profiles (plugins, connectors):"))
            for u in und { print("  \(u["name"]?.stringValue ?? "?") · " + L(format: "%lld calls in 30 days", u["calls_30d"]?.intValue ?? 0)) }
        }
    }
}

struct HooksCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "hooks",
        abstract: L("Profile hooks: list, add, remove (settings.json, copy settings.json.agt-bak before the first write)."),
        subcommands: [HooksListCommand.self, HooksAddCommand.self, HooksRemoveCommand.self], defaultSubcommand: HooksListCommand.self)
}

func hookProfileDir(_ label: String) -> String {
    let r = daemonCall("quota.status", .object([:]))
    for p in r.arrayValue ?? [] where p["label"]?.stringValue == label || p["config_dir"]?.stringValue == label {
        return p["config_dir"]?.stringValue ?? label
    }
    fail(L(format: "unknown profile %@", label), code: Exit.notFound)
}

struct HooksListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: L("Hooks of each profile, by event."))
    @Option(name: .long, help: ArgumentHelp(L("Only this profile."))) var profile: String?
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("tools.hooks", .object([:]))
        if opts.json { printJSON(r); return }
        var last = ""
        for h in r["hooks"]?.arrayValue ?? [] {
            let prof = h["profile"]?.stringValue ?? "?"
            if let profile, profile != prof { continue }
            if prof != last { print("== \(prof)"); last = prof }
            let m = h["matcher"]?.stringValue.map { " [\($0)]" } ?? ""
            print("  " + L(format: "%@: %@", "\(h["event"]?.stringValue ?? "?")\(m) #\(h["group"]?.intValue ?? 0).\(h["index"]?.intValue ?? 0)",
                           String((h["command"]?.stringValue ?? h["type"]?.stringValue ?? "").prefix(120))))
        }
    }
}

struct HooksAddCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "add", abstract: L("Adds a command to an event."))
    @Option(name: .long, help: ArgumentHelp(L("Profile (claude-2, or path)."))) var profile: String
    @Option(name: .long, help: ArgumentHelp(L("Event (SessionStart, PreToolUse…)."))) var event: String
    @Option(name: .long, help: ArgumentHelp(L("Filter (tool for PreToolUse, startup|resume for SessionStart…)."))) var matcher: String?
    @Option(name: .long, help: ArgumentHelp(L("Command."))) var command: String
    @Option(name: .long, help: ArgumentHelp(L("Timeout in seconds."))) var timeout: Int?
    @Flag(name: .long, help: ArgumentHelp(L("No confirmation."))) var yes = false
    func run() throws {
        let dir = hookProfileDir(profile)
        if !yes {
            guard isatty(0) != 0 else { fail(L("confirmation required: --yes outside a terminal"), code: ExitCode.validationFailure.rawValue) }
            FileHandle.standardError.write(L(format: "Add to %@/settings.json: %@%@ → %@? (y/N) ", dir, event, matcher.map { " [\($0)]" } ?? "", command).data(using: .utf8)!)
            guard let a = readLine()?.lowercased(), ["o", "oui", "y", "yes"].contains(a) else { print(L("nothing was changed")); return }
        }
        var p: [String: JSONValue] = ["config_dir": .string(dir), "event": .string(event), "command": .string(command)]
        if let matcher { p["matcher"] = .string(matcher) }
        if let timeout { p["timeout"] = .int(Int64(timeout)) }
        _ = daemonCall("tools.hooks.add", .object(p))
        print(L(format: "hook added: %@ in %@/settings.json", event, dir))
    }
}

struct HooksRemoveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "remove", abstract: L("Removes hook #group.index shown by agco hooks."))
    @Option(name: .long, help: ArgumentHelp(L("Profile."))) var profile: String
    @Option(name: .long, help: ArgumentHelp(L("Event."))) var event: String
    @Argument(help: ArgumentHelp(L("Position group.index, for example 2.0."))) var position: String
    @Flag(name: .long, help: ArgumentHelp(L("No confirmation."))) var yes = false
    func run() throws {
        let dir = hookProfileDir(profile)
        let parts = position.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 2 else { fail(L("position expected: group.index (e.g. 2.0)"), code: ExitCode.validationFailure.rawValue) }
        let r = daemonCall("tools.hooks", .object([:]))
        guard let h = r["hooks"]?.arrayValue?.first(where: { $0["configDir"]?.stringValue == dir && $0["event"]?.stringValue == event
                && $0["group"]?.intValue == Int64(parts[0]) && $0["index"]?.intValue == Int64(parts[1]) }) else {
            fail(L(format: "hook %@ #%@ not found", event, position), code: Exit.notFound)
        }
        let cmd = h["command"]?.stringValue
        if !yes {
            guard isatty(0) != 0 else { fail(L("confirmation required: --yes outside a terminal"), code: ExitCode.validationFailure.rawValue) }
            FileHandle.standardError.write(L(format: "Remove from %@/settings.json: %@ → %@? (y/N) ", dir, event, cmd ?? "?").data(using: .utf8)!)
            guard let a = readLine()?.lowercased(), ["o", "oui", "y", "yes"].contains(a) else { print(L("nothing was changed")); return }
        }
        _ = daemonCall("tools.hooks.remove", ["config_dir": .string(dir), "event": .string(event), "group": .int(Int64(parts[0])),
                                              "index": .int(Int64(parts[1])), "command": cmd.map(JSONValue.string) ?? .null,
                                              "fingerprint": r["fingerprints"]?[dir] ?? .null])
        print(L(format: "hook removed: %@ #%@", event, position))
    }
}
