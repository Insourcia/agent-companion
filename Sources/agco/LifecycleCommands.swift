import AgtCore
import AgtLifecycle
import AgtLive
import ArgumentParser
import Foundation

// Lifecycle actions: they all go through the daemon's socket (ticket 18).

/// Runs locally an AppleScript the daemon could not launch for lack of the "Automation" permission.
/// The CLI runs in iTerm, which already has the right to control itself. The environment is cleaned of
/// Claude Code variables: an iTerm launched with them would think all its sessions are subagents.
@discardableResult
func runLocalAppleScript(_ script: String) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-"]
    var env = ProcessInfo.processInfo.environment
    for k in env.keys where ["CLAUDECODE", "CLAUDE_CODE_", "CLAUDE_PID", "CLAUDE_EFFORT", "AI_AGENT"].contains(where: { k.hasPrefix($0) }) {
        env.removeValue(forKey: k)
    }
    p.environment = env
    let input = Pipe(), output = Pipe(), errors = Pipe()
    p.standardInput = input; p.standardOutput = output; p.standardError = errors
    do { try p.run() } catch { FileHandle.standardError.write("agco: osascript : \(error)\n".data(using: .utf8)!); return nil }
    input.fileHandleForWriting.write(script.data(using: .utf8)!)
    input.fileHandleForWriting.closeFile()
    let out = output.fileHandleForReading.readDataToEndOfFile()
    let err = errors.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    if p.terminationStatus != 0 {
        FileHandle.standardError.write("agco: AppleScript : \(String(decoding: err, as: UTF8.self))".data(using: .utf8)!)
        return nil
    }
    return String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Runs the scripts returned by the daemon (`applescript`, `applescripts`, `handoffs`).
func runHandoffs(_ r: JSONValue) {
    var scripts: [String] = []
    if let s = r["applescript"]?.stringValue { scripts.append(s) }
    scripts += r["applescripts"]?.stringArray ?? []
    scripts += r["handoffs"]?.stringArray ?? []
    for s in scripts { runLocalAppleScript(s) }
}

func resolveForAction(_ ref: SessionRef) -> String {
    if ref.current {
        let db = openReadOnly()
        return ref.resolve(db)
    }
    guard let s = ref.session else { fail(L("specify a session or --self"), code: ExitCode.validationFailure.rawValue) }
    return s
}

struct OpenCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "open",
        abstract: L("Focus the tab of a live session, otherwise resume it in a new iTerm tab."))
    @OptionGroup var ref: SessionRef
    @Option(name: .long, help: ArgumentHelp(L("Profile to resume in (claude-1, ~/.claude-2…): its copy is brought up to date first; a session running elsewhere is moved."))) var profile: String?
    @Flag(name: .long, help: ArgumentHelp(L("Resume with its own account, model and effort, whatever agco use says."))) var asIs = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        var p: [String: JSONValue] = ["id": .string(resolveForAction(ref)), "local_ok": true]
        if let profile { p["profile"] = .string(profile) }
        if asIs { p["as_is"] = true }
        let r = daemonCall("sessions.open", .object(p))
        runHandoffs(r)
        if opts.json { printJSON(r); return }
        switch r["action"]?.stringValue {
        case "focus", "reopen_scheduled": print(openActionLabel(r["action"]?.stringValue))
        case "reopened": print(L(format: "no tab showed the session: stopped and resumed in a new tab: %@", r["command"]?.stringValue ?? ""))
        default: print(L(format: "resumed in a new tab: %@", r["command"]?.stringValue ?? ""))
        }
    }
}

