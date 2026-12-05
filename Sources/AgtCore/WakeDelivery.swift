import Foundation
import GRDB

/// Checks that a message handed to Claude Code by the watch (`agco hook rewake`) actually reached the model.
///
/// The watch writes the messages to stderr and exits with code 2; Claude Code queues them as a task
/// notification and starts a turn with them. The watch acknowledges right after writing, so a message Claude Code
/// drops afterwards was lost for good. Seen on 2026-12-05: the notification was queued, taken out of the queue
/// 22 ms later, and no turn followed; and a watch started by SessionStart on a resume whose output never reached
/// the queue at all. The daemon now reads the transcript after a wake and puts the messages back in the queue
/// (`requeue`) when nothing shows the model received them: the next watch or the next prompt delivers them again.
public enum WakeDelivery {
    public enum Verdict: Equatable, Sendable {
        /// The model received the messages: a turn, an attachment or a queue entry absorbed by a running turn.
        case confirmed
        /// Still in Claude Code's queue (the session is busy, or the check came too early): look again later.
        case waiting
        /// Taken out of the queue without a turn, or never queued: deliver again.
        case lost
    }

    /// Time Claude Code has to queue the notification and turn it into a turn once it leaves the queue.
    public static let grace: TimeInterval = 60
    /// Beyond this, a notification still waiting in the queue is delivered again: the process may have quit.
    public static let maxWait: TimeInterval = 30 * 60

    /// Verdict from the transcript lines written after the acknowledgement. `marker` is a line of the text the
    /// watch wrote (its arrival line): Claude Code repeats it in the queue entry and in the turn it starts.
    public static func verdict(lines: [String], marker: String, elapsed: TimeInterval) -> Verdict {
        var queued = false, leftQueue = false
        for line in lines {
            guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
            let carries = line.contains(marker) || strings(o).contains { $0.contains(marker) }
            if o["type"] as? String == "queue-operation" {
                switch o["operation"] as? String {
                case "enqueue":
                    if carries { queued = true; leftQueue = false }
                case "remove":
                    // Absorbed into the running turn (`absorbed_mid_turn`): the model sees it there.
                    if carries { return .confirmed }
                case "dequeue", "popAll":
                    if queued { leftQueue = true }
                default: break
                }
            } else if carries {
                return .confirmed
            }
        }
        if queued && !leftQueue { return elapsed < maxWait ? .waiting : .lost }
        return elapsed < grace ? .waiting : .lost
    }

    /// Every string of a decoded JSON line: the marker may be written with escaped characters.
    static func strings(_ v: Any) -> [String] {
        switch v {
        case let s as String: return [s]
        case let a as [Any]: return a.flatMap(strings)
        case let d as [String: Any]: return d.values.flatMap(strings)
        default: return []
        }
    }

    /// Transcript lines appended since `offset`, complete lines only.
    public static func lines(path: String, from offset: UInt64) -> [String] {
        guard let h = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? h.close() }
        guard (try? h.seek(toOffset: offset)) != nil, let data = try? h.readToEnd(), !data.isEmpty else { return [] }
        var text = String(decoding: data, as: UTF8.self)
        if !text.hasSuffix("\n"), let last = text.lastIndex(of: "\n") { text = String(text[..<last]) }
        else if !text.hasSuffix("\n") { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    /// Size of the transcript, where reading starts after an acknowledgement.
    public static func size(path: String) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.uint64Value
    }

    /// Puts back in the queue the messages delivered by this acknowledgement (`deliveredAt`), and only those: a
    /// message delivered again since then is left alone. Returns how many went back.
    @discardableResult
    public static func requeue(_ db: Database, ids: [Int64], deliveredAt: Int64) throws -> Int {
        guard !ids.isEmpty else { return 0 }
        try db.execute(sql: "UPDATE room_inbox SET delivered_at=NULL WHERE delivered_at=? AND id IN (\(ids.map { _ in "?" }.joined(separator: ",")))",
                       arguments: StatementArguments([deliveredAt] + ids))
        return db.changesCount
    }
}
