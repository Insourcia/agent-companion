import AgtCore
import Darwin
import Foundation

/// Processes that closed Claude Code sessions left running: dev servers, watchers, automation browsers, detached
/// scripts. A leftover is a process tree adopted by launchd (ppid 1) whose Claude Code process is gone. Two traces
/// say which session started it:
/// - snapshots: each live scan remembers the descendants of every live `claude` process (`LeftoverTracker`); once
///   that process is gone, those still running with the same start time are its leftovers;
/// - the environment, for what no snapshot saw (detached between two scans, started before the daemon): Claude
///   Code sets `CLAUDECODE=1`, `CLAUDE_CODE_SESSION_ID` and `CLAUDE_PID` on everything it starts. macOS hides the
///   environment of its own programs (`/bin/zsh`, `/usr/bin/tail`): for those, a standard output still going to a
///   task output file of Claude Code (`…/claude-<uid>/<project>/<session>/tasks/…`) names the session.
/// The two traces and the safety rules come from seshka (MIT), written again for this daemon's scans.
public enum Leftovers {
    /// A process as identified across scans: the start time rules out a reused PID.
    public struct Key: Hashable, Sendable, Codable {
        public var pid: pid_t
        public var start: Int
        public init(pid: pid_t, start: Int) { self.pid = pid; self.start = start }
        public init(_ p: Processes.Info) { pid = p.pid; start = p.startSec }
    }

    /// The live Claude Code process a remembered process was seen under.
    public struct Owner: Sendable, Hashable {
        public var sessionID: String
        public var claude: Key
        public var cwd: String?
        public init(sessionID: String, claude: Key, cwd: String?) { self.sessionID = sessionID; self.claude = claude; self.cwd = cwd }
    }

    /// What is read once per process and cached by `Key`: path, command line, Claude Code's marker variables.
    public struct Details: Sendable, Hashable {
        public var path: String
        public var arguments: [String]
        /// `CLAUDECODE=1` in the environment.
        public var marked = false
        public var sessionID: String?
        public var claudePID: pid_t?
        /// Session whose task output file the process still writes to (environment hidden by macOS).
        public var outputSession: String?

        public init(path: String, arguments: [String], marked: Bool = false, sessionID: String? = nil, claudePID: pid_t? = nil,
                    outputSession: String? = nil) {
            self.path = path; self.arguments = arguments; self.marked = marked; self.sessionID = sessionID
            self.claudePID = claudePID; self.outputSession = outputSession
        }

        /// Executable and arguments, as matched against protected words.
        public var commandLine: String { ([path] + arguments.dropFirst()).joined(separator: " ") }
    }

    /// How the session of a leftover is known.
    public enum Source: String, Sendable, Codable {
        /// Seen under the session's `claude` process by a scan.
        case snapshot
        /// `CLAUDECODE=1` (and `CLAUDE_CODE_SESSION_ID` when present) in its environment.
        case environment
        /// Its output still goes to a task output file of the session.
        case output
    }

    /// A leftover tree: its root, adopted by launchd, and the processes the root started since.
    public struct Found: Sendable, Hashable {
        public var root: Processes.Info
        public var members: [Processes.Info]
        public var sessionID: String?
        public var source: Source
        /// Folder of the session that started it (snapshots only).
        public var sessionCwd: String?
        public var key: Key { Key(root) }
    }

    /// Why a process is never a leftover.
    public enum Exclusion: String, Sendable, Codable {
        /// Agent Companion itself: app, `agcod`, `agco`, `agco-node`, the MCP relay.
        case own
        /// A Claude Code process: a session of its own, never another one's leftover.
        case claude
        /// An interactive shell, or `login`: what hosts a terminal tab.
        case terminal
        /// A program of macOS (`/System`, `/usr/libexec`, `/usr/sbin`, `/sbin`, `/Library/Apple`).
        case system
        /// An installed application (iTerm, an editor) started from a session, unless it was started for automation.
        case application
        /// Its command line contains a protected word.
        case protected
    }

    /// Protected words on a fresh install. `portly` and `tmux`: supervisors whose daemon, started from a session,
    /// carries `CLAUDECODE=1` and hosts other work. `limactl` and `colima`: the virtual machine behind Docker,
    /// whose loss stops every container. `gpg-agent` and `ssh-agent`: key caches tools start on demand and keep
    /// on purpose after the session, whose loss asks for a passphrase again. `dev-browser`: its daemon and browser
    /// outlive the session that started them by design, to keep the pages and logins the next session reuses.
    public static let defaultProtected = ["portly", "tmux", "limactl", "colima", "gpg-agent", "ssh-agent", "dev-browser"]