struct SleepCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "sleep",
        abstract: L("Put sessions to sleep: remember how to resume them, stop the process and its children."))
    @Argument(help: ArgumentHelp(L("Sessions (IDs or prefixes)."))) var sessions: [String] = []
    @Flag(name: .customLong("self"), help: ArgumentHelp(L("The current session, once its turn is over (the daemon waits for it to be idle)."))) var current = false
    @Option(name: .long, help: ArgumentHelp(L("Note kept with the asleep state."))) var note: String?
    @Flag(name: .long, help: ArgumentHelp(L("Put to sleep even a busy session."))) var force = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        var ids = sessions
        if current {
            guard let id = currentSessionID(openReadOnly()) else { fail(L("current session not found"), code: Exit.notFound) }
            ids = [id]
        }
        guard !ids.isEmpty else { fail(L("specify sessions or --self"), code: ExitCode.validationFailure.rawValue) }
        var p: [String: JSONValue] = ["ids": .array(ids.map { .string($0) }), "force": .bool(force), "wait_idle": .bool(current),
                                      "local_ok": true]
        if let note { p["note"] = .string(note) }
        let r = daemonCall("sessions.sleep", .object(p))
        runHandoffs(r)
        if opts.json { printJSON(r); return }
        for s in r["slept"]?.stringArray ?? [] {
            print(L(format: "💤 %@ asleep", String(s.prefix(8))))
            if let at = r["wake_at"]?[s]?.intValue { print("   ⏰ " + L(format: "Agent Companion reopens it for its wake-up scheduled at %@.", ScheduledWake.time(at))) }
        }
        if let f = r["freed_bytes"]?.intValue, f > 0 { print(L(format: "memory freed: %@", humanBytes(f))) }
        for s in r["scheduled"]?.stringArray ?? [] { print(L(format: "💤 %@ will be put to sleep at the end of the current turn", String(s.prefix(8)))) }
        for k in r["skipped"]?.arrayValue ?? [] {
            print(L(format: "— %@: %@", String(k["session"]?.stringValue?.prefix(8) ?? "?"), k["reason"]?.stringValue ?? ""))
        }
        if (r["slept"]?.stringArray ?? []).isEmpty && (r["scheduled"]?.stringArray ?? []).isEmpty { throw ExitCode(Exit.error) }
    }
}

struct WakeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "wake", abstract: L("Wake a sleeping session in a new iTerm tab."))
    @OptionGroup var ref: SessionRef
    @Flag(name: .long, help: ArgumentHelp(L("Forget the asleep state without resuming the session."))) var forget = false
    @Flag(name: .long, help: ArgumentHelp(L("Resume in this terminal rather than in a new tab (command typed by the app when putting to sleep)."))) var here = false
    @Option(name: .long, help: ArgumentHelp(L("Profile to resume in (claude-1, ~/.claude-2…): its copy is brought up to date first; a session running elsewhere is moved."))) var profile: String?
    @Flag(name: .long, help: ArgumentHelp(L("Resume with its own account, model and effort, whatever agco use says."))) var asIs = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        if here { try resumeHere() }
        if forget {
            let r = daemonCall("sessions.forget", ["id": .string(resolveForAction(ref))])
            if opts.json { printJSON(r); return }
            print(r["forgotten"]?.boolValue == true ? L("asleep state forgotten; agco open can resume it") : L("this session was not asleep"))
            return
        }
        var p: [String: JSONValue] = ["id": .string(resolveForAction(ref)), "local_ok": true]
        if let profile { p["profile"] = .string(profile) }
        if asIs { p["as_is"] = true }
        let r = daemonCall("sessions.wake", .object(p))
        runHandoffs(r)
        if opts.json { printJSON(r); return }
        print(r["action"]?.stringValue == "focus" ? L("already awake: tab brought to front") : L(format: "woken up: %@", r["command"]?.stringValue ?? ""))
    }

    /// The daemon forgets the asleep state, then this process becomes `claude --resume`: same tab, same shell.
    func resumeHere() throws -> Never {
        let r = daemonCall("sessions.wake_here", ["id": .string(resolveForAction(ref)), "as_is": .bool(asIs)])
        guard let id = r["session"]?.stringValue, let dir = r["config_dir"]?.stringValue else { fail(L("incomplete daemon response"), code: Exit.error) }
        if let cwd = r["cwd"]?.stringValue, !FileManager.default.changeCurrentDirectoryPath(cwd) {
            fail(L(format: "folder %@ not accessible", cwd), code: Exit.error)
        }
        if getenv("CLAUDE_CLIENT_PRESENCE_FILE") == nil { setenv("CLAUDE_CLIENT_PRESENCE_FILE", AgtPaths().presenceFile.path, 1) }
        let options = CurrentSetup.options(model: r["model"]?.stringValue, effort: r["effort"]?.stringValue)
        ProfileLaunchExecutor.exec(configDir: dir, arguments: ["--resume", id] + options)
    }
}

