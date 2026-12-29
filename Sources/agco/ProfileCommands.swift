import AgtCore
import AgtQuota
import ArgumentParser
import Foundation
import GRDB

/// Multiple Claude accounts (multi-account spec): one profile per account, shared configuration, profile choice.
struct ProfilesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "profiles",
        abstract: L("Claude Code profiles: one per account, shared configuration, choice of the profile for new sessions."),
        subcommands: [ProfilesListCommand.self, ProfilesAddCommand.self, ProfilesShareCommand.self, ProfilesPickCommand.self, ProfilesPinCommand.self,
                      ProfilesRulesCommand.self, ProfilesRuleCommand.self, ProfilesLaunchCommand.self],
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
        abstract: L("Profile for a new session: --account, the session being resumed, the pinned profile, the folder rule, otherwise the most headroom."))
    @Flag(name: .long, help: ArgumentHelp(L("Only print the folder (shell claude function); nothing if the app does not know."))) var quiet = false
    @Flag(name: .long, help: ArgumentHelp(L("Output for the shell claude function: the folder on the first line, then the messages to show; exit code 4 when nothing must start."))) var shell = false
    @Option(name: .long, help: ArgumentHelp(L("Profile named on the command line (claude --account <name>): its label or its folder."))) var account: String?
    @Option(name: .long, help: ArgumentHelp(L("Resumed session: the profile that holds its transcript."))) var resume: String?
    @Flag(name: .customLong("continue"), help: ArgumentHelp(L("Continued session (claude --continue): the profile that holds the latest session of the folder."))) var continueLatest = false
    @Option(name: .long, help: ArgumentHelp(L("Folder where Claude Code starts, for the folder rules (default: the current folder)."))) var cwd: String?
    @OptionGroup var opts: JSONOption

    func run() throws {
        let here = cwd.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).path } ?? FileManager.default.currentDirectoryPath
        var params: [String: JSONValue] = ["cwd": .string(here)]
        if let account { params["account"] = .string(account) }
        if let resume { params["resume"] = .string(resume) }
        if continueLatest { params["continue"] = true }
        if quiet || shell { forShell(.object(params)) }
        let r = daemonCall("profiles.pick", .object(params))
        if opts.json { printJSON(r); return }
        guard let dir = r["config_dir"]?.stringValue else { print(L("no profile with a recent reading: claude will start on ~/.claude")); return }
        let reason = r["reason"]?.stringValue
            ?? (r["resume"]?.boolValue == true ? "resume" : r["pinned"]?.boolValue == true ? "pinned" : "headroom")
        let why = switch reason {
        case "account": L("named with --account")
        case "resume": L("holds this session")
        case "continue": L("holds the latest session of this folder")
        case "pinned": L("pinned profile")
        case "rule": L(format: "folder rule for %@", AccountSwitch.shorten(r["rule"]?.stringValue ?? ""))
        default: L("most headroom")
        }
        print("\(r["label"]?.stringValue ?? "?") (\(dir)) · \(why)")
        if let w = Self.limitWarning(r) { print(w) }
    }

    /// Called on every claude launch: never an error from agco itself, never a long wait on a daemon that does not
    /// answer. `--quiet` (block of version 1): the folder alone. `--shell`: the folder on the first line, then the
    /// messages for the terminal, and exit code `ShellHook.refusedCode` when nothing must start.
    func forShell(_ params: JSONValue) -> Never {
        var lines: [String] = []
        do {
            let r = try AgtClient().call("profiles.pick", params, timeout: 5)
            if account != nil && r["reason"] == nil {
                // A daemon from before --account ignores it: its choice would not be the one asked for.
                lines = [localAccount(account ?? "")]
            } else if let dir = r["config_dir"]?.stringValue {
                lines = [dir]
                if shell, let w = Self.limitWarning(r) { lines.append(w) }
            }
        } catch AgtClient.Failure.remote(let e) where account != nil && e.code == "not_found" {
            refuse("claude: " + e.message)
        } catch {
            if let account { lines = [localAccount(account)] }
        }
        if !lines.isEmpty { print(lines.joined(separator: "\n")) }
        Foundation.exit(0)
    }

    /// `--account` while the daemon does not answer: the name is looked up in the database, then as a
    /// `~/.claude-<name>` folder.
    func localAccount(_ name: String) -> String {
        let paths = AgtPaths()
        if FileManager.default.fileExists(atPath: paths.database.path), let db = try? AgtDatabase.openReader(paths: paths),
           let rows = try? db.read({ try ProfileRow.fetchAll($0) }) {
            let candidates = rows.filter { $0.agent == "claude-code" }
                .map { ProfilePicker.Candidate(id: $0.id, configDir: $0.configDir, label: $0.label, enabled: $0.enabled) }
            guard let c = ProfilePicker.named(name, in: candidates) else { refuse("claude: " + ProfilePicker.unknownAccountMessage(name, candidates)) }
            return c.configDir
        }
        var isDir: ObjCBool = false
        let dir = NSHomeDirectory() + "/.claude-" + name
        guard !name.isEmpty, !name.contains("/"), FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
            refuse(L(format: "claude: the account “%@” could not be found (Agent Companion is not answering): Claude Code was not started.", name))
        }
        return dir
    }

    func refuse(_ message: String) -> Never {
        if shell { print("\n" + message) }
        Foundation.exit(ShellHook.refusedCode)
    }

    /// Warning for a folder rule that starts on an account whose limit is reached.
    static func limitWarning(_ r: JSONValue) -> String? {
        guard let limit = r["limit"], let resets = limit["resets_at"]?.intValue, let rule = r["rule"]?.stringValue else { return nil }
        return ProfilePicker.limitWarning(account: r["label"]?.stringValue ?? "?", window: limit["window"]?.stringValue,
                                          resetsAt: resets, rule: rule, alternative: r["alternative"]?.stringValue)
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

/// Folder rules: `claude` started in a folder, or below it, uses its profile (after `--account`, the session being
/// resumed and the pinned profile).
struct ProfilesRulesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "rules",
        abstract: L("Folder rules: claude started in a folder, or below it, uses its profile."))
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("profiles.rules")
        if opts.json { printJSON(r); return }
        let rules = r["rules"]?.arrayValue ?? []
        guard !rules.isEmpty else { print(L("no folder rule (agco profiles rule add <folder> <profile>)")); return }
        let folders = rules.map { AccountSwitch.shorten($0["folder"]?.stringValue ?? "") }
        let width = folders.map(\.count).max() ?? 0
        for (rule, folder) in zip(rules, folders) {
            var line = "\(folder.padding(toLength: width, withPad: " ", startingAt: 0))  →  \(rule["label"]?.stringValue ?? L(format: "profile %lld", rule["profile_id"]?.intValue ?? 0))"
            if rule["followed"]?.boolValue != true { line += "  (" + L("profile not followed: rule ignored") + ")" }
            print(line)
        }
        print(L("Order: claude --account or CLAUDE_CONFIG_DIR, then the session being resumed, the pinned profile, the folder rule, the most headroom."))
    }
}

