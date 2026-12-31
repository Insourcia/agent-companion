import AgtCore
import AgtLive
import AppKit
import ArgumentParser
import Foundation
import GRDB

// Reads: the database read-only, without going through the daemon (ticket 18).

func openReadOnly() -> DatabaseQueue {
    let paths = AgtPaths()
    guard FileManager.default.fileExists(atPath: paths.database.path) else {
        fail(L(format: "database missing (%@): the daemon has not indexed anything yet", paths.database.path), code: Exit.error)
    }
    do { return try AgtDatabase.openReader(paths: paths) } catch {
        fail(L(format: "cannot read the database: %@", "\(error)"), code: Exit.error)
    }
}

func emitJSON<T: Encodable>(_ key: String, _ value: T) {
    var o: [String: JSONValue] = ["schema_version": .int(Int64(AgtSchema.version))]
    o[key] = (try? JSONValue.from(value)) ?? .null
    printJSON(.object(o))
}

/// Designation of a session: full identifier, unique prefix or `--self`.
struct SessionRef: ParsableArguments {
    @Argument(help: ArgumentHelp(L("Full identifier or unique prefix of the session."))) var session: String?
    @Flag(name: .customLong("self"), help: ArgumentHelp(L("Current session (CLAUDE_SESSION_ID, otherwise the parent process)."))) var current = false

    func resolve(_ db: DatabaseQueue) -> String {
        if current {
            guard let id = currentSessionID(db) else { fail(L("current session not found"), code: Exit.notFound) }
            return id
        }
        guard let s = session else { fail(L("specify a session or --self"), code: ExitCode.validationFailure.rawValue) }
        do { return try db.read { try Queries.resolveSession($0, s) } } catch let e as Queries.Resolve {
            if case .ambiguous = e { fail(e.description, code: Exit.error) }
            fail(e.description, code: Exit.notFound)
        } catch { fail("\(error)", code: Exit.error) }
    }
}

/// `CLAUDE_SESSION_ID`, otherwise the first ancestor present in a profile's `sessions/<pid>.json` registry.
func currentSessionID(_ db: DatabaseQueue) -> String? {
    let env = ProcessInfo.processInfo.environment
    if let id = env["CLAUDE_SESSION_ID"] ?? env["CLAUDE_CODE_SESSION_ID"], !id.isEmpty { return id }
    let dirs = ((try? db.read { try ProfileRow.fetchAll($0) }) ?? []).map(\.configDir)
    var pid = getppid()
    for _ in 0..<12 {
        guard pid > 1 else { break }
        for d in dirs {
            let f = "\(d)/sessions/\(pid).json"
            if let data = FileManager.default.contents(atPath: f),
               let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let sid = o["sessionId"] as? String {
                return sid
            }
        }
        pid = parentPID(of: pid)
    }
    return nil
}

func parentPID(of pid: pid_t) -> pid_t {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.size
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return 0 }
    return info.kp_eproc.e_ppid
}

/// Relative duration ("3 h ago") and readable dates.
func ago(_ ms: Int64?) -> String {
    guard let ms else { return "—" }
    let s = Double(nowMs() - ms) / 1000
    if s < 60 { return L("just now") }
    if s < 3600 { return L(format: "%lld min ago", Int(s / 60)) }
    if s < 86400 { return L(format: "%lld h ago", Int(s / 3600)) }
    if s < 86400 * 30 { return L(format: "%lld d ago", Int(s / 86400)) }
    return dateString(ms)
}

func dateString(_ ms: Int64?) -> String {
    guard let ms else { return "—" }
    let f = DateFormatter()
    f.locale = Locale(identifier: "fr_FR")
    f.dateFormat = "dd/MM/yyyy HH:mm"
    return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
}

func stateSymbol(_ s: SessionState) -> String {
    switch s {
    case .live: return "●"
    case .inactive: return "◐"
    case .asleep: return "☾"
    case .stopped: return "○"
    case .readOnly: return "▫"
    }
}

