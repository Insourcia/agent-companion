import AgtCore
import Foundation
import GRDB

/// Open opencode sessions. opencode keeps no registry of its processes, so each one that runs in a terminal is matched
/// with a session of its database: by the tab's title first ("OC | <session title>"), then by folder and date.
///
/// Kept apart from Claude Code's sessions (`LiveService.current`): they are listed and their tab can be reached, but
/// nothing here puts them to sleep, moves them or restarts them.
public enum OpenCodeLive {
    public struct Process: Sendable, Hashable {
        public var pid: Int32
        public var startSec: Int
        public var tty: String
        public var cwd: String?
        public var arguments: [String]

        public init(pid: Int32, startSec: Int, tty: String, cwd: String?, arguments: [String]) {
            self.pid = pid; self.startSec = startSec; self.tty = tty; self.cwd = cwd; self.arguments = arguments
        }
    }

    /// A root session of opencode's database. `busySince`, `idleSince`: nil with a version that does not record them.
    public struct Session: Sendable, Hashable {
        public var id: String
        public var directory: String
        public var title: String?
        public var updated: Int64
        public var busySince: Int64?
        public var idleSince: Int64?

        public init(id: String, directory: String, title: String?, updated: Int64, busySince: Int64? = nil, idleSince: Int64? = nil) {
            self.id = id; self.directory = directory; self.title = title; self.updated = updated
            self.busySince = busySince; self.idleSince = idleSince
        }

        /// opencode has not named the session yet: its tab then says "OpenCode", as on the home screen.
        var isUntitled: Bool { title.map { $0.isEmpty || $0.hasPrefix("New session - ") } ?? true }
    }

    public struct Open: Sendable, Hashable {
        public var process: Process
        public var session: Session

        /// Status and its date, in the words of Claude Code's registry. Nil when the database does not say, or only
        /// says it of an earlier process: one killed in the middle of a turn leaves its session busy.
        public var status: (value: String, since: Int64)? {
            guard let busy = session.busySince else { return session.idleSince.map { ("idle", $0) } }
            if let idle = session.idleSince, idle >= busy { return ("idle", idle) }
            return busy >= Int64(process.startSec) * 1000 ? ("busy", busy) : nil
        }
    }

    /// Commands that show no session on screen (`opencode serve` runs in the background behind every window).
    static let otherCommands: Set<String> = ["serve", "web", "run", "auth", "providers", "agent", "models", "stats", "export", "import",
                                             "mcp", "acp", "github", "pr", "upgrade", "uninstall", "session", "db", "debug", "plugin", "completion"]

    static func showsSession(arguments: [String]) -> Bool {
        guard let first = arguments.first else { return true }
        return !otherCommands.contains(first)
    }

    /// The opencode windows open in a terminal, one per tty.
    static func processes(_ table: [Processes.Info]) -> [Process] {
        var byTTY: [String: Process] = [:]
        for p in table where p.comm == "opencode" {
            guard let tty = p.tty else { continue }
            let args = Processes.arguments(p.pid)
            guard showsSession(arguments: args) else { continue }
            if let known = byTTY[tty], known.pid < p.pid { continue }
            byTTY[tty] = Process(pid: p.pid, startSec: p.startSec, tty: tty, cwd: Processes.cwd(p.pid), arguments: args)
        }
        return byTTY.values.sorted { $0.pid < $1.pid }
    }

    /// Root sessions, the last used first. Empty when the database is missing or its schema is unknown.
    static func sessions(databasePath: String) throws -> [Session] {
        guard FileManager.default.fileExists(atPath: databasePath) else { return [] }
        var config = Configuration()
        config.readonly = true
        config.busyMode = .timeout(1)
        let source = try DatabaseQueue(path: databasePath, configuration: config)
        defer { try? source.close() }
        return try source.read { db in
            let have = Set(try Row.fetchAll(db, sql: "PRAGMA table_info(session_v2)").map { $0["name"] as String })
            guard have.isSuperset(of: ["id", "parent_id", "directory", "title", "time_updated"]) else { return [] }
            func optional(_ c: String) -> String { have.contains(c) ? c : "NULL AS \(c)" }
            return try Row.fetchAll(db, sql: """
                SELECT id, directory, title, time_updated, \(optional("time_busy")), \(optional("time_idle"))
                FROM session_v2 WHERE parent_id IS NULL ORDER BY time_updated DESC
                """).map {
                Session(id: $0["id"], directory: normalizeCwd($0["directory"]), title: $0["title"], updated: $0["time_updated"],
                        busySince: $0["time_busy"], idleSince: $0["time_idle"])
            }
        }
    }

    /// What a tab's title says of the session it shows.
    enum TabTitle: Equatable {
        /// Start of the session's title: opencode cuts a long one with "…" or "...".
        case session(String, cut: Bool)
        /// Home screen, or a session that has no title yet.
        case untitled
        /// Tab not read yet, or renamed.
        case unknown

        init(_ name: String?) {
            guard var n = name?.trimmingCharacters(in: .whitespaces) else { self = .unknown; return }
            // iTerm adds the name of the running program.
            if n.hasSuffix(" (opencode)") { n = String(n.dropLast(" (opencode)".count)) }
            if n == "OpenCode" { self = .untitled; return }
            guard n.hasPrefix("OC | ") else { self = .unknown; return }
            n = String(n.dropFirst("OC | ".count))
            for mark in ["…", "..."] where n.hasSuffix(mark) { self = .session(String(n.dropLast(mark.count)), cut: true); return }
            self = .session(n, cut: false)
        }

        func matches(_ title: String?) -> Bool {
            guard case .session(let t, let cut) = self, !t.isEmpty, let title else { return false }
            return cut ? title.hasPrefix(t) : title == t
        }
    }

    static func requestedSession(_ arguments: [String]) -> String? {
        for (i, a) in arguments.enumerated() {
            if a == "-s" || a == "--session" { return arguments.indices.contains(i + 1) ? arguments[i + 1] : nil }
            if a.hasPrefix("--session=") { return String(a.dropFirst("--session=".count)) }
        }
        return nil
    }

    /// Session shown by each process. `sessions`: the last used first. A session is given to one process only, those
    /// whose tab names it first.
    static func match(_ processes: [Process], sessions: [Session], tabName: (String) -> String?) -> [Open] {
        var taken = Set<String>()
        var found: [Int32: Session] = [:]
        let titles = Dictionary(processes.map { ($0.pid, TabTitle(tabName($0.tty))) }, uniquingKeysWith: { a, _ in a })
        func give(_ p: Process, _ candidates: (Session) -> Bool) {
            guard found[p.pid] == nil else { return }
            let cwd = p.cwd.map(normalizeCwd)
            let free = sessions.filter { !taken.contains($0.id) && candidates($0) }
            guard let s = free.first(where: { $0.directory == cwd }) ?? free.first else { return }
            found[p.pid] = s
            taken.insert(s.id)
        }
        for p in processes { give(p) { titles[p.pid]!.matches($0.title) } }
        for p in processes where titles[p.pid] == .unknown {
            if let id = requestedSession(p.arguments) { give(p) { $0.id == id } }
        }
        for p in processes {
            let cwd = p.cwd.map(normalizeCwd)
            let untitled = titles[p.pid] == .untitled
            give(p) { $0.directory == cwd && $0.updated >= Int64(p.startSec) * 1000 && (!untitled || $0.isUntitled) }
        }
        return processes.compactMap { p in found[p.pid].map { Open(process: p, session: $0) } }
    }
}
