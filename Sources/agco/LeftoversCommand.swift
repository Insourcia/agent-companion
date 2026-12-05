import AgtCore
import ArgumentParser
import Foundation

/// `agco leftovers`: what closed sessions left running (dev servers, watchers, browsers, detached scripts),
/// stopping it, auto-clean and protected words. Everything goes through the daemon.
struct LeftoversCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "leftovers",
        abstract: L("Processes that closed sessions left running: list, stop, auto-clean, protected words."),
        subcommands: [LeftoversListCommand.self, LeftoversKillCommand.self, LeftoversProtectCommand.self,
                      LeftoversUnprotectCommand.self, LeftoversAutoCommand.self, LeftoversHistoryCommand.self],
        defaultSubcommand: LeftoversListCommand.self)
}

/// State of the session a group of leftovers comes from, in words.
func leftoverStateLabel(_ state: String?) -> String {
    switch state {
    case "asleep": return L("asleep")
    case "open": return L("open again")
    case "closed": return L("ended")
    default: return L("unknown session")
    }
}

func leftoverSettingsLine(_ s: JSONValue?) -> String {
    let auto = s?["auto_clean"]?.boolValue == true
        ? L(format: "auto-clean on, after %lld min", Int64((s?["delay_minutes"]?.doubleValue ?? 10).rounded()))
        : L("auto-clean off (agco leftovers auto on)")
    let words = s?["protected"]?.stringArray ?? []
    return auto + " · " + (words.isEmpty ? L("no protected word") : L(format: "protected: %@", words.joined(separator: ", ")))
}

struct LeftoversListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list",
        abstract: L("Processes left running by closed sessions, grouped by session."))
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("leftovers.list", ["fresh": true])
        if opts.json { printJSON(r); return }
        let groups = r["groups"]?.arrayValue ?? []
        let count = r["count"]?.intValue ?? 0
        guard count > 0 else {
            print(L("Nothing left running by closed sessions."))
            print(leftoverSettingsLine(r["settings"]))
            return
        }
        print(count == 1 ? L(format: "1 process left running by a closed session · %@", humanBytes(r["memory_bytes"]?.intValue))
                         : L(format: "%lld processes left running by closed sessions · %@", count, humanBytes(r["memory_bytes"]?.intValue)))
        let now = Int64(Date().timeIntervalSince1970)
        for g in groups {
            let sid = g["session_id"]?.stringValue
            let title = g["title"]?.stringValue ?? (sid.map { String($0.prefix(8)) } ?? L("Unknown session"))
            var head = [title]
            if let sid, g["title"]?.stringValue != nil { head.append(String(sid.prefix(8))) }
            if sid != nil { head.append(leftoverStateLabel(g["state"]?.stringValue)) }
            head.append(humanBytes(g["memory_bytes"]?.intValue))
            print("\n" + head.joined(separator: " · "))
            for x in g["processes"]?.arrayValue ?? [] {
                let age = formatSpan(max(0, now - (x["start_sec"]?.intValue ?? now)))
                let ports = (x["ports"]?.arrayValue ?? []).compactMap(\.intValue).map { ":\($0)" }.joined(separator: " ")
                let extra = (x["members"]?.arrayValue?.count ?? 0)
                let more = extra > 0 ? "  " + (extra == 1 ? L("+1 process") : L(format: "+%lld processes", Int64(extra))) : ""
                print("  \(pad("\(x["pid"]?.intValue ?? 0)", 7)) \(pad(humanBytes(x["memory_bytes"]?.intValue), 9)) \(pad(age, 7)) \(pad(ports, 12)) \(x["command"]?.stringValue ?? "")\(more)")
            }
        }
        print("\n" + leftoverSettingsLine(r["settings"]))
        print(L("Stop: agco leftovers kill <pid> | --session <id> | --all"))
    }
}

struct LeftoversKillCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "kill",
        abstract: L("Stop leftover processes: SIGTERM, then SIGKILL after 3 s, with what they started."))
    @Argument(help: ArgumentHelp(L("Process (pid) to stop, with what it started."))) var pid: Int32?
    @Option(name: .long, help: ArgumentHelp(L("Stop what this session left running (id, prefix, or unknown)."))) var session: String?
    @Flag(name: .long, help: ArgumentHelp(L("Stop everything closed sessions left running (protected processes are never listed)."))) var all = false
    @OptionGroup var opts: JSONOption

    func validate() throws {
        let n = [pid != nil, session != nil, all].filter { $0 }.count
        guard n == 1 else { throw ValidationError(L("give a pid, --session or --all")) }
    }

    func run() throws {
        var p: [String: JSONValue] = [:]
        if let pid { p["pid"] = .int(Int64(pid)) }
        if let session { p["session"] = .string(session) }
        if all { p["all"] = true }
        let r = daemonCall("leftovers.kill", .object(p))
        if opts.json { printJSON(r); return }
        let stopped = r["stopped"]?.arrayValue ?? []
        guard !stopped.isEmpty else { print(L("Nothing left running by closed sessions.")); return }
        for s in stopped {
            let n = s["processes"]?.intValue ?? 0
            let left = s["still_running"]?.intValue ?? 0
            var line = L(format: "stopped %@ (pid %lld): %@", s["name"]?.stringValue ?? "?", s["pid"]?.intValue ?? 0, humanBytes(s["freed_bytes"]?.intValue))
            if n > 1 { line += " · " + L(format: "%lld processes", n) }
            if left > 0 { line += " · " + L(format: "%lld still running", left) }
            print(line)
        }
        print(L(format: "memory freed: %@", humanBytes(r["freed_bytes"]?.intValue)))
    }
}