struct KeepCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "keep", abstract: L("Pin sessions: never put to sleep automatically."))
    @Argument var sessions: [String] = []
    @Flag(name: .customLong("self")) var current = false
    @OptionGroup var opts: JSONOption
    func run() throws { try setKeep(sessions, current: current, on: true, json: opts.json) }
}

struct UnkeepCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "unkeep", abstract: L("Unpin sessions."))
    @Argument var sessions: [String] = []
    @Flag(name: .customLong("self")) var current = false
    @OptionGroup var opts: JSONOption
    func run() throws { try setKeep(sessions, current: current, on: false, json: opts.json) }
}

func setKeep(_ sessions: [String], current: Bool, on: Bool, json: Bool) throws {
    var ids = sessions
    if current, let id = currentSessionID(openReadOnly()) { ids = [id] }
    guard !ids.isEmpty else { fail(L("specify sessions or --self"), code: ExitCode.validationFailure.rawValue) }
    let r = daemonCall("sessions.keep", ["ids": .array(ids.map { .string($0) }), "on": .bool(on)])
    if json { printJSON(r); return }
    print(on ? L("📌 pinned") : L("unpinned"))
}

struct ArchiveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "archive",
        abstract: L("Put sessions aside: out of the lists, still searchable and resumable. An open one is put to sleep first."))
    @Argument var sessions: [String] = []
    @OptionGroup var opts: JSONOption
    func run() throws { try setArchived(sessions, on: true, json: opts.json) }
}

struct UnarchiveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "unarchive", abstract: L("Put archived sessions back in the lists."))
    @Argument var sessions: [String] = []
    @OptionGroup var opts: JSONOption
    func run() throws { try setArchived(sessions, on: false, json: opts.json) }
}

func setArchived(_ sessions: [String], on: Bool, json: Bool) throws {
    guard !sessions.isEmpty else { fail(L("specify sessions"), code: ExitCode.validationFailure.rawValue) }
    let r = daemonCall("sessions.archive", ["ids": .array(sessions.map { .string($0) }), "on": .bool(on)])
    if json { printJSON(r); return }
    let n = r[on ? "archived" : "unarchived"]?.stringArray.count ?? 0
    if on { print(n == 1 ? L("1 session archived") : L(format: "%lld sessions archived", n)) }
    else { print(n == 1 ? L("1 session back in the lists") : L(format: "%lld sessions back in the lists", n)) }
    for s in r["skipped"]?.arrayValue ?? [] { print("  \(s["session"]?.stringValue?.prefix(8) ?? "?")  \(s["reason"]?.stringValue ?? "")") }
}

struct RestoreCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "restore",
        abstract: L("Recreate the iTerm tabs from before the restart and resume the sessions in them."))
    @Flag(name: .long, help: ArgumentHelp(L("Type the commands without running them."))) var typeOnly = false
    @Flag(name: .long, help: ArgumentHelp(L("Show the plan and the scripts without opening anything."))) var dryRun = false
    @Flag(name: .long, help: ArgumentHelp(L("Also reopen sessions idle for a long time (otherwise left asleep)."))) var all = false
    @Flag(name: .long, help: ArgumentHelp(L("Snapshot of the current boot (trial)."))) var current = false
    @Option(name: .long, help: ArgumentHelp(L("Specific snapshot (ID)."))) var snapshot: Int64?
    @Option(name: .long, help: ArgumentHelp(L("Seconds between two launches."))) var stagger: Int = 3
    @OptionGroup var opts: JSONOption

    func run() throws {
        var p: [String: JSONValue] = ["type_only": .bool(typeOnly), "dry_run": .bool(dryRun), "all": .bool(all),
                                      "current": .bool(current), "stagger": .int(Int64(stagger)), "local_ok": true]
        if let snapshot { p["snapshot"] = .int(snapshot) }
        let r = daemonCall("sessions.restore", .object(p))
        if !dryRun { runHandoffs(r) }
        if opts.json { printJSON(r); return }
        let opened = r["opened"]?.stringArray ?? [], asleep = r["left_asleep"]?.stringArray ?? []
        print(L(format: "snapshot %lld · %lld windows · %lld sessions %@ · %lld left asleep · %lld already live",
                r["snapshot_id"]?.intValue ?? 0, r["windows"]?.arrayValue?.count ?? 0, opened.count, dryRun ? L("to reopen") : L("reopened"),
                asleep.count, r["already_live"]?.stringArray.count ?? 0))
    }
}

