import Foundation
import GRDB

/// Team bus auto-replies.
///
/// A message addressed to this machine arrives on a thread. The session attached to the thread can reply on its own,
/// without being woken up or running anything: its reply is drafted by « Demander à cette session… » (a copy
/// without tools). Per-session setting, off by default:
/// - `draft`: the draft waits in the Threads view, the user reviews it then sends it;
/// - `direct`: "on-call" session, the reply goes out on its own, marked as automatic.
///
/// Safeguards: only requests addressed to this machine (no broadcast, no file), never a reply
/// to an auto-reply (two on-call sessions would reply to each other forever), a cost cap per
/// sender per day, a few replies per thread per hour at most, and diagnostic masking.
public enum BusAutoReply {
    public enum Mode: String, Codable, Sendable, CaseIterable {
        case off, draft, direct
    }

    /// `bus.autoreply` setting: session → mode. A missing session is `off`.
    public static let settingKey = "bus.autoreply"
    /// `bus.autoreply.daily_usd` setting: cap per sender per day, at API pricing.
    public static let capKey = "bus.autoreply.daily_usd"
    public static let defaultDailyUSD = 3.0
    public static let capRange = 0.5...50.0
    /// Replies per thread over a sliding hour; beyond that, control goes back to the user.
    public static let maxPerThreadPerHour = 4

    /// First line of a reply sent on its own. It tells the recipient no human reviewed it,
    /// and it is used to recognize an auto-reply so as never to auto-reply to it.
    public static let marker = "[réponse automatique"

    public static func header(session: String) -> String {
        "\(marker) de la session « \(session) », rédigée sans outils et non relue]"
    }

    public static func isAutomatic(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(marker)
    }

    /// Statuses of a `bus_autoreplies` row.
    public enum Status {
        public static let running = "in_progress"
        public static let draft = "draft"          // draft ready, not yet picked up
        public static let used = "used"            // picked up into the reply field
        public static let dismissed = "dismissed"
        public static let sent = "sent"
        public static let failed = "failed"
        public static let skipped = "skipped"      // safeguard: nothing was asked of the session
    }

    /// Why a received message does not trigger a reply, or nil if it does.
    public static func refusal(kind: String, text: String, recipient: String, me: String) -> String? {
        if recipient != me { return L("broadcast message, not addressed to this machine") }
        if kind != "demande" { return L(format: "message of type %@", kind) }
        if RoomInbox.callsForNoReply(text) { return L("message that calls for no reply") }
        if isAutomatic(text) { return L("auto-reply: auto-replies are never answered automatically") }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return L("empty message") }
        return nil
    }

    public static func modes(_ db: Database) throws -> [String: Mode] {
        guard let s = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [settingKey]),
              let raw = try? JSONDecoder().decode([String: String].self, from: Data(s.utf8)) else { return [:] }
        return raw.compactMapValues(Mode.init(rawValue:))
    }

    public static func mode(_ db: Database, session: String) throws -> Mode {
        try modes(db)[session] ?? .off
    }

    /// Writes a session's mode (`off` removes it from the setting).
    public static func setMode(_ db: Database, session: String, _ mode: Mode) throws {
        var all = try modes(db).mapValues(\.rawValue)
        all[session] = mode == .off ? nil : mode.rawValue
        let data = try JSONEncoder().encode(all)
        try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       arguments: [settingKey, String(decoding: data, as: UTF8.self)])
    }

    public static func dailyCap(_ db: Database) throws -> Double {
        guard let s = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [capKey]),
              let v = Double(s) else { return defaultDailyUSD }
        return min(max(v, capRange.lowerBound), capRange.upperBound)
    }

    /// Local midnight of `now`'s day, in milliseconds.
    public static func dayStart(_ now: Int64, calendar: Calendar = .current) -> Int64 {
        let d = Date(timeIntervalSince1970: Double(now) / 1000)
        return Int64(calendar.startOfDay(for: d).timeIntervalSince1970 * 1000)
    }

    /// Spent today for this sender (name only: `victor`, whatever the repository).
    public static func spentToday(_ db: Database, sender: String, now: Int64 = nowMs()) throws -> Double {
        try Double.fetchOne(db, sql: "SELECT coalesce(sum(cost_usd), 0) FROM bus_autoreplies WHERE sender=? AND created_at >= ?",
                            arguments: [sender, dayStart(now)]) ?? 0
    }

    /// Replies (attempted) on this thread within the hour.
    public static func recentOnThread(_ db: Database, bus: String, thread: String, now: Int64 = nowMs()) throws -> Int {
        try Int.fetchOne(db, sql: """
            SELECT count(*) FROM bus_autoreplies WHERE bus_id=? AND thread=? AND status != ? AND created_at >= ?
            """, arguments: [bus, thread, Status.skipped, now - 3_600_000]) ?? 0
    }

    /// Pending draft on a thread: the most recent, if it was neither picked up nor dismissed.
    public static func pendingDraft(_ db: Database, bus: String, thread: String) throws -> (id: Int64, text: String, session: String, cost: Double?)? {
        guard let r = try Row.fetchOne(db, sql: """
            SELECT id, draft, session_id, cost_usd, status FROM bus_autoreplies
            WHERE bus_id=? AND thread=? AND status IN (?, ?, ?, ?) ORDER BY created_at DESC LIMIT 1
            """, arguments: [bus, thread, Status.draft, Status.used, Status.dismissed, Status.sent]),
              (r["status"] as String?) == Status.draft, let text = r["draft"] as String? else { return nil }
        return (r["id"], text, r["session_id"], r["cost_usd"])
    }
}