struct LeftoversProtectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "protect",
        abstract: L("Never stop a process whose command line contains this word; without a word, list the protected words."))
    @Argument(help: ArgumentHelp(L("Word (case ignored)."))) var words: [String] = []
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = words.isEmpty ? daemonCall("leftovers.settings") : daemonCall("leftovers.settings", ["protect": .array(words.map { .string($0) })])
        if opts.json { printJSON(r); return }
        let list = r["protected"]?.stringArray ?? []
        print(list.isEmpty ? L("no protected word") : L(format: "protected: %@", list.joined(separator: ", ")))
    }
}

struct LeftoversUnprotectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "unprotect", abstract: L("Remove protected words."))
    @Argument(help: ArgumentHelp(L("Words to remove."))) var words: [String] = []
    @Flag(name: .long, help: ArgumentHelp(L("Go back to the default list."))) var reset = false
    @OptionGroup var opts: JSONOption

    func validate() throws {
        guard reset || !words.isEmpty else { throw ValidationError(L("give a word, or --reset")) }
    }

    func run() throws {
        var r = JSONValue.null
        if reset {
            let defaults = daemonCall("leftovers.settings")["default_protected"]?.stringArray ?? []
            r = daemonCall("leftovers.settings", ["protected": .array(defaults.map { .string($0) })])
        }
        if !words.isEmpty { r = daemonCall("leftovers.settings", ["unprotect": .array(words.map { .string($0) })]) }
        if opts.json { printJSON(r); return }
        let list = r["protected"]?.stringArray ?? []
        print(list.isEmpty ? L("no protected word") : L(format: "protected: %@", list.joined(separator: ", ")))
    }
}

struct LeftoversAutoCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "auto",
        abstract: L("Auto-clean: stop leftover processes on their own after a delay (off by default)."))
    @Argument(help: ArgumentHelp(L("on or off; without a value, shows the setting."))) var state: String?
    @Option(name: .long, help: ArgumentHelp(L("Minutes a process stays left behind before it is stopped (1 to 1440)."))) var delay: Double?
    @OptionGroup var opts: JSONOption

    func validate() throws {
        if let state, !["on", "off"].contains(state) { throw ValidationError(L("expected value: on or off")) }
    }

    func run() throws {
        var p: [String: JSONValue] = [:]
        if let state { p["auto_clean"] = .bool(state == "on") }
        if let delay { p["delay_minutes"] = .double(delay) }
        let r = daemonCall("leftovers.settings", .object(p))
        if opts.json { printJSON(r); return }
        print(leftoverSettingsLine(r))
    }
}

struct LeftoversHistoryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "history", abstract: L("What was stopped, and why (14 days at most)."))
    @Option(name: .long, help: ArgumentHelp(L("Number of days (1 to 14)."))) var days: Int = 14
    @OptionGroup var opts: JSONOption

    func run() throws {
        let r = daemonCall("leftovers.history", ["days": .int(Int64(days))])
        if opts.json { printJSON(r); return }
        let rows = r.arrayValue ?? []
        guard !rows.isEmpty else { print(L("Nothing stopped over this period.")); return }
        let df = DateFormatter(); df.dateFormat = "dd/MM HH:mm"
        var total: Int64 = 0
        for x in rows {
            total += x["freed_bytes"]?.intValue ?? 0
            let at = df.string(from: Date(timeIntervalSince1970: Double(x["at"]?.intValue ?? 0) / 1000))
            let reason = x["reason"]?.stringValue == "auto" ? L("auto") : L("by hand")
            let session = x["title"]?.stringValue ?? x["session_id"]?.stringValue.map { String($0.prefix(8)) } ?? L("unknown session")
            print("  \(at)  \(pad(reason, 8)) \(pad(humanBytes(x["freed_bytes"]?.intValue), 9)) \(pad(x["name"]?.stringValue ?? "?", 16)) \(session)")
        }
        print(L(format: "%lld stops · %@ freed", Int64(rows.count), humanBytes(total)))
    }
}
