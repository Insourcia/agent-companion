import AgtCore
import ArgumentParser
import Foundation
import GRDB

/// Multiple Claude accounts (multi-account spec): one profile per account, shared configuration, profile choice.
struct ProfilesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "profiles",
        abstract: L("Claude Code profiles: one per account, shared configuration, choice of the profile for new sessions."),
        subcommands: [ProfilesListCommand.self, ProfilesAddCommand.self, ProfilesShareCommand.self, ProfilesPickCommand.self, ProfilesPinCommand.self],
        defaultSubcommand: ProfilesListCommand.self)
}

/// Profile designated by its label, its directory or its number.
func resolveProfile(_ s: String) -> (id: Int64, label: String, dir: String) {
    let rows = (try? openReadOnly().read { try ProfileRow.fetchAll($0) }) ?? []
    let norm = AgentPathNorm.expand(s)
    if let r = rows.first(where: { $0.displayLabel == s || $0.label == s || $0.configDir == norm || String($0.id) == s
        || ($0.configDir as NSString).lastPathComponent == s || ($0.configDir as NSString).lastPathComponent == ".\(s)" }) {
        return (r.id, r.displayLabel, r.configDir)
    }
    fail(L(format: "unknown profile %@ (agco profiles for the list)", s), code: Exit.error)
}

enum AgentPathNorm {
    static func expand(_ s: String) -> String { ((s as NSString).expandingTildeInPath as NSString).standardizingPath }
}

struct ProfilesListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: L("Profiles, the account of each, pinned profile."))
    @OptionGroup var opts: JSONOption
    func run() throws {
        let db = openReadOnly()
        let (rows, pinned, switches) = try db.read { db -> ([ProfileRow], String?, [Int64: [(uuid: String, email: String?)]]) in
            let rows = try ProfileRow.fetchAll(db)
            var others: [Int64: [(uuid: String, email: String?)]] = [:]
            for r in rows { others[r.id] = (try? AccountSwitch.others(db, profileID: r.id)) ?? [] }
            return (rows, try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key='profiles.pinned'"), others)
        }
        if opts.json { emitJSON("profiles", rows); return }
        for r in rows where r.agent == "claude-code" {
            let twins = rows.filter { $0.id != r.id && $0.accountUUID != nil && $0.accountUUID == r.accountUUID }.map(\.displayLabel)
            var line = "\(r.enabled ? "●" : "○") \(r.displayLabel.padding(toLength: 14, withPad: " ", startingAt: 0)) \(r.configDir)"
            if let e = r.accountEmail { line += "  \(e)" } else if r.accountUUID == nil { line += "  (" + L("not signed in yet") + ")" }
            if !twins.isEmpty { line += "  · " + L(format: "same account as %@", twins.joined(separator: ", ")) }
            if pinned == String(r.id) { line += "  📌" }
            print(line)
            // Accounts seen before a `/login` to another one: one directory per account is better.
            let seen = (switches[r.id] ?? []).filter { o in !rows.contains { $0.id != r.id && $0.accountUUID == o.uuid } }
            if !seen.isEmpty {
                print("    " + L(format: "this folder has also seen %@: agco profiles add <name> --share-from %@ to give it its own folder",
                                     seen.map { $0.email ?? L(format: "account %@", String($0.uuid.prefix(8))) }.joined(separator: ", "), r.displayLabel))
            }
        }
    }
}

struct ProfilesAddCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "add",
        abstract: L("Add a Claude account: create ~/.claude-<name>, share the configuration, open a tab to sign in."))
    @Argument(help: ArgumentHelp(L("Profile name (folder ~/.claude-<name>)."))) var name: String
    @Option(name: .customLong("share-from"), help: ArgumentHelp(L("Profile whose configuration to share (skills, CLAUDE.md, agents, commands, memory, MCP servers)."))) var shareFrom: String?
    @Flag(name: .customLong("no-open"), help: ArgumentHelp(L("Do not open a tab: only show the sign-in command."))) var noOpen = false
    @OptionGroup var opts: JSONOption
    func run() throws {
        var params: [String: JSONValue] = ["name": .string(name), "open": .bool(!noOpen), "local_ok": true]
        if let shareFrom { params["share_from"] = .int(resolveProfile(shareFrom).id) }
        let r = daemonCall("profiles.add", .object(params))
        runHandoffs(r)
        if opts.json { printJSON(r); return }
        print(L(format: "profile %@ created: %@", r["label"]?.stringValue ?? name, r["config_dir"]?.stringValue ?? ""))
        if let s = r["shared"], s != .null { printShare(s) }
        print(noOpen ? L(format: "sign in: %@", r["login_command"]?.stringValue ?? "")
                     : L("tab open: sign in with the other account when Claude Code offers it."))
    }
}

