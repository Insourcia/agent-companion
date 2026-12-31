import AgtCore
import Foundation
import GRDB

/// Scheduled wake-ups of a session: `CronCreate` (one-shot or recurring) and `ScheduleWakeup` (`/loop`).
/// They live in the `claude` process. A session waiting for one looks idle, and hibernation has to know.
///
/// What a stop does to them (measured on 2.1.358, 2026-12-30, and in Claude Code's documentation): a `CronCreate` comes
/// back when the session is resumed before its time, and is lost without a word when it is resumed after; a
/// `ScheduleWakeup` never comes back.
///
/// Read from the transcript, which keeps for each `CronCreate` its prompt, its id, whether it recurs and
/// the time of the next fire (`toolUseResult.nextFireAt`), for each `CronDelete` the cancelled id, and a
/// `scheduled_task_fire` line for each one that ran. With a wake-up to come, `/exit` asks what to do with it (2.1.358,
/// 2026-12-31): "Exit and stop tasks" writes their ids as `ended`, and a resume does not bring them back; "Move to
/// background and exit" carries on in another session (`continued-in`), which runs them.
public enum ScheduledWakeups {
    /// A one-shot less than 5 min late can still fire (the session was busy at the scheduled time).
    static let lateGraceMs: Int64 = 5 * 60_000
    /// A recurring one expires on its own after 30 days (7 days before Claude Code 2.1.330).
    static let recurringLifeMs: Int64 = 30 * 24 * 3600_000
    static let loopID = "loop"

    public struct Wakeup: Equatable, Sendable {
        public var id: String
        public var recurring: Bool
        /// Created at (ms).
        public var createdAt: Int64
        /// Kept in the project's files rather than in the session: Claude Code catches it up by itself.
        public var durable: Bool
        /// Next known fire (ms), or end of life for a recurring one.
        public var until: Int64
        public var prompt: String = ""

        /// A one-shot of the session: it survives a sleep as long as the session is reopened in time (`ScheduledWake`).
        /// The next fire of a recurring one is not known from the transcript, and a `/loop` dies with its process.
        public var survivesSleep: Bool { !recurring && !durable && id != ScheduledWakeups.loopID }
    }

    /// Wake-ups neither cancelled nor run, from transcript JSONL lines (in file order), whatever their time.
    static func read(lines: some Sequence<Substring>, now: Int64) -> [Wakeup] {
        var byID: [String: Wakeup] = [:]
        var order: [String] = []
        var prompts: [String: String] = [:]   // by tool call
        var loop: Wakeup?                     // ScheduleWakeup: only one pending per session
        for line in lines {
            guard markers.contains(where: { line.contains($0) }),
                  let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
            if o["subtype"] as? String == fireMarker {
                if let id = o["taskId"] as? String, byID[id]?.recurring == false { byID[id] = nil }
                continue
            }
            if o["type"] as? String == continuedMarker {
                byID = [:]
                loop = nil
                continue
            }
            if let a = o["attachment"] as? [String: Any], a["type"] as? String == carryMarker {
                for id in a["ended"] as? [String] ?? [] { byID[id] = nil }
                continue
            }
            let ts = (o["timestamp"] as? String).flatMap(parseISO) ?? now
            let content = (o["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            if let r = o["toolUseResult"] as? [String: Any], let id = r["id"] as? String, let next = r["nextFireAt"] as? Double {
                let recurring = r["recurring"] as? Bool ?? false
                let call = content.first { $0["type"] as? String == "tool_result" }?["tool_use_id"] as? String
                if byID[id] == nil { order.append(id) }
                byID[id] = Wakeup(id: id, recurring: recurring, createdAt: ts, durable: r["durable"] as? Bool ?? false,
                                  until: recurring ? ts + recurringLifeMs : Int64(next), prompt: call.flatMap { prompts[$0] } ?? "")
                continue
            }
            for b in content where b["type"] as? String == "tool_use" {
                let input = b["input"] as? [String: Any] ?? [:]
                switch b["name"] as? String {
                case "CronCreate":
                    if let call = b["id"] as? String, let p = input["prompt"] as? String { prompts[call] = p }
                case "CronDelete":
                    if let id = input["id"] as? String { byID[id] = nil }
                case "ScheduleWakeup":
                    if input["stop"] as? Bool == true { loop = nil }
                    else if let d = input["delaySeconds"] as? Double {
                        loop = Wakeup(id: loopID, recurring: false, createdAt: ts, durable: false,
                                      until: ts + Int64(min(max(d, 60), 3600) * 1000))
                    }
                default: break
                }
            }
        }
        return order.compactMap { byID[$0] } + [loop].compactMap { $0 }
    }

    /// Wake-ups still pending at `now`. `processStart` (ms): start of the current `claude` process. A cron created before
    /// it came back with the resume, unless its time had already passed; a `/loop` did not.
    public static func pending(lines: some Sequence<Substring>, now: Int64, processStart: Int64 = 0) -> [Wakeup] {
        read(lines: lines, now: now).filter { w in
            guard w.until + (w.recurring ? 0 : lateGraceMs) > now else { return false }
            return w.durable || w.createdAt >= processStart || (w.id != loopID && w.until > processStart)
        }
    }

    /// One-shots of the session that Claude Code will not run any more: due since `from`, and either before the current
    /// process started (dropped at the resume) or `ScheduledWake.confirmMs` ago without having run.
    static func missed(lines: some Sequence<Substring>, from: Int64, processStart: Int64, now: Int64) -> [Wakeup] {
        read(lines: lines, now: now).filter {
            $0.survivesSleep && $0.until >= from && $0.until <= now
                && ($0.until <= processStart || $0.until + ScheduledWake.confirmMs <= now)
        }
    }

    public static func missed(transcript path: String, from: Int64, processStart: Int64, now: Int64) -> [Wakeup] {
        missed(lines: wakeupLines(file(path)), from: from, processStart: processStart, now: now)
    }

    /// Time of the next one-shot of a session about to be put to sleep. Reads the whole file rather than the index, which
    /// may not have caught up with a wake-up scheduled in the turn that just ended.
    static func next(transcript path: String, now: Int64) -> Int64? {
        read(lines: wakeupLines(file(path)), now: now).filter { $0.survivesSleep && $0.until > now }.map(\.until).min()
    }

    /// Whether automatic sleep must leave the session alone: a wake-up that would not survive, or that is close, or no
    /// way to reopen the session for it.
    static func keepAwake(_ pending: [Wakeup], now: Int64, canReopen: Bool) -> Bool {
        pending.contains { !canReopen || !$0.survivesSleep || $0.until - now < ScheduledWake.minSleepMs }
    }

    static func file(_ path: String) -> Data {
        (try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)) ?? Data()
    }