struct MoveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "move", abstract: L("Copy a sleeping or stopped session to another profile."),
        discussion: L("""
            With --from, moves every recent session of a profile, for example when it runs short of quota: an open \
            session is stopped at the end of its turn, copied, then resumed in its iTerm tab on the target profile; a \
            sleeping one will wake up there. The original copies stay.

            Examples:
              agco move --from perso --to work --since 24h --dry-run
              agco move --from perso --to work --since 6h --yes
            """))
    @OptionGroup var ref: SessionRef
    @Option(name: .long, help: ArgumentHelp(L("Target profile (label or folder)."))) var to: String
    @Option(name: .long, help: ArgumentHelp(L("Move the recent sessions of this profile (instead of one session)."))) var from: String?
    @Option(name: .long, help: ArgumentHelp(L("With --from: sessions active within this time (90m, 24h, 2d; default 24h)."))) var since: String = "24h"
    @Flag(name: .long, help: ArgumentHelp(L("With --from: list the sessions without moving anything."))) var dryRun = false
    @Flag(name: .long, help: ArgumentHelp(L("With --from: also move sessions running a command in the background (stopped with them)."))) var includeBackground = false
    @Flag(name: .long, help: ArgumentHelp(L("With --from: confirmation (open sessions are stopped and resumed)."))) var yes = false
    @OptionGroup var opts: JSONOption

    /// "90m", "24h", "2d", or a number of hours.
    static func hours(_ s: String) -> Double? {
        let t = s.trimmingCharacters(in: .whitespaces).lowercased()
        guard let unit = t.last else { return nil }
        if let v = Double(t) { return v }
        guard let v = Double(t.dropLast()), v > 0 else { return nil }
        switch unit { case "m": return v / 60; case "h": return v; case "d": return v * 24; default: return nil }
    }

    func run() throws {
        if let from { return try bulk(from) }
        let r = daemonCall("sessions.move", ["id": .string(resolveForAction(ref)), "to": .string(to)])
        if opts.json { printJSON(r); return }
        if let o = r["outcome"]?.stringValue {
            // Running session: put to sleep, moved, then resumed in its tab (or left at the prompt there).
            print(L(format: "%@ to %@", switchOutcomeLabel(o), r["to"]?.stringValue ?? ""))
            return
        }
        print(L(format: "%@ to %@: %@", moveActionLabel(r["action"]?.stringValue ?? ""), r["to"]?.stringValue ?? "", r["transcript"]?.stringValue ?? ""))
        if let n = r["note"]?.stringValue { print(n) }
        print(L(format: "resume: %@", r["resume_command"]?.stringValue ?? ""))
    }
}

