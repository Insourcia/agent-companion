import Foundation
import GRDB

/// Sessions put to sleep, or closed, while Claude Code still had a one-shot wake-up to run for them (`CronCreate`). Claude Code
/// brings such a wake-up back when the session is resumed before its time, and runs it itself. Resumed after, it drops
/// the wake-up without a word (measured on 2.1.358, 2026-12-30). So the daemon reopens the session a little before the
/// time, and hands the prompt over itself when the time has passed.
///
/// Kept in a setting (JSON list), one plan per session: its next wake-up. The transcript holds the rest (`ScheduledWakeups`).
public enum ScheduledWake {
    public struct Plan: Codable, Sendable, Equatable {
        public var session: String
        /// Time of the next wake-up (ms).
        public var at: Int64
        /// Put to sleep at (ms): only the wake-ups due after it are this plan's business.
        public var createdAt: Int64
        /// Reopening since (ms): it takes a moment before the session is seen running.
        public var openingAt: Int64?
        /// The reopening failed and the user was told: not tried again, but the prompt is still handed over if they
        /// reopen the session themselves.
        public var failed: Bool?
        /// The user closed the session rather than putting it to sleep: it only counts as asleep for this wake-up, and is
        /// a closed session again without it.
        public var closed: Bool?
        public init(session: String, at: Int64, createdAt: Int64, openingAt: Int64? = nil, failed: Bool? = nil, closed: Bool? = nil) {
            self.session = session; self.at = at; self.createdAt = createdAt; self.openingAt = openingAt; self.failed = failed
            self.closed = closed
        }
    }

    public static let key = "sessions.scheduled_wakeups"
    /// Setting: closing a session keeps its wake-up (on by default).
    public static let keepOnCloseKey = "sessions.keep_wakeups_on_close"
    /// Reopened this long before the time. Claude Code never fires early (473 wake-ups checked), it only has to start.
    public static let leadMs: Int64 = 2 * 60_000
    /// Time left to a reopened session to be seen running, then to its watch to answer.
    public static let openingMs: Int64 = 5 * 60_000
    /// A wake-up Claude Code brought back and that has still not run this long after its time is handed over.
    public static let confirmMs: Int64 = 5 * 60_000
    /// Missed by more than this (Mac off or asleep), the prompt is not run any more: what it says is too old to act on.
    public static let staleMs: Int64 = 6 * 3_600_000
    /// Automatic sleep leaves a session alone when its wake-up is closer than this: reopening it would cost more than
    /// the memory it frees, and the prompt cache lasts one hour.
    public static let minSleepMs: Int64 = 3_600_000

    public enum State: Sendable, Equatable {
        case asleep
        /// Running since (ms).
        case running(since: Int64)
        /// Neither running nor asleep: being reopened, or closed by the user.
        case closed
    }

    public enum Decision: Sendable, Equatable {
        case wait
        /// Reopen the session now.
        case reopen
        /// Someone else is reopening it: give it time to start.
        case opening
        /// The session runs and the time has passed: read its transcript to see what did not run.
        case check
        /// Too late to run it: tell the user.
        case expire
        case drop
    }

    public static func decide(_ p: Plan, state: State, now: Int64) -> Decision {
        switch state {
        case .running(let since):
            // Resumed before the time, Claude Code runs it: only checked afterwards.
            return since < p.at && now < p.at + confirmMs ? .wait : .check
        case .asleep:
            if now < p.at - leadMs { return .wait }
            let stale = now - p.at > staleMs
            if p.failed == true { return stale ? .drop : .wait }
            if stale { return .expire }
            if let o = p.openingAt, now - o < openingMs { return .wait }
            return .reopen
        case .closed:
            guard let o = p.openingAt else { return .opening }
            return now - o < openingMs ? .wait : .drop
        }
    }

    // MARK: Storage

    public static func plans(_ db: Database) throws -> [Plan] {
        guard let s = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [key]) else { return [] }
        return (try? JSONDecoder().decode([Plan].self, from: Data(s.utf8))) ?? []
    }

    /// Read and rewritten in the caller's transaction: a sleep and the daemon's pass never overwrite each other.
    static func rewrite(_ db: Database, _ change: ([Plan]) -> [Plan]) throws {
        let before = try plans(db)
        let after = change(before)
        guard after != before else { return }
        let json = String(decoding: try JSONEncoder.agtLine.encode(after), as: UTF8.self)
        try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       arguments: [key, json])
    }

    /// Replaces the plan of its session.
    public static func set(_ db: Database, _ p: Plan) throws {
        try rewrite(db) { $0.filter { $0.session != p.session } + [p] }
    }

    /// Changes a plan unless it was removed or replaced since it was read.
    public static func update(_ db: Database, _ old: Plan, _ change: (inout Plan) -> Void) throws {
        try rewrite(db) { $0.map { p in
            guard p.session == old.session, p.createdAt == old.createdAt else { return p }
            var q = p
            change(&q)
            return q
        } }
    }

    /// True when there was one.
    @discardableResult
    public static func remove(_ db: Database, session: String) throws -> Bool {
        let had = try plans(db).contains { $0.session == session }
        if had { try rewrite(db) { $0.filter { $0.session != session } } }
        return had
    }

    /// Was this session closed by its user, and kept only for its wake-up?
    public static func isClosed(_ db: Database, session: String) throws -> Bool {
        try plans(db).contains { $0.session == session && $0.closed == true }
    }

    /// Next wake-up of each session that has one, for the lists.
    static func times(_ db: Database) throws -> [String: Int64] {
        Dictionary(try plans(db).map { ($0.session, $0.at) }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: Texts

    /// "12:47" today, "Thu 12:47" within the week, "14 Jan 12:47" beyond.
    public static func time(_ ms: Int64, now: Int64 = nowMs(), calendar: Calendar = .current) -> String {
        let d = Date(timeIntervalSince1970: Double(ms) / 1000), today = Date(timeIntervalSince1970: Double(now) / 1000)
        let f = DateFormatter()
        f.locale = Lang.locale
        f.timeZone = calendar.timeZone
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: today), to: calendar.startOfDay(for: d)).day ?? 0
        f.dateFormat = days == 0 ? "HH:mm" : abs(days) < 7 ? "EEE HH:mm" : "d MMM HH:mm"
        return f.string(from: d)
    }

    /// What a session is given for the wake-ups it missed: when each was due, how late it is, and its prompt.
    public static func missedText(_ missed: [(at: Int64, prompt: String)], now: Int64 = nowMs()) -> String {
        missed.sorted { $0.at < $1.at }.map { m in
            let late = max(1, (now - m.at) / 60_000)
            let by = late < 60 ? L(format: "%lld min late", late) : L(format: "%lld h %02lld late", late / 60, late % 60)
            return L(format: "Scheduled for %@ (%@):", time(m.at, now: now), by) + "\n" + m.prompt
        }.joined(separator: "\n\n")
    }
}
