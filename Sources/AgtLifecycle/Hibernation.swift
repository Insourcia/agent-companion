import AgtCore
import AgtLive
import Foundation
import GRDB

/// Automatic hibernation (spec §5.2), ported from `ccsleep --auto`: puts to sleep sessions idle beyond a
/// delay, except the N most recent and the pinned ones. Idleness is read from the last message and from the
/// process CPU time, never from the mtime. Delay, budget, protected sessions and pass frequency follow
/// macOS memory pressure (`MemoryPressure`, gap 93), sampled every minute.
public final class Hibernation: @unchecked Sendable {
    public let lifecycle: Lifecycle
    let queue = DispatchQueue(label: "agcod.hibernation", qos: .utility)
    var timer: DispatchSourceTimer?
    var pressureSource: DispatchSourceMemoryPressure?
    public let gauge = MemoryPressure.Gauge()
    private var lastPassAt: Int64 = nowMs()
    private let passLock = NSLock()
    /// Restriction to the listed sessions (ids or prefixes), for testing: `AGT_HIBERNATE_ONLY`.
    public var only: [String]? = ProcessInfo.processInfo.environment["AGT_HIBERNATE_ONLY"]
        .map { $0.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) } }

    static let commandChild = try! NSRegularExpression(pattern: "^/bin/(?:zsh|bash|sh) -c .*shell-snapshots/")

    public init(lifecycle: Lifecycle) { self.lifecycle = lifecycle }

    public struct Settings: Codable, Sendable {
        public var enabled = true
        public var idleHours = 24.0
        public var keepRecent = 5
        public var intervalMinutes = 10.0
        /// Follow memory pressure (gap 93). Off: the same rules whatever the free memory.
        public var adaptive = true
        public var sensitivity = MemoryPressure.Sensitivity.normal.rawValue
        /// Under full pressure: minimal idle delay and recent sessions still protected.
        public var floorMinutes = 30.0
        public var keepFloor = 3
        /// `act` puts to sleep; `observe` only records what would have been put to sleep (port of `ccsleep --auto observe`).
        public var mode = "act"
        /// Rule: a memory budget (`thrifty`, `balanced`, `wide`, `budget-NN`), or `hours` (fixed thresholds above).
        public var policy = Level.balanced.rawValue
    }

    /// Memory budget depending on the machine (gap 89): live sessions may take up a share of the RAM.
    /// Under the budget, nothing is put to sleep before `maxIdleHours`; above it, the most idle go first, until
    /// usage is back down to 80 % of the budget. Memory pressure lowers the budget and the minimal delay (gap 93).
    /// A big machine almost never puts anything to sleep, a small one acts quickly.
    public typealias Level = HibernationLevel

    /// Budget in bytes for a machine with `ram` bytes; `factor` comes from the pressure (1 when calm).
    public static func budget(_ level: Level, ram: Int64, factor: Double = 1) -> Int64 {
        Int64(Double(ram) * level.fraction * factor)
    }

    /// Selection under budget. `candidates` sorted from most to least idle, `idleMs` in the same order;
    /// only those without a reason are in play. The ones kept get "sous le budget mémoire".
    /// `total`: memory of all live sessions. Returns the memory left after the pass.
    @discardableResult
    public static func applyBudget(_ candidates: inout [Candidate], idleMs: [Int64], level: Level, budget: Int64, total: Int64) -> Int64 {
        var left = total
        let over = total > budget
        let target = budget * 8 / 10
        for i in candidates.indices where candidates[i].reason == nil {
            if let max = level.maxIdleHours, Double(idleMs[i]) >= max * 3600_000 { left -= candidates[i].rss_bytes; continue }
            if over && left > target { left -= candidates[i].rss_bytes } else { candidates[i].reason = L("under the memory budget") }
        }
        return left
    }

    /// Log of the observe mode (one JSON line per pass), read by `report`.
    public var observeLog: URL?
    /// Log of `ccsleep --auto` (read-only), so that the report continues the history.
    public var legacyLog = URL(fileURLWithPath: NSHomeDirectory() + "/.local/state/cc-tabs/auto.jsonl")

    /// Starting setting of a fresh install: passes observe. Nothing is put to sleep until the user has
    /// chosen in the setup assistant (put to sleep, observe, do nothing). The daemon calls it when it has
    /// just created the database; an existing database keeps its setting, even one never written.
    public static func seedFreshInstall(_ db: DatabasePool) {
        _ = try? db.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO settings(key, value) VALUES('hibernation.mode', '\"observe\"')")
        }
    }

    public func settings() -> Settings {
        var s = Settings()
        let rows = (try? lifecycle.db.read { db in
            try Row.fetchAll(db, sql: "SELECT key, value FROM settings WHERE key LIKE 'hibernation.%'")
        }) ?? []
        for r in rows {
            let k: String = r["key"], v: String = r["value"] ?? ""
            switch k {
            case "hibernation.enabled": s.enabled = v == "true"
            case "hibernation.idle_hours": s.idleHours = Double(v) ?? s.idleHours
            case "hibernation.keep_recent": s.keepRecent = Int(v) ?? s.keepRecent
            case "hibernation.interval_minutes": s.intervalMinutes = Double(v) ?? s.intervalMinutes
            case "hibernation.mode": s.mode = v.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) == "observe" ? "observe" : "act"
            case "hibernation.policy": s.policy = Level.policy(v.trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
            case "hibernation.adaptive": s.adaptive = v != "false"
            case "hibernation.sensitivity":
                let t = v.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                if let sens = MemoryPressure.Sensitivity(parsing: t) { s.sensitivity = sens.rawValue }
            case "hibernation.floor_minutes": s.floorMinutes = Double(v) ?? s.floorMinutes
            case "hibernation.keep_floor": s.keepFloor = Int(v) ?? s.keepFloor
            default: break
            }
        }
        if !rows.contains(where: { ($0["key"] as String) == "hibernation.policy" }) {
            // First read: thresholds changed by hand keep the hours rule, otherwise the budget.
            s.policy = s.idleHours != 24 ? Level.hoursPolicy : Level.balanced.rawValue
            _ = try? lifecycle.db.write { db in
                try db.execute(sql: "INSERT OR IGNORE INTO settings(key, value) VALUES('hibernation.policy', ?)", arguments: ["\"\(s.policy)\""])
            }
        }
        return s
    }

    /// Pressure sampled every minute; a pass when its interval (shortened by pressure) has elapsed.
    /// A critical macOS alert triggers a pass right away, at least 2 min after the previous one.
    public func start() {
        gauge.sample()
        let p = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: queue)
        p.setEventHandler { [weak self] in
            guard let self else { return }
            let s = self.gauge.sample()
            if s.level >= 4, nowMs() - self.passedAt() >= 120_000 { self.tick() }
        }
        p.resume()
        pressureSource = p
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 60, repeating: 60, leeway: .seconds(5))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.gauge.sample()
            let s = self.settings()
            if nowMs() - self.passedAt() >= Int64(self.effect(s).effect.intervalMinutes * 60_000) { self.tick() }
        }
        t.resume()
        timer = t
    }

    func passedAt() -> Int64 { passLock.lock(); defer { passLock.unlock() }; return lastPassAt }

    /// Smoothed pressure, last sample and effect on a pass. Adaptation off: the calm effect.
    public func effect(_ s: Settings) -> (pressure: Double, latest: MemoryPressure.Gauge.Sample, effect: MemoryPressure.Effect) {
        let sens = MemoryPressure.Sensitivity(rawValue: s.sensitivity) ?? .normal
        let r = gauge.reading(sens)
        let p = s.adaptive ? r.pressure : 0
        let calm = Level(rawValue: s.policy)?.minIdleHours ?? s.idleHours
        return (r.pressure, r.latest, MemoryPressure.effect(pressure: p, calmHours: calm, floorMinutes: s.floorMinutes,
                                                             keepRecent: s.keepRecent, keepFloor: s.keepFloor,
                                                             intervalMinutes: s.intervalMinutes))
    }

    /// Effect when calm and under full pressure, with settings `s`.
    public func bounds(_ s: Settings) -> (calm: MemoryPressure.Effect, full: MemoryPressure.Effect) {
        let calmHours = Level(rawValue: s.policy)?.minIdleHours ?? s.idleHours
        func fx(_ p: Double) -> MemoryPressure.Effect {
            MemoryPressure.effect(pressure: p, calmHours: calmHours, floorMinutes: s.floorMinutes, keepRecent: s.keepRecent,
                                  keepFloor: s.keepFloor, intervalMinutes: s.intervalMinutes)
        }
        return (fx(0), s.adaptive ? fx(1) : fx(0))
    }

    public struct Candidate: Codable, Sendable {
        public var session_id: String
        public var title: String
        public var idle_h: Double
        /// Memory footprint of the session and its children (the name comes from the `ccsleep --auto` format).
        public var rss_bytes: Int64
        public var reason: String?      // nil: to be put to sleep
    }

    public struct Plan: Codable, Sendable {
        public var at: Int64
        public var enabled: Bool
        public var mode: String?
        /// Pressure of at least 50 % (the `ccsleep --auto` format only had a yes or no).
        public var pressure: Bool
        public var threshold_h: Double
        public var keep_recent: Int
        public var restricted_to: [String]?
        public var candidates: [Candidate]
        public var slept: [String]?
        public var freed_bytes: Int64?
        public var policy: String? = nil
        /// Memory budget of the pass (budget rule), machine RAM, memory of live sessions.
        public var budget_bytes: Int64? = nil
        public var ram_bytes: Int64? = nil
        public var total_bytes: Int64? = nil
        /// Smoothed pressure (0 to 1, same when adaptation is off), free memory and macOS alert, adaptation settings,
        /// recent sessions protected when calm, pass interval at this pressure.
        public var pressure_index: Double? = nil
        public var free_pct: Int? = nil
        public var macos_level: Int? = nil
        public var adaptive: Bool? = nil
        public var sensitivity: String? = nil
        public var keep_recent_calm: Int? = nil
        public var interval_min: Double? = nil
        /// The two bounds of the adaptation: effect when calm and under full pressure (Settings shows them
        /// side by side). Without adaptation, both equal the calm effect.
        public var calm: MemoryPressure.Effect? = nil
        public var full: MemoryPressure.Effect? = nil
    }

    /// Computes what a pass would do (without stopping anything).
    public func plan(overrides: Settings? = nil) -> Plan {
        let s = overrides ?? settings()
        let (pressureIndex, latest, fx) = effect(s)
        let level = Level(rawValue: s.policy)
        let threshold = fx.thresholdHours * 3600_000
        let keepRecent = fx.keepRecent
        let live = lifecycle.live.refreshNow().filter { ($0.entry.kind ?? "interactive") == "interactive" }
        let now = nowMs()
        let starts = live.map(\.startSec)
        let (rows, caches) = (try? lifecycle.db.read { db -> ([String: Row], [String: PromptCache]) in
            var out: [String: Row] = [:]
            for l in live {
                if let r = try Row.fetchOne(db, sql: "SELECT last_message_at, pinned FROM sessions WHERE id=?", arguments: [l.entry.sessionId]) {
                    out[l.entry.sessionId] = r
                }
            }
            return (out, try PromptCache.load(db, sessionIDs: live.map(\.entry.sessionId)))
        }) ?? ([:], [:])
        let table = Processes.all()
        let myID = ProcessInfo.processInfo.environment["CLAUDE_CODE_SESSION_ID"]

        let canReopen = lifecycle.canOpenTabs

        struct Item { var l: LiveSession; var idle: Int64 }
        var items: [Item] = []
        for l in live {
            // Grouped startup (≥ 5 sessions within ±5 min: restore or reboot): it does not count as activity.
            let bulk = starts.filter { abs($0 - l.startSec) <= 300 }.count >= 5
            let last: Int64 = rows[l.entry.sessionId]?["last_message_at"] ?? 0
            var activity = max(last, bulk ? 0 : Int64(l.startSec) * 1000)
            if let cpu = lifecycle.live.cpuActiveAt(pid: l.entry.pid, startSec: l.startSec) { activity = max(activity, cpu) }
            items.append(Item(l: l, idle: now - activity))
        }
        let recent = Set(items.sorted { $0.idle < $1.idle }.prefix(keepRecent).map(\.l.entry.sessionId))
        var cands: [Candidate] = []
        // Sessions whose prompt cache already expired go first: putting them to sleep costs nothing
        // more, while a warm one would have to re-write its whole context on the next message.
        let nowDate = Date(timeIntervalSince1970: Double(now) / 1000)
        let warm = Set(caches.filter { $0.value.isWarm(at: nowDate) }.map(\.key))
        let ordered = items.sorted { a, b in
            let wa = warm.contains(a.l.entry.sessionId), wb = warm.contains(b.l.entry.sessionId)
            return wa != wb ? !wa : a.idle > b.idle
        }
        for it in ordered {
            let id = it.l.entry.sessionId
            var reason: String?
            if let only, !only.contains(where: { id.hasPrefix($0) }) { continue }
            if id == myID { reason = L("calling session") }
            else if it.idle <= Int64(threshold) { reason = L("recently active") }
            else if recent.contains(id) { reason = L(format: "among the %lld most recent", keepRecent) }
            else if it.l.entry.status == "waiting" { reason = L("waiting for your reply") }
            // The last Stop left background tasks (`agco hook Stop` hook): they will wake the session.
            else if it.l.hook?.hasBackgroundWork == true { reason = L("background tasks running") }
            else if it.l.entry.status != "idle" { reason = L("busy") }
            else if (rows[id]?["pinned"] as Int64? ?? 0) != 0 { reason = L("pinned") }
            else if rows[id]?["last_message_at"] as Int64? == nil { reason = L("no transcript") }
            else if hasRunningCommand(it.l, table: table) { reason = L("command running") }
            else if ScheduledWakeups.keepAwake(ScheduledWakeups.pending(db: lifecycle.db, session: id, profileID: it.l.profileID,
                                                                        processStart: Int64(it.l.startSec) * 1000, now: now),
                                               now: now, canReopen: canReopen) {
                reason = L("scheduled wake-up")
            }
            let title = (try? lifecycle.db.read { db in try Queries.summary(db, id: id)?.title }) ?? nil
            cands.append(Candidate(session_id: id, title: title ?? id, idle_h: (Double(it.idle) / 3600_000 * 10).rounded() / 10,
                                   rss_bytes: it.l.memory + it.l.childrenMemory, reason: reason))
        }
        var plan = Plan(at: now, enabled: s.enabled, mode: s.mode, pressure: s.adaptive && pressureIndex >= 0.5,
                        threshold_h: (threshold / 360_000).rounded() / 10, keep_recent: keepRecent,
                        restricted_to: only, candidates: cands, slept: nil, freed_bytes: nil, policy: s.policy)
        plan.pressure_index = (pressureIndex * 100).rounded() / 100
        plan.free_pct = latest.freePct
        plan.macos_level = latest.level
        plan.adaptive = s.adaptive
        plan.sensitivity = s.sensitivity
        plan.keep_recent_calm = s.keepRecent
        plan.interval_min = fx.intervalMinutes
        (plan.calm, plan.full) = bounds(s)
        if let level {
            // `cands` follows `ordered`, except sessions outside `only`: realign by id.
            let idle = Dictionary(ordered.map { ($0.l.entry.sessionId, $0.idle) }, uniquingKeysWith: { a, _ in a })
            let ram = Int64(ProcessInfo.processInfo.physicalMemory)
            let total = live.reduce(Int64(0)) { $0 + $1.memory + $1.childrenMemory }
            let budget = Self.budget(level, ram: ram, factor: fx.budgetFactor)
            Self.applyBudget(&plan.candidates, idleMs: plan.candidates.map { idle[$0.session_id] ?? 0 }, level: level, budget: budget, total: total)
            plan.budget_bytes = budget
            plan.ram_bytes = ram
            plan.total_bytes = total
        }
        return plan
    }

    /// A direct child is running a command (Bash tool, background task, Monitor).
    func hasRunningCommand(_ l: LiveSession, table: [Processes.Info]) -> Bool {
        for c in table where c.ppid == l.entry.pid {
            let line = Processes.arguments(c.pid).joined(separator: " ")
            if Self.commandChild.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil { return true }
        }
        return false
    }

    /// One pass: puts the selected candidates to sleep if hibernation is active.
    @discardableResult
    public func tick(overrides: Settings? = nil) -> Plan {
        passLock.lock(); lastPassAt = nowMs(); passLock.unlock()
        var p = plan(overrides: overrides)
        guard p.enabled else { record(p); return p }
        if p.mode == "observe" { record(p); appendObserve(p); return p }
        let chosen = p.candidates.filter { $0.reason == nil }.map(\.session_id)
        if !chosen.isEmpty {
            let r = lifecycle.sleep(chosen, note: L("automatic hibernation"), reason: .auto)
            p.slept = r.slept
            p.freed_bytes = r.freedBytes
            notify(p, slept: r.slept, freed: r.freedBytes)
        }
        record(p)
        return p
    }

    /// One session: its own notification, with "Réveiller". Several (passes get closer together under pressure):
    /// a single notification, saying why and how much memory is freed.
    func notify(_ p: Plan, slept: [String], freed: Int64) {
        let titles = slept.map { id in p.candidates.first { $0.session_id == id }?.title ?? id }
        if slept.count == 1 { return lifecycle.onNotify(L("Session put to sleep"), titles[0], slept[0]) }
        guard slept.count > 1 else { return }
        let size = ByteCountFormatter.string(fromByteCount: freed, countStyle: .memory)
        let names = titles.prefix(4).map { L(format: "“%@”", $0) }.joined(separator: ", ") + (titles.count > 4 ? "…" : "")
        let title = L(format: "%lld sessions put to sleep", slept.count)
        let pct = Int64(((p.pressure_index ?? 0) * 100).rounded())
        let body = p.adaptive == true && pct >= 5
            ? L(format: "Memory pressure %lld%%: %@ freed. %@", pct, size, names)
            : L(format: "%@ freed. %@", size, names)
        lifecycle.onNotify(title, body, nil)
    }

    /// Same format as `ccsleep --auto`: `at` ISO 8601, `mode`, `pressure`, `candidates` (to put to sleep), `spared`.
    func appendObserve(_ p: Plan) {
        guard let url = observeLog else { return }
        let iso = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(p.at) / 1000))
        let line: [String: Any] = [
            "at": iso, "mode": "observe", "pressure": p.pressure ? 2 : 1, "threshold_h": p.threshold_h,
            "pressure_index": p.pressure_index ?? 0, "free_pct": p.free_pct ?? -1,
            "live": p.candidates.count, "live_mb": p.candidates.reduce(0) { $0 + Int($1.rss_bytes / 1_048_576) },
            "candidates": p.candidates.filter { $0.reason == nil }.map {
                ["session_id": $0.session_id, "idle_h": $0.idle_h, "mb": Int($0.rss_bytes / 1_048_576), "title": $0.title] as [String: Any] },
            "spared": p.candidates.compactMap { c in c.reason.map { ["session_id": c.session_id, "reason": $0] } },
        ]
        guard var d = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        d.append(0x0A)
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: d)
    }

    public struct ReportRow: Codable, Sendable {
        public var session_id: String
        public var title: String
        public var flagged_at: Int64
        public var idle_h: Double
        public var mb: Int
        /// First message after detection (ms), nil if the session has not resumed.
        public var back_at: Int64?
    }

    public struct Report: Codable, Sendable {
        public var runs: Int
        public var first_at: Int64?
        public var last_at: Int64?
        public var modes: [String]
        public var pressure_runs: Int
        public var median_candidates_mb: Int
        public var max_candidates_mb: Int
        public var slept: Int
        public var spared: [String: Int]
        public var rows: [ReportRow]
    }

    /// Report of the recorded passes (log of the old `ccsleep --auto`, then the daemon's).
    public func report() -> Report {
        let iso = ISO8601DateFormatter()
        var entries: [[String: Any]] = []
        for url in [legacyLog, observeLog].compactMap({ $0 }) {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                if let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] { entries.append(o) }
            }
        }
        func ms(_ e: [String: Any]) -> Int64 { (e["at"] as? String).flatMap { iso.date(from: $0) }.map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0 }
        entries.sort { ms($0) < ms($1) }
        var flagged: [String: ReportRow] = [:]
        var spared: [String: Set<String>] = [:]
        var slept = Set<String>()
        var perRun: [Int] = []
        for e in entries {
            let cands = (e["candidates"] as? [[String: Any]]) ?? []
            perRun.append(cands.reduce(0) { $0 + (($1["mb"] as? Int) ?? 0) })
            for c in cands {
                guard let id = c["session_id"] as? String, flagged[id] == nil else { continue }
                flagged[id] = ReportRow(session_id: id, title: (c["title"] as? String) ?? id, flagged_at: ms(e),
                                        idle_h: (c["idle_h"] as? Double) ?? 0, mb: (c["mb"] as? Int) ?? 0, back_at: nil)
            }
            for s in (e["spared"] as? [[String: Any]]) ?? [] {
                if let r = s["reason"] as? String, let id = s["session_id"] as? String { spared[r, default: []].insert(id) }
            }
            for id in (e["slept"] as? [String]) ?? [] { slept.insert(id) }
        }
        var rows = Array(flagged.values).sorted { $0.flagged_at < $1.flagged_at }
        _ = try? lifecycle.db.read { db in
            for i in rows.indices {
                rows[i].back_at = try Int64.fetchOne(db, sql: "SELECT min(ts) FROM messages WHERE session_id=? AND ts > ? AND type='user'",
                                                     arguments: [rows[i].session_id, rows[i].flagged_at])
            }
        }
        perRun.sort()
        return Report(runs: entries.count, first_at: entries.first.map(ms), last_at: entries.last.map(ms),
                      modes: Array(Set(entries.compactMap { $0["mode"] as? String })).sorted(),
                      pressure_runs: entries.filter { (($0["pressure"] as? Int) ?? 1) >= 2 }.count,
                      median_candidates_mb: perRun.isEmpty ? 0 : perRun[perRun.count / 2], max_candidates_mb: perRun.last ?? 0,
                      slept: slept.count, spared: spared.mapValues(\.count), rows: rows)
    }

    func record(_ p: Plan) {
        guard let d = try? JSONEncoder.sorted.encode(p) else { return }
        _ = try? lifecycle.db.write { db in
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES('hibernation.last_run', ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                           arguments: [String(decoding: d, as: UTF8.self)])
        }
    }
}
