import AgtCore
import Foundation
import GRDB

/// Opens an account's 5-hour window as soon as the previous one has reset, by sending one word to Claude.
///
/// The window starts with the first message and lasts five hours: the sooner it starts, the sooner the next one comes.
/// Off by default, one switch per Claude account (two profiles of the same account share their quotas). What it brings
/// is counted from the start (`Summary`), so that the user can judge whether to keep it.
///
/// Everything here is pure or limited to the `settings` table; the daemon reads the quotas and sends the message.
public enum WindowOpener {
    static let key = "quota.open_window"
    public static let window = "five_hour"
    static let windowMs: Int64 = 5 * 3_600_000
    /// Above this, the rest of the week is left to the user's own messages.
    public static let weekLimit = 95.0
    /// Left to the user's own message, and to the reset itself, before anything is sent.
    static let graceMs: Int64 = 30_000
    /// Two attempts for a free window, then one pair an hour: a Mac offline all night does not try 500 times.
    static let retryMs: Int64 = 2 * 60_000
    static let pauseMs: Int64 = 3_600_000
    static let keepMs: Int64 = 60 * 86_400_000

    public struct Opening: Codable, Equatable, Sendable {
        /// Time of the message, and reset of the window it opened.
        public var at: Int64
        public var resetsAt: Int64
        /// First use of the account in that window; nil as long as there is none.
        public var firstUseAt: Int64?
    }

    public struct Entry: Codable, Equatable, Sendable {
        public var enabled = false
        /// Attempts for the window free now, and the time of the last one. Recorded before sending.
        public var tries = 0
        public var lastTryAt: Int64?
        /// The last message went through: no other one until a later reading says the window is still closed.
        public var sent = false
        public var error: String?
        public var openings: [Opening] = []
        public init() {}
    }

    /// Key of an account: its identifier, or the profile when it is not known.
    public static func accountKey(profile: Int64, account: String?) -> String { account ?? "profile:\(profile)" }

    // MARK: Setting

    public static func read(_ db: Database) throws -> [String: Entry] {
        guard let s = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [key]) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: Data(s.utf8))) ?? [:]
    }

    public static func update(_ db: Database, account: String, _ change: (inout Entry) -> Void) throws {
        var all = try read(db)
        var entry = all[account] ?? Entry()
        change(&entry)
        guard entry != all[account] else { return }
        all[account] = entry
        try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       arguments: [key, String(decoding: try JSONEncoder().encode(all), as: UTF8.self)])
    }

    // MARK: Decision

    /// Is there something to send now? `readAt`: time of the 5-hour reading.
    public static func isDue(_ e: Entry, windows: [QuotaWindow], readAt: Int64, now: Int64) -> Bool {
        guard e.enabled, let five = windows.first(where: { $0.window == window }) else { return false }
        if let reset = five.resetsAt, now < reset + graceMs { return false }
        if let week = windows.first(where: { $0.window == "seven_day" }), week.utilization >= weekLimit,
           week.resetsAt.map({ $0 > now }) ?? true { return false }
        guard let last = e.lastTryAt, e.tries > 0 else { return true }
        // Sent, but no reading since (network, expired token): the message counts until proven otherwise.
        if e.sent, readAt <= last, now < last + windowMs { return false }
        return now - last >= (e.tries.isMultiple(of: 2) ? pauseMs : retryMs)
    }

    /// Brings the entry in line with a reading: the window is open, so the attempt is over. It counts as an opening when
    /// the window started with it; one opened by the user in the meantime does not.
    public static func settle(_ e: inout Entry, windows: [QuotaWindow], now: Int64) {
        guard e.tries > 0, let last = e.lastTryAt, let reset = windows.first(where: { $0.window == window })?.resetsAt, reset > now else { return }
        // The start is rounded down to ten minutes, hence a reset between 4 h 50 and 5 h after the message.
        if e.sent, reset > last + windowMs - 11 * 60_000, reset <= last + windowMs + 60_000 {
            e.openings.append(Opening(at: last, resetsAt: reset))
        }
        e.openings.removeAll { $0.at < now - keepMs }
        e.tries = 0
        e.sent = false
        e.error = nil
    }

    // MARK: Counter

    public struct Summary: Equatable, Sendable {
        public var opened = 0
        /// Windows used before their end, and the time by which they came sooner than without the switch.
        public var used = 0
        public var gainedMs: Int64 = 0

        public init(opened: Int = 0, used: Int = 0, gainedMs: Int64 = 0) {
            self.opened = opened; self.used = used; self.gainedMs = gainedMs
        }

        /// "12 windows opened, 7 used, 9 h 40 gained"; nil before the first one.
        public var text: String? {
            guard opened > 0 else { return nil }
            let count = opened == 1 ? L("1 window opened") : L(format: "%lld windows opened", opened)
            guard used > 0 else { return count }
            return count + ", " + L(format: "%lld used, %@ gained", used, QuotaText.duration(Double(gainedMs) / 1000))
        }
    }

    public static func summary(_ e: Entry) -> Summary {
        e.openings.reduce(into: Summary()) { s, o in
            s.opened += 1
            guard let first = o.firstUseAt else { return }
            s.used += 1
            s.gainedMs += max(0, first - o.at)
        }
    }

    /// Records the first use of each window opened, from the replies of the sessions of the account's profiles.
    /// The message sent by the switch is not one of them: it leaves no session.
    public static func recordFirstUses(_ db: Database, account: String, profiles: [Int64]) throws {
        guard let e = try read(db)[account], !profiles.isEmpty else { return }
        var found: [Int64: Int64] = [:]
        for o in e.openings where o.firstUseAt == nil {
            found[o.at] = try Int64.fetchOne(db, sql: """
                SELECT min(m.ts) FROM messages m JOIN session_copies c ON c.id = m.copy_id
                WHERE m.tokens_in IS NOT NULL AND m.ts > ? AND m.ts < ? AND c.profile_id IN (\(profiles.map(String.init).joined(separator: ",")))
                """, arguments: [o.at, o.resetsAt])
        }
        guard !found.isEmpty else { return }
        try update(db, account: account) { e in
            for i in e.openings.indices { if let t = found[e.openings[i].at] { e.openings[i].firstUseAt = t } }
        }
    }
}
