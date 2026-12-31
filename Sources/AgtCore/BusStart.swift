import Foundation
import GRDB

/// A new Claude Code session started for a bus thread ("New session…" in the thread, or when its session cannot be
/// reached). Seen on 2026-12-13: a request from a colleague went to a Remote Control session that only reports
/// messages, and "Go to session" offered to copy the resume command of a session that was running elsewhere. The user
/// wanted a session of their own to work on the request.
///
/// The session starts with the thread in its first prompt, so it works even without the hooks. The thread is handed to
/// it on its first hook (`BusStarts`, `BusDelivery.handToStarted`), not before: a tab that never opens leaves the thread
/// where it was, instead of with a session that does not exist.
public enum BusStart {
    public struct Message: Equatable, Sendable {
        public var stream: String
        public var seq: Int64
        public var sender: String
        public var ts: Int64
        public var text: String
        public init(stream: String, seq: Int64, sender: String, ts: Int64, text: String) {
            self.stream = stream; self.seq = seq; self.sender = sender; self.ts = ts; self.text = text
        }
    }

    /// Room of the inbox and reference of a message, as the delivery writes them (`RoomInbox.post`).
    public static func ref(bus: String, _ m: Message) -> String { "\(bus)/\(m.stream)/\(m.seq)" }

    /// Characters of messages the first prompt carries at most: the most recent ones, the rest through `agco bus show`.
    public static let maxChars = 30_000

    /// First prompt of the session: why it was opened, the thread's messages (the most recent within `maxChars`), and
    /// how to reply. `carried`: references of every message of the thread at this point, those left out included (the
    /// prompt points to them): none of them is delivered again (`BusDelivery.handToStarted`).
    public static func prompt(bus: String, busLabel: String, thread: String, me: String, messages: [Message],
                              maxChars: Int = maxChars, timeZone: TimeZone = .current) -> (text: String, carried: Set<String>) {
        let remote = messages.last { BusDelivery.name(of: $0.sender) != me }.map { BusDelivery.name(of: $0.sender) }
            ?? messages.last.map { BusDelivery.name(of: $0.sender) } ?? "?"
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = timeZone; f.dateFormat = "dd/MM HH:mm"
        var kept: [String] = []
        var used = 0
        for m in messages.reversed() {
            let who = BusDelivery.name(of: m.sender)
            let head = who == me ? L(format: "--- %@, you (%@):", f.string(from: Date(timeIntervalSince1970: Double(m.ts) / 1000)), who)
                                 : L(format: "--- %@, %@:", f.string(from: Date(timeIntervalSince1970: Double(m.ts) / 1000)), who)
            let block = head + "\n" + m.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !kept.isEmpty && used + block.count > maxChars { break }
            kept.append(block)
            used += block.count
        }
        var parts = [L(format: "Agent Companion: the user opened this session to handle thread #%@ of the bus “%@” with %@. Its messages, oldest first:",
                       thread, busLabel, remote)]
        let left = messages.count - kept.count
        if left > 0 {
            parts.append(L(format: "(%lld earlier messages left out: agco bus show #%@ --bus %@ shows them.)", left, thread, bus))
        }
        parts.append(kept.reversed().joined(separator: "\n\n"))
        parts.append(L(format: "Start with what the last message of %@ asks. To reply in this thread: agco bus send %@ \"<reply>\" --bus %@ --thread #%@. Show the user your reply before sending it: it goes out in their name.",
                       remote, remote, bus, thread))
        return (parts.joined(separator: "\n\n"), Set(messages.map { ref(bus: bus, $0) }))
    }

    /// Writes the first prompt to a private file, read by the launch command: a command typed into a new tab is cut at
    /// 1024 bytes (`Rooms.launchCommand`). The file is removed once the session has started (`BusStarts.take`).
    public static func writePrompt(_ text: String, session: String, in dir: URL = FileManager.default.temporaryDirectory) throws -> String {
        let f = dir.appendingPathComponent("agco-bus-\(session).txt")
        guard FileManager.default.createFile(atPath: f.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw AgtError.refused(L(format: "first prompt of the session: cannot write %@", f.path))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.path)
        return f.path
    }