extension MoveCommand {
    func bulk(_ from: String) throws {
        guard ref.session == nil && !ref.current else { fail(L("--from moves several sessions: no session argument"), code: ExitCode.validationFailure.rawValue) }
        guard let h = Self.hours(since) else { fail(L(format: "invalid duration: %@ (90m, 24h, 2d)", since), code: ExitCode.validationFailure.rawValue) }
        let plan = daemonCall("sessions.switch_plan", ["from": .string(from), "to": .string(to), "since_hours": .double(h)])
        let items = plan["items"]?.arrayValue ?? []
        let chosen = items.filter { includeBackground || $0["caution"] == nil }
        if dryRun || !yes {
            if opts.json { printJSON(plan); return }
            print(L(format: "%@ → %@: %lld session(s) active within %@", plan["from"]?.stringValue ?? from, plan["to"]?.stringValue ?? to, items.count, since))
            for i in items {
                let mark = chosen.contains(i) ? "•" : "-"
                print("  \(mark) \((i["id"]?.stringValue ?? "").prefix(8))  \(switchStateLabel(i["state"]?.stringValue ?? ""))  \(i["title"]?.stringValue ?? "")")
                if let c = i["caution"]?.stringValue { print("      " + L(format: "left out: %@ (--include-background to move it)", c)) }
            }
            let hooks = plan["missing_hooks"]?.stringArray ?? [], mcp = plan["missing_mcp"]?.stringArray ?? []
            if !hooks.isEmpty { print(L(format: "warning: %@ lacks the agco hooks (%@): bus and wake-ups will not reach the moved sessions. agco hook install --profile %@ --write", plan["to"]?.stringValue ?? to, hooks.joined(separator: ", "), to)) }
            if !mcp.isEmpty { print(L(format: "warning: MCP servers missing from %@: %@. agco profiles share %@ %@", plan["to"]?.stringValue ?? to, mcp.joined(separator: ", "), from, to)) }
            if !dryRun && !chosen.isEmpty { print(L("Nothing moved: run again with --yes.")) }
            return
        }
        guard !chosen.isEmpty else { print(L("No session to move.")); return }
        _ = daemonCall("sessions.switch", ["from": .string(from), "to": .string(to), "ids": .array(chosen.compactMap { $0["id"] })])
        var shown = 0
        while true {
            let st = daemonCall("sessions.switch_status", [:])
            let done = st["items"]?.arrayValue ?? []
            for i in done.dropFirst(shown) {
                let detail = i["detail"]?.stringValue.map { " (\($0))" } ?? ""
                print("  \((i["id"]?.stringValue ?? "").prefix(8))  \(switchOutcomeLabel(i["outcome"]?.stringValue ?? ""))\(detail)  \(i["title"]?.stringValue ?? "")")
            }
            shown = done.count
            if st["running"]?.boolValue != true { break }
            Thread.sleep(forTimeInterval: 1)
        }
        if opts.json { printJSON(daemonCall("sessions.switch_status", [:])) }
    }
}

func switchStateLabel(_ s: String) -> String {
    switch s {
    case "idle": return L("open, idle")
    case "busy": return L("open, working")
    case "asleep": return L("asleep")
    default: return L("stopped")
    }
}

func switchOutcomeLabel(_ s: String) -> String {
    switch s {
    case "relaunched": return L("resumed on the target profile")
    case "ready_in_tab": return L("stopped: Return in its tab resumes it on the target profile")
    case "asleep_moved": return L("will wake up on the target profile")
    case "moved": return L("copied")
    case "skipped": return L("left in place")
    default: return L("failed")
    }
}

struct DeleteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "delete", abstract: L("Move a session to the Trash and remove it from the index."))
    @OptionGroup var ref: SessionRef
    @Flag(name: .long, help: ArgumentHelp(L("Required confirmation."))) var yes = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        guard yes else { fail(L("delete moves the transcripts to the Trash: run again with --yes"), code: ExitCode.validationFailure.rawValue) }
        let r = daemonCall("sessions.delete", ["id": .string(resolveForAction(ref)), "confirm": true])
        if opts.json { printJSON(r); return }
        print(L(format: "%lld items in the Trash · %lld messages removed from the index", r["trashed"]?.stringArray.count ?? 0, r["messages_purged"]?.intValue ?? 0))
    }
}

struct MoveProjectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "move-project",
        abstract: L("Move a project and its Claude Code sessions (projects/ folders of each profile)."))
    @Argument var from: String
    @Argument var to: String
    @Flag(name: .long) var dryRun = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("projects.move", ["from": .string(from), "to": .string(to), "dry_run": .bool(dryRun)])
        if opts.json { printJSON(r); return }
        for d in r["renamed_dirs"]?.arrayValue ?? [] { let pair = d.stringArray.joined(separator: " → ")
            print(dryRun ? L(format: "would rename %@", pair) : L(format: "renamed %@", pair)) }
        for f in r["settings_updated"]?.stringArray ?? [] { print(dryRun ? L(format: "would update %@", f) : L(format: "updated %@", f)) }
        for c in r["conflicts"]?.stringArray ?? [] { print(L(format: "conflict: %@ already exists", c)) }
        print(L(format: "%lld sessions affected", r["sessions"]?.intValue ?? 0))
    }
}

