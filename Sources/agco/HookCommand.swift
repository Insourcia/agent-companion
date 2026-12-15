import AgtCore
import AgtTools
import ArgumentParser
import Foundation

/// `agco hook <event>`: called by Claude Code (`hooks` block installed by `agco hook install`). Reads the hook
/// input on stdin, forwards the useful fields to the daemon (never the prompt nor the tool arguments) and
/// always exits with 0, writing nothing: a stopped or slow daemon never gets in the session's way. Exceptions:
/// UserPromptSubmit, which writes pending room messages to stdout (`additionalContext`), and the watch
/// (`agco hook rewake`, `HookRewake`), which wakes up an idle session.
struct HookCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "hook",
        abstract: L("Claude Code hooks to the daemon (waiting, end of turn, room messages, watch); install in a profile."),
        subcommands: [HookInstallCommand.self, HookRewakeCommand.self, HookPermissionCommand.self, HookEventCommand.self], defaultSubcommand: HookEventCommand.self)
}

struct HookEventCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "event",
        abstract: L("Forwards a hook event to the daemon (Notification, Stop, StopFailure, UserPromptSubmit, PostToolUse, SessionStart, PreToolUse)."),
        shouldDisplay: false)
    @Argument(help: ArgumentHelp(L("Event."))) var event: String = ""

    func run() throws {
        HookForwarder.forward(event: event)
        Foundation.exit(0)
    }
}

/// `agco hook permission`: the `PermissionRequest` hook. Declares the request to the daemon, then waits for an
/// answer given in the app (notification, waiting session). Claude Code shows its dialog in the terminal all along;
/// the hook leaves without a word as soon as the daemon is unreachable, the request was answered in the terminal
/// (the session moved on), or after `PermissionAsk.maxWait`.
struct HookPermissionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "permission",
        abstract: L("PermissionRequest hook: lets the app answer a permission request (Allow, Deny)."), shouldDisplay: false)

    func run() throws {
        if let out = PermissionHook.wait() {
            FileHandle.standardOutput.write(Data((out + "\n").utf8))
            try? FileHandle.standardOutput.synchronize()
        }
        Foundation.exit(0)
    }
}

enum PermissionHook {
    /// The hook output, or nil to leave the request to the terminal.
    static func wait() -> String? {
        let input = FileHandle.standardInput.readData(upToCount: HookForwarder.maxInput)
        guard let o = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any],
              let sid = o["session_id"] as? String, !sid.isEmpty,
              let tool = o["tool_name"] as? String, !PermissionAsk.skippedTools.contains(tool) else { return nil }
        let summary = PermissionAsk.describe(tool: tool, input: (o["tool_input"] as? [String: Any]) ?? [:])
        let client = AgtClient()
        let params: JSONValue = ["session_id": .string(sid), "tool": .string(tool), "summary": .string(summary),
                                 "ppid": .int(Int64(getppid()))]
        guard let r = try? client.call("permission.open", params, timeout: AgentHooks.callTimeout),
              let id = r["id"]?.stringValue else { return nil }
        let deadline = Date().addingTimeInterval(PermissionAsk.maxWait)
        var failures = 0
        while Date() < deadline {
            Thread.sleep(forTimeInterval: PermissionAsk.pollInterval)
            guard let p = try? client.call("permission.poll", ["id": .string(id)], timeout: AgentHooks.callTimeout) else {
                // Daemon restarted or gone: the request is no longer known anywhere.
                failures += 1
                if failures >= 10 { return nil }
                continue
            }
            failures = 0
            switch p["decision"]?.stringValue {
            case "allow": return PermissionAsk.hookOutput(allow: true)
            case "deny": return PermissionAsk.hookOutput(allow: false)
            case nil: continue
            default: return nil
            }
        }
        _ = client.send("permission.cancel", ["id": .string(id)])
        return nil
    }
}

enum HookForwarder {
    /// Maximum input read: a PostToolUse carries the tool's output, sometimes several MB, none of which is used.
    static let maxInput = 4 << 20

    static func forward(event: String) {
        let input = FileHandle.standardInput.readData(upToCount: maxInput)
        guard !event.isEmpty,
              let e = HookEvent.parse(event: event, input: input), var params = try? JSONValue.from(e) else { return }
        if case .object(var o) = params {
            o["ppid"] = .int(Int64(getppid()))
            if let dir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty { o["config_dir"] = .string(dir) }
            else { o["config_dir"] = .string(NSHomeDirectory() + "/.claude") }
            params = .object(o)
        }
        let client = AgtClient()
        guard let r = try? client.call("hooks.event", params, timeout: AgentHooks.callTimeout) else { return }
        guard e.event == "UserPromptSubmit", let out = r["output"]?.stringValue, !out.isEmpty else { return }
        FileHandle.standardOutput.write(Data((out + "\n").utf8))
        try? FileHandle.standardOutput.synchronize()
        if let ids = r["ids"], ids.arrayValue?.isEmpty == false { client.send("rooms.inbox.ack", ["ids": ids]) }
    }
}