    /// Command typed into the new tab. "--": a prompt may start with a dash.
    public static func launchCommand(cwd: String, configDir: String, session: String, promptFile: String,
                                     model: String? = nil, effort: String? = nil) -> String {
        "cd \(shellQuoted(cwd)) && \(ProfileLaunch.prefix(configDir: configDir)) --session-id \(session)\(CurrentSetup.suffix(model: model, effort: effort)) -- \"$(cat \(shellQuoted(promptFile)))\""
    }
}

/// Sessions started for a thread and not yet seen by a hook: their thread is handed to them on their first hook.
public final class BusStarts: @unchecked Sendable {
    public struct Pending: Equatable, Sendable {
        public var bus: String
        public var identity: String
        public var thread: String
        public var carried: Set<String>
        public var promptFile: String?
        public var at: Int64
        public init(bus: String, identity: String, thread: String, carried: Set<String>, promptFile: String?, at: Int64) {
            self.bus = bus; self.identity = identity; self.thread = thread; self.carried = carried
            self.promptFile = promptFile; self.at = at
        }
    }

    /// A tab that has not started its session after this long will not: the thread stays where it was.
    public static let ttl: Int64 = 15 * 60_000
    private let lock = NSLock()
    private var pending: [String: Pending] = [:]

    public init() {}

    public func add(_ session: String, _ p: Pending) {
        lock.lock(); defer { lock.unlock() }
        pending[session] = p
    }

    /// The pending start of this session, removed: the hand happens once.
    public func take(_ session: String, now: Int64 = nowMs()) -> Pending? {
        lock.lock(); defer { lock.unlock() }
        pending = pending.filter { now - $0.value.at < Self.ttl }
        return pending.removeValue(forKey: session)
    }

    public func cancel(_ session: String) {
        lock.lock(); defer { lock.unlock() }
        pending[session] = nil
    }
}

extension BusDelivery {
    /// Hands a thread to a session started for it (`BusStart`): it follows the thread from now on. The messages its first
    /// prompt carried (`carried`) are delivered nowhere else; queued messages that came later move to it, and those that
    /// reached another session in the meantime are copied to it. Returns the number of messages put in its queue.
    @discardableResult
    public static func handToStarted(_ db: Database, bus: String, identity: String, thread: String, to session: String,
                                     carried: Set<String>, now: Int64 = nowMs()) throws -> Int {
        try db.execute(sql: "INSERT OR IGNORE INTO bus_threads(bus_id, thread) VALUES(?, ?)", arguments: [bus, thread])
        try db.execute(sql: "UPDATE bus_threads SET claimed_by=?, handed_at=? WHERE bus_id=? AND thread=?",
                       arguments: [session, now, bus, thread])
        let room = "\(bus) #\(thread)"
        var queued = 0
        for r in try Row.fetchAll(db, sql: """
            SELECT id, ref FROM room_inbox WHERE room_id=? AND source='bus' AND delivered_at IS NULL AND session_id<>?
            """, arguments: [room, session]) {
            let id: Int64 = r["id"], ref: String? = r["ref"]
            if let ref, carried.contains(ref) {
                try db.execute(sql: "DELETE FROM room_inbox WHERE id=?", arguments: [id])
            } else {
                try db.execute(sql: "UPDATE OR IGNORE room_inbox SET session_id=?, route=NULL WHERE id=?", arguments: [session, id])
                if db.changesCount > 0 { queued += 1 } else { try db.execute(sql: "DELETE FROM room_inbox WHERE id=?", arguments: [id]) }
            }
        }
        for m in try unanswered(db, bus: bus, identity: identity, thread: thread) {
            let ref = "\(bus)/\(m["stream"] as String)/\(m["seq"] as Int64)"
            guard !carried.contains(ref),
                  try Bool.fetchOne(db, sql: "SELECT 1 FROM room_inbox WHERE session_id=? AND ref=?", arguments: [session, ref]) != true
            else { continue }
            _ = try RoomInbox.post(db, room: room, session: session, author: name(of: m["sender"] ?? ""), text: m["text"] ?? "",
                                   now: m["ts"] ?? now, source: "bus", ref: ref,
                                   route: L("thread of the session the user opened for it; this message came while it was starting."))
            queued += 1
        }
        return queued
    }
}