/// `--since`: duration ("3d", "12h", "30m") or date YYYY-MM-DD.
func parseSince(_ s: String?) -> Int64? {
    guard let s, !s.isEmpty else { return nil }
    if let unit = s.last, let n = Double(s.dropLast()) {
        let mult: Double? = ["m": 60, "h": 3600, "d": 86400, "j": 86400, "w": 604800][String(unit)]
        if let mult { return nowMs() - Int64(n * mult * 1000) }
    }
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd"
    if let d = f.date(from: s) { return Int64(d.timeIntervalSince1970 * 1000) }
    fail(L("--since expects a duration (3d, 12h, 30m) or a date YYYY-MM-DD"), code: ExitCode.validationFailure.rawValue)
}

/// Display labels for wire values of the database (text fields, copy states, file operations, hit kinds).
func textFieldLabel(_ f: String) -> String {
    switch f {
    case "title": return L("Title")
    case "summary": return L("Summary")
    case "journal": return L("Journal")
    case "tags": return L("Tags")
    case "notes": return L("Notes")
    default: return f
    }
}

func copyStateLabel(_ s: String) -> String {
    switch s {
    case "identical": return L("identical")
    case "behind": return L("behind")
    case "diverged": return L("diverged")
    case "gone": return L("gone")
    default: return s
    }
}

func fileOpLabel(_ op: String) -> String {
    switch op {
    case "read": return L("read")
    case "edit": return L("edited")
    case "write": return L("written")
    default: return op
    }
}

func hitKindLabel(_ k: String) -> String {
    switch k {
    case "response": return L("response")
    case "tool": return L("tool")
    default: return k
    }
}

func pad(_ s: String, _ n: Int) -> String {
    s.count >= n ? String(s.prefix(n - 1)) + "…" : s + String(repeating: " ", count: n - s.count)
}

func humanBytes(_ b: Int64?) -> String {
    guard let b, b > 0 else { return "—" }
    let mb = Double(b) / 1_048_576
    return mb >= 1024 ? L(format: "%.1f GB", mb / 1024) : L(format: "%.0f MB", mb)
}

struct SessionsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "sessions", abstract: L("List the sessions of all profiles."))
    @Flag(name: .long, help: ArgumentHelp(L("Live sessions only."))) var live = false
    @Flag(name: .long, help: ArgumentHelp(L("Asleep sessions only."))) var asleep = false
    @Flag(name: .long, help: ArgumentHelp(L("Stopped sessions only."))) var stopped = false
    @Flag(name: .long, help: ArgumentHelp(L("Sessions you archived only."))) var archived = false
    @Flag(name: .long, help: ArgumentHelp(L("Pinned sessions only."))) var pinned = false
    @Option(name: .long, help: ArgumentHelp(L("Profile (label or folder)."))) var profile: String?
    @Option(name: .long, help: ArgumentHelp(L("Project (path or part of the path)."))) var project: String?
    @Option(name: .long, help: ArgumentHelp(L("Activity since (3d, 12h, YYYY-MM-DD)."))) var since: String?
    @Option(name: .long, help: ArgumentHelp(L("Maximum number of sessions."))) var limit: Int?
    @OptionGroup var opts: JSONOption

    func run() throws {
        let db = openReadOnly()
        var f = SessionFilter()
        f.scope = live ? .live : asleep ? .asleep : stopped ? .stopped : archived ? .archived : .all
        f.profile = profile; f.project = project; f.since = parseSince(since); f.limit = limit; f.pinnedOnly = pinned
        var list = try db.read { try Queries.sessions($0, filter: f) }
        fillITermTabs(&list)
        if opts.json { emitJSON("sessions", list); return }
        if list.isEmpty { print(L("No sessions.")); return }
        for s in list {
            let subs = s.subagentCount > 0 ? " (\(s.subagentCount))" : ""
            let tab = s.itermTab.map { "F\(s.itermWindow ?? 0)·O\($0)" } ?? (s.pid != nil ? "—" : "")
            let mark = s.isWaiting ? "✋" : s.isStalled ? "⚠️" : stateSymbol(s.state)
            print("\(mark) \(s.id.prefix(8))  \(pad(s.title + subs, 52)) \(live || s.pid != nil ? pad(tab, 10) : "") \(pad(s.projectName, 22)) \(pad(ago(s.lastMessageAt), 14)) \(String(format: "%5d", s.messageCount)) msg  \(s.profiles.joined(separator: ","))\(s.pinned ? "  📌" : "")\(s.isArchived ? "  🗄" : "")")
        }
    }
}