    /// Wake-ups pending for session `id` in profile `profileID`. Reads the transcript only from the first
    /// wake-up call of the last 30 days, and only if there is one.
    public static func pending(db: DatabasePool, session id: String, profileID: Int64, processStart: Int64, now: Int64) -> [Wakeup] {
        let since = now - recurringLifeMs
        let found = try? db.read { db -> (String, Int64)? in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT c.transcript_path AS path, min(m.byte_offset) AS start
                FROM tool_calls t JOIN messages m ON m.uuid = t.message_uuid JOIN session_copies c ON c.id = m.copy_id
                WHERE m.session_id = ? AND c.profile_id = ? AND c.is_subagent = 0 AND m.ts >= ?
                  AND t.tool IN ('CronCreate', 'ScheduleWakeup')
                """, arguments: [id, profileID, since]),
                  let path: String = row["path"], let start: Int64 = row["start"] else { return nil }
            return (path, start)
        }
        guard let (path, start) = found ?? nil, let h = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? h.close() }
        try? h.seek(toOffset: UInt64(max(0, start)))
        guard let data = try? h.readToEnd() else { return [] }
        return pending(lines: wakeupLines(data), now: now, processStart: processStart)
    }

    static let fireMarker = "scheduled_task_fire"
    static let carryMarker = "session_cron_carry"
    static let continuedMarker = "continued-in"
    static let markers = ["\"CronCreate\"", "\"CronDelete\"", "\"ScheduleWakeup\"", "nextFireAt", fireMarker, carryMarker, "\"\(continuedMarker)\""]

    /// Lines that mention wake-ups, in file order. A long session's transcript weighs tens
    /// of MB and the hibernation plan rereads it for each candidate: searching for the markers in the bytes
    /// (`memmem`) then splitting only their lines costs a fraction of four searches on every line.
    static func wakeupLines(_ data: Data) -> [Substring] {
        var ranges: [Range<Int>] = []
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            guard let base = buf.baseAddress else { return }
            let n = buf.count
            var starts = Set<Int>()
            for m in markers {
                let needle = Array(m.utf8)
                var from = 0
                while from < n, let hit = memmem(base + from, n - from, needle, needle.count) {
                    let at = base.distance(to: UnsafeRawPointer(hit))
                    var start = at
                    while start > 0, buf[start - 1] != 0x0A { start -= 1 }
                    let end = memchr(base + at, 0x0A, n - at).map { base.distance(to: UnsafeRawPointer($0)) } ?? n
                    if starts.insert(start).inserted { ranges.append(start..<end) }
                    from = end + 1
                }
            }
        }
        return ranges.sorted { $0.lowerBound < $1.lowerBound }.map { Substring(String(decoding: data[$0], as: UTF8.self)) }
    }

    static func parseISO(_ s: String) -> Int64? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) ?? ISO8601DateFormatter().date(from: s) { return Int64(d.timeIntervalSince1970 * 1000) }
        return nil
    }
}
