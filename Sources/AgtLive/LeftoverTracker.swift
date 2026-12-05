import AgtCore
import Darwin
import Foundation

/// Fed by every live scan (`LiveService`, every 5 s) with the process table it already read: remembers the
/// descendants of each live Claude Code process, then finds the leftover trees (`Leftovers.find`).
///
/// Kept cheap for a daemon that runs all day: one table per scan, no read for a remembered process (the
/// session's folder stands for its own), and a process adopted by launchd is opened once (path, command line,
/// environment), cached by pid and start time until it ends.
public final class LeftoverTracker: @unchecked Sendable {
    let lock = NSLock()
    var remembered: [Leftovers.Key: Leftovers.Owner] = [:]
    var details: [Leftovers.Key: Leftovers.Details] = [:]
    /// Processes whose name may be Claude Code's (`2.1.337`), confirmed by their path once.
    var claudeLike: [Leftovers.Key: Bool] = [:]
    var since: [Leftovers.Key: Int64] = [:]
    var found: [Leftovers.Found] = []
    var words = Leftovers.defaultProtected
    /// Processes of Agent Companion besides those named after it: the daemon (and the `claude -p` it runs).
    public var ownPIDs: Set<pid_t> = [getpid()]
    /// Reads a process (path, command line, environment); a fake one in tests.
    var reader: (Processes.Info) -> Leftovers.Details = Leftovers.read
    var pathOf: (pid_t) -> String? = Processes.path

    public init() {}

    /// Protected words (normalized); they apply from the next scan.
    public func setProtected(_ list: [String]) {
        lock.withLock { words = Leftovers.normalize(list) }
    }

    public func protectedWords() -> [String] { lock.withLock { words } }

    /// One scan: `table` is the process table of the pass, `sessions` every live session of the registry
    /// (including the app's own `claude -p` runs, whose trees are spared like any session's).
    public func observe(table: [Processes.Info], sessions: [LiveSession], now: Int64 = nowMs()) {
        lock.lock(); defer { lock.unlock() }
        let present = Set(table.map(Leftovers.Key.init))
        remembered = remembered.filter { present.contains($0.key) }
        details = details.filter { present.contains($0.key) }
        claudeLike = claudeLike.filter { present.contains($0.key) }

        var liveClaude: [pid_t: Int] = [:]
        for s in sessions { liveClaude[s.entry.pid] = s.startSec }
        for p in table where Leftovers.mayBeClaude(comm: p.comm) && isClaude(p) { liveClaude[p.pid] = p.startSec }

        // Remember what each session runs, down to the next Claude Code process (a session started from another
        // one owns its own tree). The daemon's own runs are not remembered.
        let children = Leftovers.childrenMap(table)
        let own = Set(ownPIDs.flatMap { [$0] + Leftovers.walk($0, children).map(\.pid) })
        for s in sessions where !own.contains(s.entry.pid) {
            let owner = Leftovers.Owner(sessionID: s.entry.sessionId, claude: Leftovers.Key(pid: s.entry.pid, start: s.startSec),
                                        cwd: s.entry.cwd.map(normalizeCwd))
            for p in Leftovers.walk(s.entry.pid, children, stop: { liveClaude[$0.pid] == $0.startSec }) {
                remembered[Leftovers.Key(p)] = owner
            }
        }

        let input = Leftovers.Input(table: table, liveClaude: liveClaude, liveSessions: Set(sessions.map(\.entry.sessionId)),
                                    remembered: remembered, ownPIDs: ownPIDs, words: words)
        found = Leftovers.find(input) { p in
            let k = Leftovers.Key(p)
            if let d = details[k] { return d }
            let d = reader(p)
            details[k] = d
            return d
        }
        let keys = Set(found.map(\.key))
        since = since.filter { keys.contains($0.key) }
        for k in keys where since[k] == nil { since[k] = now }
    }

    /// Called under the lock.
    func isClaude(_ p: Processes.Info) -> Bool {
        if p.comm == "claude" { return true }
        let k = Leftovers.Key(p)
        if let known = claudeLike[k] { return known }
        let yes = pathOf(p.pid).map(Leftovers.isClaudePath) ?? false
        claudeLike[k] = yes
        return yes
    }

    /// Leftover trees of the last scan, without what they hold (`measure` adds it).
    public func current() -> [Leftover] {
        lock.lock(); defer { lock.unlock() }
        return found.map { f in
            let d = details[f.key] ?? Leftovers.Details(path: "", arguments: [])
            return Leftover(pid: f.root.pid, start_sec: f.root.startSec, name: f.root.comm,
                            command: Leftovers.shortCommand(d, comm: f.root.comm), session_id: f.sessionID,
                            source: f.source.rawValue, since: since[f.key] ?? nowMs(),
                            members: f.members.map { Leftover.Member(pid: $0.pid, start_sec: $0.startSec, name: $0.comm) },
                            cwd: f.sessionCwd)
        }
    }

    /// Memory, folder and listening ports of each tree, read now (a few processes).
    public static func measure(_ list: [Leftover]) -> [Leftover] {
        list.map { l in
            var l = l
            var footprint: Int64 = 0, rss: Int64 = 0
            var ports = Set<Int>()
            for k in l.keys where Processes.info(pid: k.pid)?.startSec == k.start {
                if let u = Processes.usage(k.pid) { footprint += u.footprint; rss += u.rss }
                ports.formUnion(Processes.listeningPorts(k.pid))
            }
            l.memory_bytes = footprint
            l.rss_bytes = rss
            l.ports = ports.sorted()
            if Processes.info(pid: l.pid)?.startSec == l.start_sec, let c = Processes.cwd(l.pid) { l.cwd = c }
            return l
        }
    }
}
