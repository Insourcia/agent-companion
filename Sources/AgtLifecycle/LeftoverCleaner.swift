import AgtCore
import AgtLive
import Foundation
import GRDB

/// What closed sessions left running (`LeftoverTracker`), grouped by session: stopped when the user asks, or on
/// their own once they have been left for a while if the user turned auto-clean on (off by default). Nothing
/// protected, nothing inside a live session's tree and nothing of Agent Companion is ever stopped. Each stop is
/// journaled in `leftover_kills` for 14 days.
///
/// Hibernation stops a session's whole tree when it puts it to sleep (`Lifecycle.stop`): what an asleep session
/// still has running had detached before, and is listed here as that session's leftovers.
public final class LeftoverCleaner: @unchecked Sendable {
    public let lifecycle: Lifecycle
    var db: DatabasePool { lifecycle.db }
    var tracker: LeftoverTracker { lifecycle.live.leftovers }
    let queue = DispatchQueue(label: "agcod.leftovers", qos: .utility)
    var timer: DispatchSourceTimer?
    /// One stop at a time: a click and an automatic pass never signal the same tree twice.
    let stopLock = NSLock()
    /// Seconds between SIGTERM and SIGKILL.
    public var grace: TimeInterval = 3
    public var onChange: ([String]) -> Void = { _ in }
    /// Leftovers at this instant, in place of a fresh scan: tests stop a process of their own this way.
    var scanOverride: (() -> [Leftover])?

    public static let retention: Int64 = 14 * 86_400_000
    /// Auto-clean never acts sooner: hibernation stops what a session leaves a few seconds after the session.
    public static let delayRange = 1.0...1440.0

    public init(lifecycle: Lifecycle) { self.lifecycle = lifecycle }

    // MARK: Settings

    public struct Settings: Codable, Sendable, Equatable {
        public var auto_clean = false
        /// Minutes a process stays left behind before auto-clean stops it.
        public var delay_minutes = 10.0
        public var protected = Leftovers.defaultProtected
        public var default_protected = Leftovers.defaultProtected
    }

    public func settings() -> Settings {
        var s = Settings()
        let rows = (try? db.read { db in try Row.fetchAll(db, sql: "SELECT key, value FROM settings WHERE key LIKE 'leftovers.%'") }) ?? []
        for r in rows {
            let k: String = r["key"]
            guard let raw: String = r["value"], let v = try? JSONDecoder().decode(JSONValue.self, from: Data(raw.utf8)) else { continue }
            switch k {
            case "leftovers.auto_clean": s.auto_clean = v.boolValue ?? s.auto_clean
            case "leftovers.delay_minutes":
                if let m = v.doubleValue { s.delay_minutes = min(Self.delayRange.upperBound, max(Self.delayRange.lowerBound, m)) }
            case "leftovers.protected": if v.arrayValue != nil { s.protected = Leftovers.normalize(v.stringArray) }
            default: break
            }
        }
        return s
    }

