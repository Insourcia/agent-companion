import Foundation
import GRDB

/// Free limit resets given by Anthropic, noted by the user: they are lost when not used before their deadline.
///
/// Entered by hand: the usage endpoint only lists them for Anthropic's own apps (`ineligible_reason: "surface"` for this
/// one, seen on 2026-12-24), and Agent Companion does not pass itself off as Claude Code. Using a reset stays on claude.ai.
public enum LimitResetReminder {
    public static let usageURL = "https://claude.ai/settings/usage"
    static let key = "quota.limit_resets"
    /// Reminders before the deadline, the earliest first.
    public static let leads: [Int64] = [24 * 3_600_000, 3 * 3_600_000]

    public struct Entry: Codable, Equatable, Sendable {
        public var expiresAt: Int64
        /// Leads already announced, or already past when the entry was made.
        public var done: [Int64]
    }

    public static func read(_ db: Database) throws -> [Int64: Entry] {
        guard let s = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [key]),
              let d = try? JSONDecoder().decode([String: Entry].self, from: Data(s.utf8)) else { return [:] }
        return Dictionary(uniqueKeysWithValues: d.compactMap { k, v in Int64(k).map { ($0, v) } })
    }

    static func write(_ db: Database, _ all: [Int64: Entry]) throws {
        let d = Dictionary(uniqueKeysWithValues: all.map { (String($0.key), $0.value) })
        let json = String(decoding: try JSONEncoder().encode(d), as: UTF8.self)
        try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       arguments: [key, json])
    }

    /// Notes the deadline of a profile's reset; nil removes it (used, or entered by mistake).
    public static func set(_ db: Database, profile: Int64, expiresAt: Int64?, now: Int64) throws {
        var all = try read(db)
        all[profile] = expiresAt.map { e in Entry(expiresAt: e, done: leads.filter { e - $0 <= now }) }
        try write(db, all)
    }

    /// Profiles to remind now, with their deadline. Records them as reminded and drops expired entries.
    public static func takeDue(_ db: Database, now: Int64) throws -> [(profile: Int64, expiresAt: Int64)] {
        let before = try read(db)
        var all = before.filter { $0.value.expiresAt > now }
        var due: [(profile: Int64, expiresAt: Int64)] = []
        for (p, e) in all.sorted(by: { $0.key < $1.key }) {
            let reached = leads.filter { e.expiresAt - $0 <= now }
            guard reached.contains(where: { !e.done.contains($0) }) else { continue }
            all[p]?.done = reached
            due.append((p, e.expiresAt))
        }
        if all != before { try write(db, all) }
        return due
    }
}