struct HibernateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "hibernate", abstract: L("Automatic hibernation: preview or immediate pass."))
    @Flag(name: .customLong("run"), help: ArgumentHelp(L("Run a pass now (otherwise preview)."))) var runNow = false
    @Flag(name: .long, help: ArgumentHelp(L("Report of the passes logged in observe mode (and of the old ccsleep --auto)."))) var report = false
    @Option(name: .long, help: ArgumentHelp(L("Idle threshold in hours (trial, heures rule)."))) var idleHours: Double?
    @Option(name: .long, help: ArgumentHelp(L("Rule for the trial: thrifty, balanced, wide, budget-NN (share of RAM, from 10 to 50) or hours."))) var policy: String?
    @Option(name: .long, help: ArgumentHelp(L("Number of recent sessions spared (trial)."))) var keepRecent: Int?
    @Option(name: [.customLong("sensitivity"), .customLong("reactivite")], help: ArgumentHelp(L("Sensitivity to memory pressure for the trial: gentle, normal or strong."), valueName: "sensitivity")) var sensitivity: String?
    @Flag(name: [.customLong("no-pressure"), .customLong("sans-pression")], help: ArgumentHelp(L("Trial without adapting to memory pressure."))) var noPressure = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        var p: [String: JSONValue] = [:]
        if let idleHours { p["idle_hours"] = .double(idleHours) }
        if let keepRecent { p["keep_recent"] = .int(Int64(keepRecent)) }
        if let policy { p["policy"] = .string(policy) }
        if let sensitivity { p["sensitivity"] = .string(sensitivity) }
        if noPressure { p["adaptive"] = .bool(false) }
        if report { return printReport() }
        let r = daemonCall(runNow ? "hibernation.run" : "hibernation.preview", .object(p))
        if opts.json { printJSON(r); return }
        let mode = r["mode"]?.stringValue == "observe" ? L(" (observe: logs without putting to sleep)") : ""
        print(L(format: "hibernation %@ · threshold %@ h · %lld recent spared · one pass every %lld min",
                r["enabled"]?.boolValue == true ? L("active") + mode : L("turned off"), "\(r["threshold_h"]?.doubleValue ?? 0)",
                r["keep_recent"]?.intValue ?? 0, Int((r["interval_min"]?.doubleValue ?? 10).rounded())))
        if let pi = r["pressure_index"]?.doubleValue {
            let free = r["free_pct"]?.intValue.map { L(format: "%lld %% free memory", $0) } ?? L("free memory unknown")
            let alert = switch r["macos_level"]?.intValue ?? 1 { case 4: L(", macOS critical alert"); case 2: L(", macOS alert"); default: "" }
            let how = r["adaptive"]?.boolValue == false ? L("adaptation off") : L(format: "sensitivity %@", r["sensitivity"]?.stringValue ?? "normal")
            print(L(format: "memory pressure %lld %% (%@%@) · %@", Int((pi * 100).rounded()), free, alert, how))
        }
        if let budget = r["budget_bytes"]?.intValue {
            print(L(format: "rule %@ · live sessions %@ for a budget of %@ (RAM %@)", r["policy"]?.stringValue ?? "?",
                     humanBytes(r["total_bytes"]?.intValue), humanBytes(budget), humanBytes(r["ram_bytes"]?.intValue)))
        }
        for c in r["candidates"]?.arrayValue ?? [] {
            let reason = c["reason"]?.stringValue
            print("\(reason == nil ? "💤" : "  ") \(c["session_id"]?.stringValue?.prefix(8) ?? "") \(pad(String(format: "%.1f h", c["idle_h"]?.doubleValue ?? 0), 9)) \(pad(humanBytes(c["rss_bytes"]?.intValue), 9)) \(pad(c["title"]?.stringValue ?? "", 50)) \(reason ?? L("to put to sleep"))")
        }
        if let s = r["slept"]?.stringArray, !s.isEmpty { print(L(format: "asleep: %lld", s.count)) }
    }
}