    /// Changes the settings: auto-clean, its delay, the whole list of protected words, or words to add or remove.
    @discardableResult
    public func update(autoClean: Bool? = nil, delayMinutes: Double? = nil, protected: [String]? = nil,
                       protect: [String] = [], unprotect: [String] = []) throws -> Settings {
        var s = settings()
        if let autoClean { s.auto_clean = autoClean }
        if let delayMinutes {
            guard Self.delayRange.contains(delayMinutes) else {
                throw AgtError.invalid(L(format: "delay out of range: %lld to %lld minutes", Int64(Self.delayRange.lowerBound), Int64(Self.delayRange.upperBound)))
            }
            s.delay_minutes = delayMinutes
        }
        if let protected { s.protected = Leftovers.normalize(protected) }
        let add = Leftovers.normalize(protect)
        if !protect.isEmpty && add.isEmpty { throw AgtError.invalid(L("empty protected word")) }
        s.protected = Leftovers.normalize(s.protected + add)
        for w in Leftovers.normalize(unprotect) {
            guard s.protected.contains(w) else { throw AgtError.notFound(L(format: "“%@” is not a protected word", w)) }
            s.protected.removeAll { $0 == w }
        }
        let values: [(String, JSONValue)] = [("leftovers.auto_clean", .bool(s.auto_clean)), ("leftovers.delay_minutes", .double(s.delay_minutes)),
                                             ("leftovers.protected", .array(s.protected.map { .string($0) }))]
        try db.write { db in
            for (k, v) in values {
                try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                               arguments: [k, String(decoding: try JSONEncoder.agtLine.encode(v), as: UTF8.self)])
            }
        }
        tracker.setProtected(s.protected)
        onChange(["settings"])
        return s
    }

    /// Protected words from the settings, then an automatic pass every minute (settings reread each time, also when
    /// changed through `settings.set`).
    public func start() {
        tracker.setProtected(settings().protected)
        prune()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 60, repeating: 60, leeway: .seconds(5))
        t.setEventHandler { [weak self] in self?.autoPass() }
        t.resume()
        timer = t
    }

    // MARK: List

    public struct Group: Codable, Sendable {
        public var session_id: String?
        public var title: String?
        public var project: String?
        /// asleep, open (live again), closed, or unknown (no session found).
        public var state: String
        public var memory_bytes: Int64
        public var processes: [Leftover]
    }

    /// Leftovers by session, the heaviest group first. `fresh`: a new scan first (otherwise the last one, ≤ 5 s old).
    public func list(fresh: Bool = false) -> [Group] {
        if fresh { _ = lifecycle.live.refreshNow() }
        var items = LeftoverTracker.measure(tracker.current())
        attributeByFolder(&items)
        return group(items)
    }

    /// A leftover with no session id goes to the session of its folder that was running when it started.
    func attributeByFolder(_ items: inout [Leftover]) {
        for i in items.indices where items[i].session_id == nil {
            guard let cwd = items[i].cwd ?? Processes.cwd(items[i].pid) else { continue }
            let rows = (try? db.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT s.id, s.started_at, s.last_message_at FROM sessions s LEFT JOIN projects p ON p.id=s.project_id
                    WHERE COALESCE(s.cwd, p.cwd)=? AND s.deleted_at IS NULL
                    """, arguments: [normalizeCwd(cwd)])
            }) ?? []
            let candidates = rows.map { (id: $0["id"] as String, startedAt: $0["started_at"] as Int64?, lastMessageAt: $0["last_message_at"] as Int64?) }
            if let sid = Leftovers.attribute(processStart: Int64(items[i].start_sec) * 1000, sessions: candidates) {
                items[i].session_id = sid
                items[i].source = "folder"
            }
        }
    }

    func group(_ items: [Leftover]) -> [Group] {
        let open = Set(lifecycle.live.snapshot().map(\.entry.sessionId))
        var groups: [Group] = []
        let bySession = Dictionary(grouping: items, by: { $0.session_id ?? "" })
        _ = try? db.read { db in
            for (sid, list) in bySession {
                let id = sid.isEmpty ? nil : sid
                var g = Group(session_id: id, title: nil, project: nil, state: "unknown",
                              memory_bytes: list.reduce(0) { $0 + ($1.memory_bytes ?? 0) },
                              processes: list.sorted { ($0.memory_bytes ?? 0) > ($1.memory_bytes ?? 0) })
                if let id {
                    let s = try Queries.summary(db, id: id)
                    g.title = s?.title
                    g.project = s?.project ?? list.compactMap(\.cwd).first
                    let asleep = try Bool.fetchOne(db, sql: "SELECT 1 FROM sleep_states WHERE session_id=?", arguments: [id]) ?? false
                    g.state = open.contains(id) ? "open" : asleep ? "asleep" : "closed"
                }
                groups.append(g)
            }
        }
        return groups.sorted { a, b in
            if (a.session_id == nil) != (b.session_id == nil) { return a.session_id != nil }
            return a.memory_bytes != b.memory_bytes ? a.memory_bytes > b.memory_bytes : (a.session_id ?? "") < (b.session_id ?? "")
        }
    }

    // MARK: Stop

    public enum Reason: String, Sendable, Codable { case manual, auto }

    public enum Target: Sendable {
        /// One process: a whole tree when it is a root, otherwise that process and what it started.
        case pid(Int32)
        /// The leftovers of a session (id or prefix; `unknown` for those of no known session).
        case session(String)
        case all
        case keys(Set<Leftovers.Key>)
    }

    public struct Stopped: Codable, Sendable {
        public var pid: Int32
        public var start_sec: Int
        public var name: String
        public var command: String
        public var session_id: String?
        /// Footprint, measured just before the signal, of the processes of the tree that ended.
        public var freed_bytes: Int64
        public var rss_bytes: Int64
        /// Processes of the tree that ended.
        public var processes: Int
        /// Processes signaled that were still running after SIGKILL.
        public var still_running: Int
    }

    public struct StopResult: Codable, Sendable {
        public var stopped: [Stopped]
        public var freed_bytes: Int64
    }

    /// Stops leftover trees, after a fresh scan: only what is still a leftover at this instant is signaled.
    public func stop(_ target: Target, reason: Reason) throws -> StopResult {
        stopLock.lock(); defer { stopLock.unlock() }
        var items: [Leftover]
        if let scanOverride { items = scanOverride() } else {
            _ = lifecycle.live.refreshNow()
            items = tracker.current()
        }
        attributeByFolder(&items)
        var chosen: [(root: Leftover, keys: [Leftovers.Key])] = []
        switch target {
        case .all:
            chosen = items.map { ($0, $0.keys) }
        case .keys(let set):
            chosen = items.filter { set.contains($0.key) }.map { ($0, $0.keys) }
        case .session(let prefix):
            let p = prefix.trimmingCharacters(in: .whitespaces)
            guard !p.isEmpty else { throw AgtError.invalid(L("session expected")) }
            let unknown = p == "unknown"
            let hits = items.filter { unknown ? $0.session_id == nil : ($0.session_id?.hasPrefix(p) ?? false) }
            if Set(hits.compactMap(\.session_id)).count > 1 { throw AgtError.invalid(L(format: "ambiguous prefix %@", p)) }
            chosen = hits.map { ($0, $0.keys) }
        case .pid(let pid):
            if let root = items.first(where: { $0.pid == pid }) {
                chosen = [(root, root.keys)]
            } else if let root = items.first(where: { $0.members.contains { $0.pid == pid } }),
                      let m = root.members.first(where: { $0.pid == pid }) {
                // A process inside a tree: it and what it started, never its parents.
                let inTree = Set(root.keys)
                let below = Processes.descendants(of: pid, in: Processes.all()).map(Leftovers.Key.init).filter(inTree.contains)
                var sub = root
                sub.pid = m.pid; sub.start_sec = m.start_sec; sub.name = m.name
                sub.command = Leftovers.shortCommand(Leftovers.read(Processes.Info(pid: m.pid, ppid: 0, startSec: m.start_sec, comm: m.name)), comm: m.name)
                sub.members = root.members.filter { below.contains(Leftovers.Key(pid: $0.pid, start: $0.start_sec)) }
                chosen = [(sub, [Leftovers.Key(pid: m.pid, start: m.start_sec)] + below)]
            }
        }
        guard !chosen.isEmpty else {
            switch target {
            case .pid(let pid): throw AgtError.notFound(L(format: "process %lld is not left over by a closed session", Int64(pid)))
            case .session(let s): throw AgtError.notFound(L(format: "no leftover process for session %@", s))
            default: return StopResult(stopped: [], freed_bytes: 0)
            }
        }
        // Memory of each process just before the signal: what comes back once it has ended.
        var usage: [Leftovers.Key: Processes.Usage] = [:]
        for k in chosen.flatMap(\.keys) where Leftovers.running(k) { usage[k] = Processes.usage(k.pid) }
        let (signaled, ended) = Leftovers.terminate(chosen.flatMap(\.keys), grace: grace)
        let now = nowMs()
        var result = StopResult(stopped: [], freed_bytes: 0)
        for c in chosen {
            let gone = c.keys.filter(ended.contains)
            let s = Stopped(pid: c.root.pid, start_sec: c.root.start_sec, name: c.root.name, command: c.root.command,
                            session_id: c.root.session_id,
                            freed_bytes: gone.reduce(0) { $0 + (usage[$1]?.footprint ?? 0) },
                            rss_bytes: gone.reduce(0) { $0 + (usage[$1]?.rss ?? 0) },
                            processes: gone.count, still_running: c.keys.filter { signaled.contains($0) && !ended.contains($0) }.count)
            result.stopped.append(s)
            result.freed_bytes += s.freed_bytes
        }
        journal(result.stopped.filter { $0.processes > 0 }, reason: reason, at: now)
        for s in result.stopped {
            AgtLog.shared.info("leftovers: \(reason.rawValue) stop of \(s.name) (pid \(s.pid), session \(s.session_id?.prefix(8) ?? "unknown")): \(s.processes) process(es) ended, \(s.freed_bytes / 1_048_576) MB freed\(s.still_running > 0 ? ", \(s.still_running) still running" : "")")
        }
        lifecycle.live.refreshSoon()
        onChange(["leftover_kills"])
        return result
    }

    /// Stops what has been left for longer than the delay, if auto-clean is on. A session open again keeps what it
    /// left before (its dev server may serve it again): only a click stops it.
    func autoPass() {
        let s = settings()
        tracker.setProtected(s.protected)
        guard s.auto_clean else { return }
        let now = nowMs()
        let open = Set(lifecycle.live.snapshot().map(\.entry.sessionId))
        let due = tracker.current().filter { l in
            now - l.since >= Int64(s.delay_minutes * 60_000) && !(l.session_id.map(open.contains) ?? false)
        }
        guard !due.isEmpty, let r = try? stop(.keys(Set(due.map(\.key))), reason: .auto) else { return }
        let done = r.stopped.filter { $0.processes > 0 }
        guard !done.isEmpty else { return }
        let names = done.prefix(4).map(\.name).joined(separator: ", ") + (done.count > 4 ? "…" : "")
        let size = ByteCountFormatter.string(fromByteCount: r.freed_bytes, countStyle: .memory)
        let title = done.count == 1 ? L("Leftover process stopped") : L(format: "%lld leftover processes stopped", Int64(done.count))
        lifecycle.onNotify(title, L(format: "Left running by closed sessions: %@. %@ freed.", names, size), nil)
    }

    // MARK: Journal

    func journal(_ rows: [Stopped], reason: Reason, at: Int64) {
        guard !rows.isEmpty else { return }
        _ = try? db.write { db in
            for s in rows {
                try db.execute(sql: """
                    INSERT INTO leftover_kills(at, pid, proc_start, name, command, session_id, freed_bytes, rss_bytes, processes, reason)
                    VALUES(?,?,?,?,?,?,?,?,?,?)
                    """, arguments: [at, s.pid, s.start_sec, s.name, String(s.command.prefix(200)), s.session_id, s.freed_bytes,
                                     s.rss_bytes, s.processes, reason.rawValue])
            }
            try db.execute(sql: "DELETE FROM leftover_kills WHERE at < ?", arguments: [at - Self.retention])
        }
    }

    func prune() {
        _ = try? db.write { db in try db.execute(sql: "DELETE FROM leftover_kills WHERE at < ?", arguments: [nowMs() - Self.retention]) }
    }

    public struct Kill: Codable, Sendable {
        public var at: Int64
        public var pid: Int32
        public var name: String
        public var command: String?
        public var session_id: String?
        public var title: String?
        public var freed_bytes: Int64
        public var rss_bytes: Int64
        public var processes: Int
        public var reason: String
    }

    /// What was stopped over the last `days` days, most recent first.
    public func history(days: Int = 14) -> [Kill] {
        let since = nowMs() - Int64(max(1, min(days, 14))) * 86_400_000
        return (try? db.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM leftover_kills WHERE at >= ? ORDER BY at DESC, id DESC", arguments: [since]).map { r in
                let sid: String? = r["session_id"]
                return Kill(at: r["at"], pid: r["pid"], name: r["name"], command: r["command"], session_id: sid,
                            title: try sid.flatMap { try Queries.summary(db, id: $0)?.title },
                            freed_bytes: r["freed_bytes"], rss_bytes: r["rss_bytes"], processes: r["processes"], reason: r["reason"])
            }
        }) ?? []
    }
}
