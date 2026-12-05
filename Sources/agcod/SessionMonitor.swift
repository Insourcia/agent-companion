import AgtCore
import AgtLifecycle
import AgtLive
import Foundation
import GRDB

/// Every 15 s, looks at the sessions Claude Code reports as working: one whose transcript has not moved for the
/// threshold while its process tree does nothing is probably stuck (`StallDetector`). One notification per episode,
/// and the `session_stalls` table for the list, the detail pane and the menu bar.
extension Services {
    nonisolated(unsafe) static var monitorTimer: DispatchSourceTimer?
    static let monitorQueue = DispatchQueue(label: "agcod.sessions.monitor", qos: .utility)
    /// Read and written on `monitorQueue` only.
    nonisolated(unsafe) static var stallCPU = TreeCPUWindow()
    nonisolated(unsafe) static var stallEpisodes = StallEpisodes()
    /// Stuck sessions as last written to `session_stalls` (session → last output).
    nonisolated(unsafe) static var stallsWritten: [String: Int64] = [:]
    static let monitorInterval: TimeInterval = 15

    static func startSessionMonitor(_ d: Daemon) {
        let t = DispatchSource.makeTimerSource(queue: monitorQueue)
        t.schedule(deadline: .now() + 10, repeating: monitorInterval, leeway: .seconds(2))
        t.setEventHandler { runSessionMonitor(d) }
        t.resume()
        monitorTimer = t
        registerSessionMonitorMethods(d)
    }

    struct StallSettings {
        var enabled: Bool
        var minutes: Int
        var thresholdMs: Int64 { Int64(minutes) * 60_000 }
    }

    static func stallSettings(_ d: Daemon) -> StallSettings {
        StallSettings(enabled: d.setting(StallDetector.enabledKey, as: Bool.self) ?? true,
                      minutes: StallDetector.minutes(d.setting(StallDetector.minutesKey, as: Int.self)))
    }

    static func runSessionMonitor(_ d: Daemon) {
        guard let live = Services.live else { return }
        let now = nowMs()
        let settings = stallSettings(d)
        let forks = Set((try? d.db.read { try String.fetchAll($0, sql: "SELECT fork_id FROM ask_forks") }) ?? [])
        let sessions = live.snapshot().filter { !forks.contains($0.entry.sessionId) }
        let stalled = detectStalls(d, sessions, settings: settings, now: now)
        stallEpisodes.keep(only: Set(sessions.map(\.entry.sessionId)))
        writeStalls(d, settings.enabled ? stalled.mapValues(\.lastOutput) : [:], now: now)
        if settings.enabled {
            for s in sessions {
                let sid = s.entry.sessionId
                guard let st = stalled[sid] else { continue }
                if stallEpisodes.shouldNotify(session: sid, stalled: true, lastOutputAt: st.episode) {
                    notifyStall(d, sid, lastOutputAt: st.lastOutput, now: now)
                }
            }
        }
    }

    struct Stalled {
        /// Last output: transcript write, or start of the working status if later.
        var lastOutput: Int64
        /// What identifies the episode: the last transcript write.
        var episode: Int64
    }

    /// Working sessions that look stuck. Samples the CPU of each working session's process tree; the history of a
    /// session is dropped as soon as it stops working.
    static func detectStalls(_ d: Daemon, _ sessions: [LiveSession], settings: StallSettings, now: Int64) -> [String: Stalled] {
        let working = sessions.filter { $0.entry.status == StallDetector.workingStatus }
        let workingIDs = Set(working.map(\.entry.sessionId))
        for sid in stallCPU.sessions where !workingIDs.contains(sid) { stallCPU.forget(sid) }
        guard !working.isEmpty else { return [:] }
        let table = Processes.all()
        var out: [String: Stalled] = [:]
        for s in working {
            let sid = s.entry.sessionId
            var procs: [String: Int64] = [:]
            let tree = [(s.entry.pid, s.startSec)] + Processes.descendants(of: s.entry.pid, in: table).map { ($0.pid, $0.startSec) }
            for (pid, start) in tree {
                guard let u = Processes.usage(pid) else { continue }
                procs["\(pid):\(start)"] = u.cpuMs + u.reapedChildrenCpuMs
            }
            stallCPU.record(session: sid, at: now, processes: procs)
            // No transcript found: no verdict (the session is not indexed yet).
            guard let lastWrite = lastTranscriptWrite(d, s) else { continue }
            let cpu = stallCPU.used(session: sid, windowMs: settings.thresholdMs, now: now)
            if StallDetector.isStalled(status: s.entry.status, lastOutputAt: lastWrite, workingSince: s.entry.statusUpdatedAt,
                                       cpuMs: cpu, now: now, thresholdMs: settings.thresholdMs),
               let last = StallDetector.lastOutput(lastWrite, s.entry.statusUpdatedAt) {
                out[sid] = Stalled(lastOutput: last, episode: lastWrite)
            }
        }
        return out
    }