extension HibernateCommand {
    func printReport() {
        let r = daemonCall("hibernation.report")
        if opts.json { printJSON(r); return }
        let runs = r["runs"]?.intValue ?? 0
        guard runs > 0 else { print(L("no pass logged")); return }
        let df = DateFormatter(); df.dateFormat = "dd/MM HH:mm"
        func d(_ v: JSONValue?) -> String { df.string(from: Date(timeIntervalSince1970: Double(v?.intValue ?? 0) / 1000)) }
        print(L(format: "%lld passes from %@ to %@ · modes: %@ · memory pressure in %lld %% of passes", runs, d(r["first_at"]), d(r["last_at"]),
                 (r["modes"]?.stringArray ?? []).joined(separator: ", "), (r["pressure_runs"]?.intValue ?? 0) * 100 / Int64(runs)))
        print(L(format: "Memory freeable per pass: %@ GB median, %@ GB at most", String(format: "%.1f", Double(r["median_candidates_mb"]?.intValue ?? 0) / 1024),
                 String(format: "%.1f", Double(r["max_candidates_mb"]?.intValue ?? 0) / 1024)))
        if let n = r["slept"]?.intValue, n > 0 { print(L(format: "Actually put to sleep: %lld", n)) }
        let rows = r["rows"]?.arrayValue ?? []
        let back = rows.filter { $0["back_at"]?.intValue != nil }
        let day = back.filter { ($0["back_at"]?.intValue ?? 0) - ($0["flagged_at"]?.intValue ?? 0) < 86_400_000 }
        print(L(format: "\n%lld sessions would have been put to sleep; you came back to %lld, %lld of them within the day.\n", rows.count, back.count, day.count))
        for x in rows {
            let delay = x["back_at"]?.intValue.map { formatSpan(($0 - (x["flagged_at"]?.intValue ?? 0)) / 1000) } ?? "-"
            print("  \(d(x["flagged_at"]))  \(pad(String(format: "%.0f h", x["idle_h"]?.doubleValue ?? 0), 6)) \(pad(L(format: "%lld MB", x["mb"]?.intValue ?? 0), 8)) \(L("back")) \(pad(delay, 7)) \(x["session_id"]?.stringValue?.prefix(8) ?? "")  \((x["title"]?.stringValue ?? "").prefix(60))")
        }
    }
}

/// `action` of a session copy (`Transfer.MoveResult`: copie, fusion, identique, rattrapage), in words.
func moveActionLabel(_ action: String) -> String {
    switch action {
    case "copie": return L("copied")
    case "fusion": return L("merged")
    case "identique": return L("already identical")
    case "rattrapage": return L("caught up")
    default: return action
    }
}

/// Automation permission of the daemon (`ITerm.Permission` raw values), in words.
func permissionLabel(_ raw: String?) -> String {
    switch raw {
    case "granted": return L("granted")
    case "denied": return L("denied")
    case "a_demander": return L("to be asked")
    case "iterm_ferme": return "—"
    default: return raw ?? "?"
    }
}

func formatSpan(_ s: Int64) -> String {
    s < 3600 ? "\(s / 60) min" : s < 86_400 ? "\(s / 3600) h" : L(format: "%lld d", s / 86_400)
}

struct ITermCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "iterm", abstract: L("iTerm permission and layout capture."),
        subcommands: [ITermStatusCommand.self, ITermCaptureCommand.self])
}

struct ITermStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: L("The daemon's “Automation” permission for iTerm."))
    @Flag(name: .long, help: ArgumentHelp(L("Show the permission request if it was never made."))) var ask = false
    @OptionGroup var opts: JSONOption
    func run() throws {
        let r = daemonCall("iterm.status", ["ask": .bool(ask)])
        if opts.json { printJSON(r); return }
        print(L(format: "iTerm %@ · daemon permission: %@", r["running"]?.boolValue == true ? L("open") : L("closed"), permissionLabel(r["permission"]?.stringValue)))
    }
}