struct ShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: L("Details of a session."))
    @OptionGroup var ref: SessionRef
    @OptionGroup var opts: JSONOption

    func run() throws {
        let db = openReadOnly()
        let id = ref.resolve(db)
        guard let d = try db.read({ try Queries.detail($0, id: id) }) else { fail(L(format: "session %@ not found", id), code: Exit.notFound) }
        if opts.json { emitJSON("session", d); return }
        let s = d.summary
        print("\(s.title)")
        print("\(stateSymbol(s.state)) \(s.state.label) · \(s.id)")
        if let w = s.waitingFor { print("✋ \(Waiting.label(w, since: s.statusSince))") }
        if let at = s.wakeAt { print("⏰ " + L(format: "wakes at %@", ScheduledWake.time(at))) }
        if s.isStalled, let since = s.noOutputSince { print("⚠️ \(StallDetector.label(since: since))") }
        print(L(format: "project  %@", s.project ?? "—") + (s.gitBranch.map { " (\($0))" } ?? ""))
        print(L(format: "period   %@ → %@ · %lld messages · %lld tool calls", dateString(s.startedAt), dateString(s.lastMessageAt), s.messageCount, d.toolCallCount))
        if let e = s.endedAt { print(L(format: "closed   %@", dateString(e))) }
        if let a = s.archivedAt { print(L(format: "archived %@", dateString(a))) }
        print(L(format: "model    %@ · tokens %lld in / %lld out", s.model ?? "—", s.tokensIn, s.tokensOut) + (s.costUSD.map { L(format: " · %.2f $ at API prices", $0) } ?? ""))
        if let pid = s.pid { print(L(format: "process pid %lld · %@ · %@", Int64(pid), s.tty ?? L("no tty"), humanBytes(s.rssBytes))) }
        for t in d.texts where t.value != nil {
            print("\n\(textFieldLabel(t.field).uppercased()) (\(t.origin == .user ? L("edited by you") : L("generated")))\n\(t.value!)")
        }
        if !d.openPoints.isEmpty {
            print("\n" + L("OPEN ITEMS"))
            for (i, p) in d.openPoints.enumerated() { print("  \(i + 1). [\(p.done ? "x" : " ")] \(p.text)\(p.origin == "user" ? " (" + L("written by you") + ")" : "")") }
        }
        print("\n" + L("COPIES"))
        for c in d.copies where !c.isSubagent { print("  \(pad(c.profile, 12)) \(pad(copyStateLabel(c.state), 11)) \(humanBytes(c.size))  \(c.path)") }
        if !d.subagents.isEmpty {
            print("\n" + L("SUBAGENTS"))
            for a in d.subagents { print("  \(pad(a.type ?? "?", 18)) \(pad(a.model ?? "—", 20)) \(a.messageCount) msg  \(a.id)") }
        }
        if !d.files.isEmpty {
            print("\n" + L(format: "FILES TOUCHED (%lld)", d.files.count))
            for f in d.files.prefix(15) { print("  \(pad(fileOpLabel(f.op), 13)) ×\(f.count)  \(f.path)") }
        }
        if let r = d.resumeCommand { print("\n" + L("RESUME COMMAND") + "\n  \(r)") }
    }
}

struct ResumeCommandCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "resume-command", abstract: L("Command to resume a session."))
    @OptionGroup var ref: SessionRef
    @OptionGroup var opts: JSONOption

    func run() throws {
        let db = openReadOnly()
        let id = ref.resolve(db)
        guard let d = try db.read({ try Queries.detail($0, id: id) }) else { fail(L(format: "session %@ not found", id), code: Exit.notFound) }
        guard let cmd = d.resumeCommand else { fail(L("no transcript left: this session cannot be resumed"), code: Exit.error) }
        if opts.json { emitJSON("resume_command", cmd) } else { print(cmd) }
    }
}