    /// Last write to any of the session's transcripts (main one and subagents): the indexed copies, and the main
    /// transcript where Claude Code puts it, in case it is not indexed yet.
    static func lastTranscriptWrite(_ d: Daemon, _ s: LiveSession) -> Int64? {
        var paths = (try? d.db.read { db in
            try String.fetchAll(db, sql: "SELECT transcript_path FROM session_copies WHERE session_id=?", arguments: [s.entry.sessionId])
        }) ?? []
        if let cwd = s.entry.cwd {
            paths.append((s.configDir as NSString).appendingPathComponent("projects/\(Transfer.slug(cwd))/\(s.entry.sessionId).jsonl"))
        }
        var latest: Int64?
        for p in Set(paths) {
            guard let date = (try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date else { continue }
            let ms = Int64(date.timeIntervalSince1970 * 1000)
            latest = max(latest ?? ms, ms)
        }
        return latest
    }

    static func notifyStall(_ d: Daemon, _ sid: String, lastOutputAt: Int64, now: Int64) {
        let name = (try? d.db.read { try Queries.summary($0, id: sid)?.title }) ?? nil
        let title = L(format: "%@ may be stuck", name ?? String(sid.prefix(8)))
        let minutes = Int64(max(0, now - lastOutputAt) / 60_000)
        let body = L(format: "Working for %lld min with no output.", minutes)
        AgtLog.shared.info("session \(sid.prefix(8)) : rien depuis \(minutes) min, notification « bloquée »")
        _ = try? d.db.write { db in
            try db.execute(sql: "UPDATE session_stalls SET notified_at=? WHERE session_id=?", arguments: [now, sid])
        }
        notifySession(d, title: title, body: body, session: sid, category: "stall")
    }

    /// `session_stalls` follows the stuck sessions; written only when the list changes.
    static func writeStalls(_ d: Daemon, _ stalled: [String: Int64], now: Int64) {
        guard stalled != stallsWritten else { return }
        do {
            try d.db.write { db in
                for sid in stallsWritten.keys where stalled[sid] == nil {
                    try db.execute(sql: "DELETE FROM session_stalls WHERE session_id=?", arguments: [sid])
                }
                for (sid, last) in stalled where stallsWritten[sid] != last {
                    try db.execute(sql: """
                        INSERT INTO session_stalls(session_id, last_output_at, detected_at) VALUES(?, ?, ?)
                        ON CONFLICT(session_id) DO UPDATE SET last_output_at=excluded.last_output_at
                        """, arguments: [sid, last, now])
                }
            }
            stallsWritten = stalled
            d.server.notifyChanged(["session_stalls"])
        } catch {
            AgtLog.shared.error("sessions bloquées : \(error)")
        }
    }

    static func registerSessionMonitorMethods(_ d: Daemon) {
        // Setting and stuck sessions (`agco stall-alert`, Settings › Notifications).
        d.server.register("stall.status") { _ in
            let st = stallSettings(d)
            let rows = try d.db.read { db in
                try Row.fetchAll(db, sql: "SELECT session_id, last_output_at, detected_at, notified_at FROM session_stalls ORDER BY last_output_at")
                    .map { r -> JSONValue in
                        let sid: String = r["session_id"]
                        var o: [String: JSONValue] = ["session_id": .string(sid), "last_output_at": .int(r["last_output_at"] as Int64),
                                                      "detected_at": .int(r["detected_at"] as Int64)]
                        if let n: Int64 = r["notified_at"] { o["notified_at"] = .int(n) }
                        if let t = try Queries.summary(db, id: sid)?.title { o["title"] = .string(t) }
                        return .object(o)
                    }
            }
            return ["enabled": .bool(st.enabled), "minutes": .int(Int64(st.minutes)),
                    "min_minutes": .int(Int64(StallDetector.minutesRange.lowerBound)),
                    "max_minutes": .int(Int64(StallDetector.minutesRange.upperBound)),
                    "stalled": .array(rows)]
        }
    }
}
