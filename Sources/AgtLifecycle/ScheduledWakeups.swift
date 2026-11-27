import AgtCore
import Foundation
import GRDB

/// Réveils programmés d'une session : `CronCreate` (ponctuel ou récurrent) et `ScheduleWakeup` (boucle `/loop`).
/// Ils vivent dans le processus `claude` : endormir la session les supprime (`durable: false`) ou les suspend
/// jusqu'au réveil. Une session qui attend l'un d'eux paraît inactive ; l'hibernation doit la laisser tranquille.
///
/// Lu dans le transcript, qui garde pour chaque `CronCreate` son identifiant, son caractère récurrent et
/// l'heure du prochain déclenchement (`toolUseResult.nextFireAt`), et pour chaque `CronDelete` l'identifiant annulé.
public enum ScheduledWakeups {
    /// Un ponctuel en retard de moins de 5 min peut encore partir (la session était occupée à l'heure dite).
    static let lateGraceMs: Int64 = 5 * 60_000
    /// Un récurrent expire seul au bout de 7 jours.
    static let recurringLifeMs: Int64 = 7 * 24 * 3600_000

    public struct Wakeup: Equatable, Sendable {
        public var id: String
        public var recurring: Bool
        /// Créé à (ms). Un réveil `durable: false` meurt avec le processus : créé avant son démarrage, il n'existe plus.
        public var createdAt: Int64
        public var durable: Bool
        /// Prochain déclenchement connu (ms), ou fin de vie pour un récurrent.
        public var until: Int64
    }

    /// Réveils encore attendus à `now`, d'après des lignes JSONL de transcript (dans l'ordre du fichier).
    /// `processStart` (ms) : démarrage du processus `claude` actuel ; les réveils non durables d'avant sont morts avec l'ancien.
    public static func pending(lines: some Sequence<Substring>, now: Int64, processStart: Int64 = 0) -> [Wakeup] {
        var byID: [String: Wakeup] = [:]
        var order: [String] = []
        var loops: [String: Wakeup] = [:]     // ScheduleWakeup : un seul en attente par session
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

    /// Réveils attendus par la session `id` dans le profil `profileID`. Ne lit le transcript qu'à partir du premier
    /// appel de réveil des 7 derniers jours, et seulement s'il y en a un.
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

    /// Lignes qui parlent de réveils, dans l'ordre du fichier. Le transcript d'une longue session pèse des dizaines
    /// de Mo et le plan d'hibernation le relit pour chaque candidate : chercher les marqueurs dans les octets
    /// (`memmem`) puis découper leurs seules lignes coûte une fraction de quatre recherches sur chaque ligne.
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