    static let ownNames: Set<String> = ["agcod", "agco", "agco-node", "AgentCompanion", "AgtApp"]
    static let shells: Set<String> = ["zsh", "bash", "sh", "fish", "tcsh", "csh", "ksh", "dash", "nu", "elvish", "xonsh"]
    static let systemPrefixes = ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/"]
    /// Command-line flags of a browser driven by Playwright, Puppeteer or Selenium.
    static let automationFlags = ["--remote-debugging-port", "--remote-debugging-pipe", "--headless", "--juggler",
                                  "--inspector-pipe", "--marionette"]

    // MARK: Rules

    public static func isSystem(path: String) -> Bool {
        path.isEmpty || systemPrefixes.contains { path.hasPrefix($0) }
    }

    /// A shell that waits for typed commands (no `-c`, no script), or a login shell (`-zsh`).
    public static func isInteractiveShell(comm: String, arguments: [String]) -> Bool {
        let name = comm.hasPrefix("-") ? String(comm.dropFirst()) : comm
        guard shells.contains(name) else { return false }
        if comm.hasPrefix("-") || arguments.first?.hasPrefix("-") == true { return true }
        for a in arguments.dropFirst() {
            if a == "--command" || a.hasPrefix("--command=") { return false }
            guard a.hasPrefix("-") else { return false }               // a script to run
            if !a.hasPrefix("--") && a.dropFirst().contains("c") { return false }  // -c, -lc, -ic
        }
        return true
    }

    /// Executable inside an application bundle, other than a browser started for automation, an app under
    /// `node_modules` (Electron in development) or in a cache (browsers downloaded by Playwright, Puppeteer).
    public static func isInstalledApplication(path: String, arguments: [String]) -> Bool {
        guard path.contains(".app/Contents/") else { return false }
        if path.contains("/node_modules/") || path.contains("/Library/Caches/") || path.contains("/.cache/") { return false }
        return !arguments.contains { a in automationFlags.contains { a == $0 || a.hasPrefix($0 + "=") || a.hasPrefix($0 + "-") } }
    }

    /// Claude Code's executable: `claude`, or a version file under `…/claude/versions/` (the native install runs
    /// its child sessions from there, named `2.1.337`), or the former npm package.
    public static func isClaudePath(_ path: String) -> Bool {
        (path as NSString).lastPathComponent == "claude" || path.contains("/claude/versions/")
    }

    /// Process name that may be Claude Code: `claude`, or a version number (`2.1.337`), to confirm by its path.
    public static func mayBeClaude(comm: String) -> Bool {
        comm == "claude" || (comm.first?.isNumber == true && comm.allSatisfy { $0.isNumber || $0 == "." } && comm.contains("."))
    }

    static func isClaude(_ p: Processes.Info, _ d: Details) -> Bool {
        p.comm == "claude" || isClaudePath(d.path) || d.arguments.contains { $0.contains("@anthropic-ai/claude-code") }
    }