func printShare(_ s: JSONValue) {
    let list: (String) -> String = { k in (s[k]?.stringArray ?? []).joined(separator: ", ") }
    if !list("linked").isEmpty { print("  " + L(format: "linked: %@", list("linked"))) }
    if !list("already").isEmpty { print("  " + L(format: "already shared: %@", list("already"))) }
    if !list("skipped").isEmpty { print("  " + L(format: "left as is (different on both sides): %@", list("skipped"))) }
    if s["settings_copied"]?.boolValue == true { print("  " + L("settings.json copied")) }
    if !list("mcp_added").isEmpty { print("  " + L(format: "MCP servers added: %@", list("mcp_added"))) }
    if !list("memory_linked").isEmpty { print("  " + L(format: "shared memory: %lld project(s)", (s["memory_linked"]?.stringArray ?? []).count)) }
}

struct ProfilesShareCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "share",
        abstract: L("Share the configuration of one profile with another, without overwriting anything."))
    @Argument(help: ArgumentHelp(L("Source profile."))) var from: String
    @Argument(help: ArgumentHelp(L("Target profile."))) var to: String
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("profiles.share", ["from": .int(resolveProfile(from).id), "to": .int(resolveProfile(to).id)])
        if opts.json { printJSON(r); return }
        print("\(r["from"]?.stringValue ?? from) → \(r["to"]?.stringValue ?? to)")
        if let rep = r["report"] { printShare(rep) }
        if let m = r["mcp_skipped"]?.stringValue { print("  \(m)") }
    }
}

struct ProfilesPickCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "pick",
        abstract: L("Profile for a new session: the pinned one, otherwise the one with the most headroom."))
    @Flag(name: .long, help: ArgumentHelp(L("Only print the folder (shell claude function); nothing if the app does not know."))) var quiet = false
    @Option(name: .long, help: ArgumentHelp(L("Resumed session: the profile that holds its transcript."))) var resume: String?
    @OptionGroup var opts: JSONOption
    func run() throws {
        let params: JSONValue = .object(resume.map { ["resume": .string($0)] } ?? [:])
        if quiet {
            // Called on every claude launch: never an error displayed, never a wait on a missing daemon.
            guard let r = try? AgtClient().call("profiles.pick", params), let dir = r["config_dir"]?.stringValue else { return }
            print(dir)
            return
        }
        let r = daemonCall("profiles.pick", params)
        if opts.json { printJSON(r); return }
        guard let dir = r["config_dir"]?.stringValue else { print(L("no profile with a recent reading: claude will start on ~/.claude")); return }
        print("\(r["label"]?.stringValue ?? "?") (\(dir))\(" · " + (r["resume"]?.boolValue == true ? L("holds this session") : r["pinned"]?.boolValue == true ? L("pinned profile") : L("most headroom")))")
    }
}

struct ProfilesPinCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "pin",
        abstract: L("Pin the profile for new sessions, or go back to the automatic choice (--auto)."))
    @Argument(help: ArgumentHelp(L("Profile to pin."))) var profile: String?
    @Flag(name: .long, help: ArgumentHelp(L("Automatic choice: the profile with the most headroom."))) var auto = false
    func run() throws {
        guard auto != (profile != nil) else { fail(L("specify a profile or --auto"), code: ExitCode.validationFailure.rawValue) }
        let p = profile.map(resolveProfile)
        _ = daemonCall("profiles.pin", p.map { ["id": .int($0.id)] } ?? .object([:]))
        print(p.map { "📌 " + L(format: "new sessions on %@", $0.label) } ?? L("automatic choice: the profile with the most headroom"))
    }
}

/// The shell's `claude` function: picks the profile before launching Claude Code (multi-account spec, step 4).
struct ShellCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "shell",
        abstract: L("Shell claude function: asks the app which profile to use before starting Claude Code."),
        subcommands: [ShellStatusCommand.self, ShellInstallCommand.self, ShellUninstallCommand.self], defaultSubcommand: ShellStatusCommand.self)
}

func agcoPath() -> String {
    URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath().path
}

struct ShellStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: L("Whether the function is installed."))
    func run() throws {
        let rc = ShellHook.rcFile(home: NSHomeDirectory())
        print(ShellHook.installed(rc: rc) ? L(format: "installed in %@", rc) : L("not installed (agco shell install)"))
    }
}

struct ShellInstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "install", abstract: L("Add the claude function to the shell startup file."))
    @Flag(name: .long, help: ArgumentHelp(L("Replace a claude command already defined in the file."))) var force = false
    func run() throws {
        let rc = ShellHook.rcFile(home: NSHomeDirectory())
        let changed: Bool
        do { changed = try ShellHook.install(rc: rc, agco: agcoPath(), force: force) }
        catch let c as ShellHook.Conflict { fail("\(c) " + L("To replace it anyway: agco shell install --force"), code: 1) }
        print(changed ? L(format: "claude function added to %1$@: open a new terminal (or source %1$@)", rc) : L(format: "already up to date in %@", rc))
    }
}

struct ShellUninstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "uninstall", abstract: L("Remove the claude function."))
    func run() throws {
        let rc = ShellHook.rcFile(home: NSHomeDirectory())
        print(try ShellHook.uninstall(rc: rc) ? L(format: "claude function removed from %@", rc) : L(format: "nothing to remove in %@", rc))
    }
}