/// `agco terminal [auto|iterm|terminal]`: terminal for new tabs (resume, wake-up, adding an account).
struct TerminalCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "terminal",
        abstract: L("Driven terminal: iTerm2 or Terminal (automatic: iTerm2 if installed)."))
    @Argument(help: ArgumentHelp(L("auto, iterm or terminal; without a value, shows the setting."))) var choice: String?
    @OptionGroup var opts: JSONOption
    func run() throws {
        if let c = choice {
            guard ["auto", "iterm", "terminal"].contains(c) else { throw ValidationError(L("expected value: auto, iterm or terminal")) }
            _ = daemonCall("settings.set", ["key": "terminal.app", "value": .string(c)])
        }
        let it = daemonCall("iterm.status", ["app": "iterm"])
        let te = daemonCall("iterm.status", ["app": "terminal"])
        if opts.json { printJSON(.object(["iterm": it, "terminal": te])); return }
        let pref = it["preferred"]?.stringValue == "terminal" ? "Terminal" : "iTerm2"
        print(L(format: "setting: %@ · new tabs in %@", it["setting"]?.stringValue ?? "auto", pref))
        for (name, r) in [("iTerm2", it), ("Terminal", te)] {
            let state = r["installed"]?.boolValue == false ? L("not installed") : r["running"]?.boolValue == true ? L("open") : L("closed")
            print(L(format: "%@: %@ · daemon permission: %@", name, state, permissionLabel(r["permission"]?.stringValue)))
        }
    }
}

struct ITermCaptureCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "capture",
        abstract: L("Capture the layout now (through the daemon, otherwise from this terminal)."))
    @OptionGroup var opts: JSONOption
    func run() throws {
        let st = daemonCall("iterm.status")
        let r: JSONValue
        if st["permission"]?.stringValue == "granted" {
            r = daemonCall("iterm.capture")
        } else {
            guard st["running"]?.boolValue == true else { fail(L("iTerm2 is not running"), code: Exit.error) }
            guard let out = runLocalAppleScript(Snapshots.layoutScript) else { fail(L("cannot read iTerm"), code: Exit.error) }
            r = daemonCall("iterm.store_layout", ["applescript_output": .string(out)])
        }
        if opts.json { printJSON(r); return }
        if let id = r["stored"]?.intValue { print(L(format: "snapshot %lld saved", id)) } else { print(L("layout unchanged: nothing saved")) }
    }
}

struct RestartCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "restart",
        abstract: L("Restart open sessions in their tab, to load a new Claude Code version or model."))
    @Argument(help: ArgumentHelp(L("Sessions (IDs or prefixes)."))) var sessions: [String] = []
    @Flag(name: .long, help: ArgumentHelp(L("Every open session without a command running in the background."))) var all = false
    @Flag(name: .long, help: ArgumentHelp(L("Open sessions running an older Claude Code than the installed one."))) var outdated = false
    @Option(name: .long, help: ArgumentHelp(L("Model to resume with (--model), e.g. opus."))) var model: String?
    @Flag(name: .long, help: ArgumentHelp(L("List the open sessions and their version without restarting."))) var list = false
    @OptionGroup var opts: JSONOption

    func run() throws {
        let plan = daemonCall("sessions.restart_plan", [:])
        let items = plan["items"]?.arrayValue ?? []
        if list {
            if opts.json { printJSON(plan); return }
            print(L(format: "Installed Claude Code: %@", plan["installed"]?.stringValue ?? "?"))
            for i in items {
                let mark = i["outdated"]?.boolValue == true ? "↻" : " "
                print("\(mark) \(String(i["id"]?.stringValue?.prefix(8) ?? "?"))  \(i["version"]?.stringValue ?? "?")  \(i["title"]?.stringValue ?? "")")
            }
            return
        }
        var ids = sessions
        if all || outdated {
            ids += items.filter { $0["caution"] == nil || $0["caution"] == .null }
                .filter { !outdated || $0["outdated"]?.boolValue == true }
                .compactMap { $0["id"]?.stringValue }
        }
        guard !ids.isEmpty else { fail(L("specify sessions, --all or --outdated"), code: ExitCode.validationFailure.rawValue) }
        var p: [String: JSONValue] = ["ids": .array(ids.map { .string($0) }), "local_ok": true]
        if let model { p["model"] = .string(model) }
        _ = daemonCall("sessions.restart", .object(p))
        var shown = 0
        while true {
            Thread.sleep(forTimeInterval: 1)
            let st = daemonCall("sessions.restart_status", [:])
            let done = st["items"]?.arrayValue ?? []
            for i in done.dropFirst(shown) {
                print("\(String(i["id"]?.stringValue?.prefix(8) ?? "?"))  \(i["outcome"]?.stringValue ?? "?")  \(i["detail"]?.stringValue ?? "")")
            }
            shown = done.count
            if st["running"]?.boolValue != true { break }
        }
    }
}