    /// Normalized protected words: lowercased, trimmed, empty ones dropped.
    public static func normalize(_ words: [String]) -> [String] {
        var out: [String] = []
        for w in words.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }) where !w.isEmpty && !out.contains(w) {
            out.append(w)
        }
        return out
    }

    public static func protectedWord(_ d: Details, words: [String]) -> String? {
        let line = d.commandLine.lowercased()
        return words.first { line.contains($0) }
    }

    /// Why this process can never be a leftover. The location rules (`system`, `application`) apply to the root
    /// of a tree only: whatever a leftover started goes with it.
    public static func exclusion(_ p: Processes.Info, _ d: Details, words: [String], root: Bool) -> Exclusion? {
        if ownNames.contains(p.comm) || d.path.contains("/Agent Companion.app/") { return .own }
        if isClaude(p, d) { return .claude }
        if p.comm == "login" || isInteractiveShell(comm: p.comm, arguments: d.arguments) { return .terminal }
        if protectedWord(d, words: words) != nil { return .protected }
        if root {
            if isSystem(path: d.path) { return .system }
            if isInstalledApplication(path: d.path, arguments: d.arguments) { return .application }
        }
        return nil
    }

    // MARK: Detection

    public struct Input {
        public var table: [Processes.Info]
        /// Live Claude Code processes (pid: start time): registry sessions and every `claude` process of the table.
        public var liveClaude: [pid_t: Int]
        /// Ids of the live sessions.
        public var liveSessions: Set<String>
        public var remembered: [Key: Owner]
        /// Agent Companion's processes: never leftovers, and neither is anything they started.
        public var ownPIDs: Set<pid_t>
        public var words: [String]

        public init(table: [Processes.Info], liveClaude: [pid_t: Int], liveSessions: Set<String>, remembered: [Key: Owner],
                    ownPIDs: Set<pid_t>, words: [String]) {
            self.table = table; self.liveClaude = liveClaude; self.liveSessions = liveSessions; self.remembered = remembered
            self.ownPIDs = ownPIDs; self.words = words
        }
    }

    static func childrenMap(_ table: [Processes.Info]) -> [pid_t: [Processes.Info]] {
        var children: [pid_t: [Processes.Info]] = [:]
        for p in table { children[p.ppid, default: []].append(p) }
        return children
    }

    static func walk(_ pid: pid_t, _ children: [pid_t: [Processes.Info]], stop: (Processes.Info) -> Bool = { _ in false }) -> [Processes.Info] {
        var out: [Processes.Info] = []
        var stack = children[pid] ?? []
        var seen = Set<pid_t>()
        while let p = stack.popLast() {
            guard p.pid > 1, seen.insert(p.pid).inserted, !stop(p) else { continue }
            out.append(p)
            stack += children[p.pid] ?? []
        }
        return out
    }

    /// Leftover trees of a process table. `details` reads a process once (the tracker caches it); it is called only
    /// for processes adopted by launchd that no snapshot explains, and for the trees found.
    public static func find(_ input: Input, details: (Processes.Info) -> Details) -> [Found] {
        let byPID = Dictionary(input.table.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let children = childrenMap(input.table)
        var shielded = Set<pid_t>()
        for pid in input.ownPIDs {
            shielded.insert(pid)
            for d in walk(pid, children) { shielded.insert(d.pid) }
        }
        for (pid, start) in input.liveClaude where byPID[pid]?.startSec == start {
            shielded.insert(pid)
            for d in walk(pid, children) { shielded.insert(d.pid) }
        }
        func claudeAlive(_ k: Key) -> Bool { byPID[k.pid]?.startSec == k.start }

        var out: [Found] = []
        for p in input.table where p.ppid == 1 && !shielded.contains(p.pid) {
            let key = Key(p)
            var found: Found?
            if let o = input.remembered[key] {
                // Detached on purpose by a session still open: its own work.
                if claudeAlive(o.claude) { continue }
                found = Found(root: p, members: [], sessionID: o.sessionID, source: .snapshot, sessionCwd: o.cwd)
            } else {
                let d = details(p)
                if d.marked {
                    if let cp = d.claudePID {
                        // The Claude Code process it names still runs (and started before it: not a reused PID).
                        if let s = input.liveClaude[cp], byPID[cp]?.startSec == s, s <= p.startSec { continue }
                    } else if let sid = d.sessionID, input.liveSessions.contains(sid) {
                        continue
                    }
                    found = Found(root: p, members: [], sessionID: d.sessionID, source: .environment, sessionCwd: nil)
                } else if let sid = d.outputSession {
                    if input.liveSessions.contains(sid) { continue }
                    found = Found(root: p, members: [], sessionID: sid, source: .output, sessionCwd: nil)
                }
            }
            guard var f = found, exclusion(p, details(p), words: input.words, root: true) == nil else { continue }
            f.members = walk(p.pid, children)
            // A protected process, a terminal or a session anywhere in the tree spares all of it.
            if f.members.contains(where: { exclusion($0, details($0), words: input.words, root: false) != nil }) { continue }
            out.append(f)
        }
        return out.sorted { $0.root.startSec != $1.root.startSec ? $0.root.startSec < $1.root.startSec : $0.root.pid < $1.root.pid }
    }

    // MARK: Reading a process

    static let outputPattern = try! NSRegularExpression(pattern: "/claude-\\d+/[^/]+/([0-9a-fA-F]{8}-[0-9a-fA-F-]{27})/tasks/[^/]+$")

    /// Session named by a task output file path of Claude Code.
    public static func outputSession(_ path: String) -> String? {
        let r = NSRange(path.startIndex..., in: path)
        guard let m = outputPattern.firstMatch(in: path, range: r), let g = Range(m.range(at: 1), in: path) else { return nil }
        return String(path[g])
    }

    /// Reads what the rules need. macOS programs are not opened further: they never carry the markers.
    public static func read(_ p: Processes.Info) -> Details {
        let path = Processes.path(p.pid) ?? ""
        guard !isSystem(path: path) else { return Details(path: path, arguments: []) }
        let line = Processes.commandLine(p.pid)
        let env = line?.environment ?? [:]
        var d = Details(path: path, arguments: line?.arguments ?? [])
        d.marked = env["CLAUDECODE"] == "1"
        d.sessionID = env["CLAUDE_CODE_SESSION_ID"].flatMap { $0.isEmpty ? nil : $0 }
        d.claudePID = env["CLAUDE_PID"].flatMap { pid_t($0) }
        if env.isEmpty {
            for fd: Int32 in [1, 2] {
                if let f = Processes.filePath(p.pid, descriptor: fd), let s = outputSession(f) { d.outputSession = s; break }
            }
        }
        return d
    }

    // MARK: Stopping

    /// The process still runs with this start time (a zombie waiting for its parent has ended).
    public static func running(_ k: Key) -> Bool {
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, k.pid]
        guard sysctl(&mib, 4, &kp, &size, nil, 0) == 0, size > 0, kp.kp_proc.p_pid == k.pid else { return false }
        return Int(kp.kp_proc.p_starttime.tv_sec) == k.start && kp.kp_proc.p_stat != CChar(SZOMB)
    }

    /// SIGTERM to each process, then SIGKILL to those still running after `grace` seconds. Every signal is sent
    /// only if the pid still has the start time it was listed with: a reused pid is never signaled. Returns the
    /// processes signaled and, among them, those that ended.
    public static func terminate(_ keys: [Key], grace: TimeInterval) -> (signaled: Set<Key>, ended: Set<Key>) {
        var signaled = Set<Key>()
        for k in keys where running(k) {
            if kill(k.pid, SIGTERM) == 0 { signaled.insert(k) }
        }
        guard !signaled.isEmpty else { return ([], []) }
        let deadline = Date().addingTimeInterval(grace)
        while Date() < deadline, signaled.contains(where: running) { usleep(100_000) }
        for k in signaled where running(k) { kill(k.pid, SIGKILL) }
        let reaped = Date().addingTimeInterval(1)
        while Date() < reaped, signaled.contains(where: running) { usleep(50_000) }
        return (signaled, signaled.filter { !running($0) })
    }

    // MARK: Presentation

    /// What a leftover runs, in a few words: the command Claude Code wrapped in its shell (`eval '…'`), otherwise
    /// the program's name followed by its arguments.
    public static func shortCommand(_ d: Details, comm: String) -> String {
        let args = d.arguments
        let joined = args.joined(separator: " ")
        if shells.contains(comm), let start = joined.range(of: " eval '") {
            var inner = joined[start.upperBound...]
            if let end = inner.range(of: "' < /dev/null", options: .backwards) ?? inner.range(of: "'", options: .backwards) {
                inner = inner[..<end.lowerBound]
            }
            let text = inner.replacingOccurrences(of: "'\"'\"'", with: "'")
            if !text.isEmpty { return collapse(text) }
        }
        let name = ((args.first ?? (d.path.isEmpty ? comm : d.path)) as NSString).lastPathComponent
        return collapse(([name.isEmpty ? comm : name] + args.dropFirst()).joined(separator: " "))
    }

    static func collapse(_ s: String) -> String {
        s.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).joined(separator: " ")
    }

    /// Session a leftover with no session id belongs to, from its folder: among the sessions of that folder
    /// (id, start, last message, in ms), the latest one started before the process, preferring those still active
    /// when it started. Nil when no session of the folder had started yet.
    public static func attribute(processStart: Int64, sessions: [(id: String, startedAt: Int64?, lastMessageAt: Int64?)]) -> String? {
        let slack: Int64 = 60_000
        let before = sessions.filter { ($0.startedAt ?? Int64.max) <= processStart + slack }
        let active = before.filter { ($0.lastMessageAt ?? 0) >= processStart - slack }
        let pool = active.isEmpty ? before : active
        return pool.max { ($0.startedAt ?? 0, $0.id) < ($1.startedAt ?? 0, $1.id) }?.id
    }
}

/// A leftover tree as the socket returns it: the root (what the user sees and kills), the processes it started,
/// and what they hold (filled by the list, not by the scan).
public struct Leftover: Codable, Sendable, Hashable {
    public struct Member: Codable, Sendable, Hashable {
        public var pid: Int32
        public var start_sec: Int
        public var name: String
    }

    public var pid: Int32
    public var start_sec: Int
    public var name: String
    public var command: String
    public var session_id: String?
    /// snapshot, environment, output, or folder when attributed by its current folder.
    public var source: String
    /// First scan that found it left behind (ms).
    public var since: Int64
    public var members: [Member]
    public var cwd: String?
    public var memory_bytes: Int64?
    public var rss_bytes: Int64?
    public var ports: [Int]?

    public var key: Leftovers.Key { Leftovers.Key(pid: pid, start: start_sec) }
    public var keys: [Leftovers.Key] { [key] + members.map { Leftovers.Key(pid: $0.pid, start: $0.start_sec) } }
}
