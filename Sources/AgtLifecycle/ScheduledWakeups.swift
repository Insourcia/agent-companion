import AgtCore
import Foundation
import GRDB

/// Scheduled wake-ups of a session: `CronCreate` (one-shot or recurring) and `ScheduleWakeup` (`/loop`).
/// They live in the `claude` process: putting the session to sleep deletes them (`durable: false`) or suspends
/// them until wake. A session waiting for one looks idle; hibernation must leave it alone.
///
/// Read from the transcript, which keeps for each `CronCreate` its id, whether it recurs and
/// the time of the next fire (`toolUseResult.nextFireAt`), and for each `CronDelete` the cancelled id.
public enum ScheduledWakeups {
    /// A one-shot less than 5 min late can still fire (the session was busy at the scheduled time).
    static let lateGraceMs: Int64 = 5 * 60_000
    /// A recurring one expires on its own after 7 days.
    static let recurringLifeMs: Int64 = 7 * 24 * 3600_000

    public struct Wakeup: Equatable, Sendable {
        public var id: String
        public var recurring: Bool
        /// Created at (ms). A `durable: false` wake-up dies with the process: created before its start, it no longer exists.
        public var createdAt: Int64
        public var durable: Bool
        /// Next known fire (ms), or end of life for a recurring one.
        public var until: Int64
    }

    /// Wake-ups still pending at `now`, from transcript JSONL lines (in file order).
    /// `processStart` (ms): start of the current `claude` process; non-durable wake-ups from before died with the old one.
    public static func pending(lines: some Sequence<Substring>, now: Int64, processStart: Int64 = 0) -> [Wakeup] {
        var byID: [String: Wakeup] = [:]
        var order: [String] = []
        var loops: [String: Wakeup] = [:]     // ScheduleWakeup: only one pending per session
        for line in lines {
            guard line.contains("\"CronCreate\"") || line.contains("\"CronDelete\"") || line.contains("\"ScheduleWakeup\"")
                    || line.contains("nextFireAt"),
                  let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
            let ts = (o["timestamp"] as? String).flatMap(parseISO) ?? now
            if let r = o["toolUseResult"] as? [String: Any], let id = r["id"] as? String, let next = r["nextFireAt"] as? Double {
                let recurring = r["recurring"] as? Bool ?? false
                if byID[id] == nil { order.append(id) }
                byID[id] = Wakeup(id: id, recurring: recurring, createdAt: ts, durable: r["durable"] as? Bool ?? false,
                                  until: recurring ? ts + recurringLifeMs : Int64(next))
                continue
            }
            guard let content = (o["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            for b in content where b["type"] as? String == "tool_use" {
                let input = b["input"] as? [String: Any] ?? [:]
                switch b["name"] as? String {
                case "CronDelete":
                    if let id = input["id"] as? String { byID[id] = nil }
                case "ScheduleWakeup":
                    if input["stop"] as? Bool == true { loops = [:] }
                    else if let d = input["delaySeconds"] as? Double {
                        loops = ["loop": Wakeup(id: "loop", recurring: false, createdAt: ts, durable: false,
                                                until: ts + Int64(min(max(d, 60), 3600) * 1000))]
                    }
                default: break
                }
            }
        }
        let crons = order.compactMap { byID[$0] }
        return (crons + loops.values).filter { ($0.durable || $0.createdAt >= processStart) && $0.until + ($0.recurring ? 0 : lateGraceMs) > now }
    }

    /// Wake-ups pending for session `id` in profile `profileID`. Reads the transcript only from the first
    /// wake-up call of the last 7 days, and only if there is one.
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

    static let markers = ["\"CronCreate\"", "\"CronDelete\"", "\"ScheduleWakeup\"", "nextFireAt"]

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