struct ProfilesRuleCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "rule", abstract: L("Add or remove a folder rule."),
        subcommands: [ProfilesRuleAddCommand.self, ProfilesRuleRemoveCommand.self])
}

/// Absolute path of a folder typed by the user, relative to the current folder.
func absoluteFolder(_ s: String) -> String { URL(fileURLWithPath: (s as NSString).expandingTildeInPath).standardizedFileURL.path }

struct ProfilesRuleAddCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "add",
        abstract: L("claude started in this folder, or below it, uses this profile."))
    @Argument(help: ArgumentHelp(L("Folder (it must exist)."))) var folder: String
    @Argument(help: ArgumentHelp(L("Profile: its label, its folder or its number."))) var profile: String
    func run() throws {
        let path = absoluteFolder(folder)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            fail(L(format: "%@ is not an existing folder", folder), code: ExitCode.validationFailure.rawValue)
        }
        let p = resolveProfile(profile)
        let r = daemonCall("profiles.rule_add", ["folder": .string(path), "profile": .int(p.id)])
        let stored = (r["rules"]?.arrayValue ?? []).first { $0["profile_id"]?.intValue == p.id && $0["folder"]?.stringValue == normalizeCwd(path) }
        print(L(format: "claude started in %@ now uses %@", AccountSwitch.shorten(stored?["folder"]?.stringValue ?? path), p.label))
        if stored?["followed"]?.boolValue == false { print(L("this profile is not followed: the rule applies once it is (Settings › Profiles)")) }
    }
}

struct ProfilesRuleRemoveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "remove", abstract: L("Remove the rule of a folder."))
    @Argument(help: ArgumentHelp(L("Folder of the rule."))) var folder: String
    func run() throws {
        _ = daemonCall("profiles.rule_remove", ["folder": .string(absoluteFolder(folder))])
        print(L(format: "folder rule removed: %@", AccountSwitch.shorten(absoluteFolder(folder))))
    }
}

/// Internal launcher used by generated commands and the shell function. The borrowed token is read from the Keychain here,
/// never placed in the command line. Without a borrowed token this is an ordinary Claude Code launch.
struct ProfilesLaunchCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "launch", abstract: L("Start Claude Code in a profile, with its borrowed OAuth token when present."))
    @Option(name: .customLong("config-dir"), help: ArgumentHelp(L("Claude Code profile folder."))) var configDir: String
    @Argument(parsing: .remaining, help: ArgumentHelp(L("Arguments passed to Claude Code."))) var arguments: [String] = []

    func run() throws {
        ProfileLaunchExecutor.exec(configDir: (configDir as NSString).expandingTildeInPath, arguments: arguments)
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
        guard ShellHook.installed(rc: rc) else { print(L("not installed (agco shell install)")); return }
        print(ShellHook.outdated(rc: rc) ? L(format: "installed in %@, from an earlier version: agco shell install updates it", rc)
                                         : L(format: "installed in %@", rc))
    }
}

struct ShellInstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "install", abstract: L("Add the claude function to the shell startup file."))
    @Flag(name: .long, help: ArgumentHelp(L("Replace a claude command already defined in the file."))) var force = false
    func run() throws {
        let rc = ShellHook.rcFile(home: NSHomeDirectory())
        let changed: Bool, before = ShellHook.installed(rc: rc)
        do { changed = try ShellHook.install(rc: rc, agco: agcoPath(), force: force) }
        catch let c as ShellHook.Conflict { fail("\(c) " + L("To replace it anyway: agco shell install --force"), code: 1) }
        print(!changed ? L(format: "already up to date in %@", rc)
              : before ? L(format: "claude function updated in %1$@: open a new terminal (or source %1$@)", rc)
              : L(format: "claude function added to %1$@: open a new terminal (or source %1$@)", rc))
    }
}

struct ShellUninstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "uninstall", abstract: L("Remove the claude function."))
    func run() throws {
        let rc = ShellHook.rcFile(home: NSHomeDirectory())
        print(try ShellHook.uninstall(rc: rc) ? L(format: "claude function removed from %@", rc) : L(format: "nothing to remove in %@", rc))
    }
}