struct SearchCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "search", abstract: L("Full-text search: prompts, responses, tool calls."))
    @Argument(help: ArgumentHelp(L("Query (terms, \"exact phrase\", OR, NOT, prefix*)."))) var query: [String]
    @Option(name: .long, help: ArgumentHelp(L("Project (path or part of the path)."))) var project: String?
    @Option(name: .long, help: ArgumentHelp(L("Profile (label or folder)."))) var profile: String?
    @Option(name: .long, help: ArgumentHelp(L("Since (3d, 12h, YYYY-MM-DD)."))) var since: String?
    @Option(name: .long, help: ArgumentHelp(L("Type: prompt, reponse, outil (repeatable)."))) var kind: [String] = []
    @Option(name: .long, help: ArgumentHelp(L("Maximum number of results (5 by default with --nl)."))) var limit: Int?
    @Flag(name: [.customLong("nl"), .customLong("modele")],
          help: ArgumentHelp(L("Natural-language question: the model picks the words, the index searches, the model ranks the sessions found.")))
    var nl = false
    @Option(name: .long, help: ArgumentHelp(L("With --nl: session to leave out (repeatable). The current session always is."))) var exclude: [String] = []
    @OptionGroup var opts: JSONOption

    func run() throws {
        if nl { return runNL() }
        let db = openReadOnly()
        var o = Queries.SearchOptions()
        o.project = project; o.profile = profile; o.since = parseSince(since); o.limit = limit ?? 50
        o.kinds = kind.isEmpty ? nil : kind
        let r: SearchResult
        do { r = try db.read { try Queries.search($0, query: query.joined(separator: " "), options: o) } } catch {
            fail(L(format: "invalid query: %@", "\(error)"), code: Exit.error)
        }
        if opts.json { emitJSON("search", r); return }
        let shown = r.groups.reduce(0) { $0 + $1.hits.count }
        print(L(format: "%lld results in %lld sessions", r.total, r.groups.count) + (shown < r.total ? " (" + L(format: "%lld shown", shown) + ")" : "") + " · \(String(format: "%.0f", r.elapsedMs)) ms")
        for g in r.groups {
            print("\n\(stateSymbol(g.session.state)) \(g.session.id.prefix(8))  \(g.session.title)  — \(g.session.projectName), \(g.session.profiles.joined(separator: ","))")
            for h in g.hits.prefix(5) { print("    \(pad(hitKindLabel(h.kind), 8)) \(dateString(h.ts))  \(h.snippet)") }
            if g.hits.count > 5 { print("    … " + L(format: "%lld more", g.hits.count - 5)) }
        }
        if r.groups.isEmpty { print(L("Thinking, tool outputs and subagents are not indexed.")) }
    }

    /// Search by the model, through the daemon (it holds the LLM engine and its keys).
    func runNL() {
        let db = openReadOnly()
        var p: [String: JSONValue] = ["question": .string(query.joined(separator: " ")), "trigger": "cli"]
        if let project { p["project"] = .string(project) }
        if let profile { p["profile"] = .string(profile) }
        if let s = parseSince(since) { p["since"] = .int(s) }
        if let limit { p["limit"] = .int(Int64(limit)) }
        // The session the search starts from contains the question: it would find itself.
        let excluded = exclude + [currentSessionID(db)].compactMap { $0 }
        if !excluded.isEmpty { p["exclude"] = .array(excluded.map { .string($0) }) }
        let r = daemonCallLong("search.nl", .object(p))
        if opts.json { emitJSON("search_nl", r); return }
        let queries = r["queries"]?.stringArray ?? []
        print(L("Queries: ") + queries.map { L(format: "“%@”", $0) }.joined(separator: " · "))
        if r["since"]?.intValue != nil || r["until"]?.intValue != nil {
            print(L(format: "Period: %@ → %@", dateString(r["since"]?.intValue), dateString(r["until"]?.intValue)))
        }
        let results = r["results"]?.arrayValue ?? []
        let ranked = r["ranked"]?.boolValue == true
        let secs = String(format: "%.1f", (r["elapsedMs"]?.doubleValue ?? 0) / 1000)
        let candidates = r["candidateCount"]?.intValue ?? 0
        let echoes = r["echoesDropped"]?.intValue ?? 0
        let plural = results.count > 1 ? "s" : ""
        print((ranked ? L(format: "%1$lld session%2$@ picked by the model", results.count, plural)
                      : L(format: "%1$lld session%2$@ ranked by the index", results.count, plural))
              + " " + L(format: "out of %1$lld candidate%2$@", candidates, candidates > 1 ? "s" : "")
              + (echoes > 0 ? " · " + (echoes > 1 ? L(format: "%lld search echoes dropped", echoes) : L("1 search echo dropped")) : "") + " · \(secs) s")
        for h in results { printNLHit(h, detailed: true) }
        let others = r["others"]?.arrayValue ?? []
        if !others.isEmpty {
            print("\n" + L("Other sessions where the words appear:"))
            for h in others.prefix(5) { printNLHit(h, detailed: false) }
        }
        for n in r["notes"]?.stringArray ?? [] { print("\n⚠︎ \(n)") }
    }

    func printNLHit(_ h: JSONValue, detailed: Bool) {
        let s = h["session"]
        let state = (s?["state"]?.stringValue).flatMap(SessionState.init(rawValue:)).map(stateSymbol) ?? "?"
        let id = String((s?["id"]?.stringValue ?? "?").prefix(8))
        let where_ = [s?["project"]?.stringValue.map { ($0 as NSString).lastPathComponent }, (s?["profiles"]?.stringArray ?? []).joined(separator: ",")]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        let last = dateString(s?["lastMessageAt"]?.intValue)
        guard detailed else {
            print("  \(state) \(id)  \(s?["title"]?.stringValue ?? "")  — \(where_), \(last)")
            return
        }
        print("\n\(state) \(id)  \(s?["title"]?.stringValue ?? "")  — \(where_), \(last)")
        if let reason = h["reason"]?.stringValue { print("    " + L(format: "why: %@", reason)) }
        if let e = h["excerpt"] {
            print("    \(pad(e["kind"]?.stringValue == "prompt" ? "prompt" : L("response"), 8)) \(dateString(e["ts"]?.intValue))  \(e["snippet"]?.stringValue ?? "")")
        }
        if let cmd = h["resumeCommand"]?.stringValue { print("    " + L(format: "resume: %@", cmd)) }
    }
}