extension FileHandle {
    /// Reads up to `n` bytes or until the end of the stream.
    func readData(upToCount n: Int) -> Data {
        (try? read(upToCount: n)) ?? Data()
    }
}

/// `agco hook install --profile <directory> [--write]`: shows the Agent Companion `hooks` block to merge
/// into the profile's `settings.json`; only writes it with `--write`, without touching existing hooks.
struct HookInstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "install",
        abstract: L("Shows the Agent Companion hooks to add to a profile's settings.json; writes them with --write."))
    @Option(name: .long, help: ArgumentHelp(L("Profile: folder (~/.claude-2) or the name of a profile tracked by the app."))) var profile: String
    @Flag(name: .customLong("dry-run"), help: ArgumentHelp(L("Preview only (the default)."))) var dryRun = false
    @Flag(name: .long, help: ArgumentHelp(L("Write to settings.json (after confirmation, unless --yes)."))) var write = false
    @Flag(name: .long, help: ArgumentHelp(L("No confirmation (with --write)."))) var yes = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        let expanded = (profile as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        let dir = FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) && isDir.boolValue ? expanded : hookProfileDir(profile)
        let agco = agcoPath()
        let preview: HookInstaller.Preview
        do { preview = try HookInstaller.preview(configDir: dir, agco: agco) } catch { fail("\(error)", code: Exit.error) }
        let previewOnly = dryRun || !write
        if opts.json, previewOnly { printJSON(try JSONValue.from(preview)); return }
        print(L(format: "Profile: %@/settings.json", dir))
        for c in preview.changes {
            let what: String
            switch c.status {
            case .added: what = L("added")
            case .updated: what = L("updated")
            case .present: what = L("already there")
            }
            print("  " + L(format: "%@: %@", "\(c.event)\(c.matcher.map { " [\($0)]" } ?? "")", what))
        }
        if previewOnly {
            print("\n" + L(format: "Block to merge (existing hooks do not change):\n%@", preview.block))
            if !preview.upToDate { print("\n" + L(format: "Nothing was written. To write it: agco hook install --profile %@ --write", shellQuoted(profile))) }
            return
        }
        if preview.upToDate { print(L("nothing to do: the hooks are already installed")); return }
        if !yes {
            guard isatty(0) != 0 else { fail(L("confirmation required: --yes outside a terminal"), code: ExitCode.validationFailure.rawValue) }
            FileHandle.standardError.write(L(format: "Write to %@/settings.json (copy settings.json.agt-bak before the first write)? (y/N) ", dir).data(using: .utf8)!)
            guard let a = readLine()?.lowercased(), ["o", "oui", "y", "yes"].contains(a) else { print(L("nothing was changed")); return }
        }
        do { try HookInstaller.install(configDir: dir, agco: agco, expected: preview.fingerprint) } catch { fail("\(error)", code: Exit.error) }
        print(L("hooks installed: they apply to sessions opened from now on"))
    }
}

/// `agco room post <room> <session> <message>`: room message delivered to the session as information (not
/// an instruction), right away if it is waiting (watch, `agco hook rewake`), otherwise at the start of its next turn
/// (UserPromptSubmit hook).
struct RoomPostCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "post",
        abstract: L("Leaves a message for a participant: delivered right away if it is waiting (watch), otherwise at the start of its next turn."), aliases: ["poster"])
    @Argument(help: ArgumentHelp(L("Room (ID)."), valueName: "room")) var room: String
    @Argument(help: ArgumentHelp(L("Participant session (ID or prefix)."))) var session: String
    @Argument(help: "Message.") var message: String
    @Option(name: [.customLong("author"), .customLong("auteur")], help: ArgumentHelp(L("Author shown (default: the facilitator)."), valueName: "author")) var author: String?
    func run() throws {
        var p: [String: JSONValue] = ["room": .string(room), "session": .string(session), "text": .string(message)]
        if let author { p["author"] = .string(author) }
        let r = daemonCall("rooms.inbox.post", .object(p))
        print(L(format: "message left for %@: delivered as soon as it is waiting, or on its next turn", r["session"]?.stringValue.map { String($0.prefix(8)) } ?? "?"))
    }
}