struct DaemonReindexCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "reindex", abstract: L("Clear and rebuild one session or the whole database, and the index."))
    @Option(name: .long, help: ArgumentHelp(L("A single session (identifier or prefix)."))) var session: String?
    @OptionGroup var opts: JSONOption

    func run() throws {
        var params: [String: JSONValue] = [:]
        if let s = session { params["session"] = .string(s) }
        let r = daemonCall("daemon.reindex", .object(params))
        if opts.json { printJSON(.object(["schema_version": .int(Int64(AgtSchema.version)), "reindex": r])); return }
        print(L(format: "reindexed: %lld files, %lld messages, %lld errors, %lld ms", r["files"]?.intValue ?? 0, r["inserted"]?.intValue ?? 0, r["errors"]?.intValue ?? 0, r["elapsed_ms"]?.intValue ?? 0))
    }
}

/// iTerm tabs of live sessions. The daemon matches them itself when it has the "Automation"
/// permission; otherwise the CLI, which runs in iTerm, reads the list and matches by tty.
func fillITermTabs(_ list: inout [SessionSummary]) {
    guard list.contains(where: { $0.pid != nil && $0.itermSessionID == nil && $0.tty != nil }) else { return }
    for kind in TerminalKind.allCases {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: kind.bundleID).isEmpty,
              let out = runLocalAppleScript(kind.listSessions()) else { continue }
        let tabs = Scripts.parseSessions(out)
        // Stable window rank: order of window identifiers.
        let windows = Array(Set(tabs.map(\.window))).sorted()
        for i in list.indices where list[i].pid != nil && list[i].itermSessionID == nil {
            guard let tty = list[i].tty, let t = tabs.first(where: { $0.tty == tty }) else { continue }
            list[i].itermSessionID = t.id
            list[i].itermWindow = (windows.firstIndex(of: t.window) ?? 0) + 1
            list[i].itermTab = t.tab
        }
    }
}
