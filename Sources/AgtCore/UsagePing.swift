import Foundation
import GRDB

/// Anonymous daily usage ping (docs/privacy.md, "Anonymous usage statistics"): at most once a day, one PostHog
/// event saying that a copy of the app is in use, with its version and a few yes/no or rounded counts. A random
/// identifier per Mac, generated here; never a name, path, email, session title or content. Off with
/// `analytics.enabled = false` (Settings › Daemon), and only sent by published builds.
public enum UsagePing {
    public static let enabledKey = "analytics.enabled"
    public static let installKey = "analytics.install_id"
    public static let lastDayKey = "analytics.last_day"
    public static let switchUsedKey = "analytics.switch_used_at"
    /// PostHog project key: write-only by design (it can send events, not read them), shipped in every copy.
    public static let projectKey = "phc_tZ3N7sNodkudvL7k5KM33uXc8EHLVdm5sHcdjSZs6hbK"
    public static let endpoint = URL(string: "https://eu.i.posthog.com/i/v0/e/")!

    /// Rounded count, so that the figure says how much the app is used without describing anyone's work.
    public static func bucket(_ n: Int) -> String {
        switch n {
        case 0: "0"
        case 1...5: "1-5"
        case 6...20: "6-20"
        case 21...100: "21-100"
        default: "100+"
        }
    }

    public static func setting(_ db: Database, _ key: String) throws -> String? {
        try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [key])
    }

    public static func isEnabled(_ db: Database) throws -> Bool { try setting(db, enabledKey) != "false" }

    /// This Mac's random identifier, created on first use. Stored JSON-encoded, like every setting.
    public static func installID(_ db: Database) throws -> String {
        if let s = try setting(db, installKey), let id = try? JSONDecoder().decode(String.self, from: Data(s.utf8)) { return id }
        let id = UUID().uuidString.lowercased()
        try db.execute(sql: "INSERT OR REPLACE INTO settings(key, value) VALUES(?, ?)", arguments: [installKey, "\"\(id)\""])
        return id
    }

    /// The event's properties: what the ping sends, and all of it.
    public static func properties(_ db: Database, now: Int64, version: String, build: String?) throws -> [String: Any] {
        let week = now - 7 * 86_400_000
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let profiles = try Int.fetchOne(db, sql: "SELECT count(*) FROM profiles WHERE enabled=1 AND agent='claude-code'") ?? 0
        let sessions = try Int.fetchOne(db, sql: "SELECT count(*) FROM sessions WHERE deleted_at IS NULL AND last_message_at >= ?", arguments: [week]) ?? 0
        let busMessages = try Int.fetchOne(db, sql: "SELECT count(*) FROM bus_messages WHERE ts >= ?", arguments: [week]) ?? 0
        let buses = (try setting(db, "bus.enabled")).flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? []
        let switched = (try setting(db, switchUsedKey)).flatMap { Int64($0) }.map { $0 >= week } ?? false
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        return ["app_version": version, "app_build": build ?? "", "macos": "\(os.majorVersion).\(os.minorVersion)", "arch": arch,
                "language": Lang.current, "profiles": profiles, "sessions_7d": bucket(sessions),
                "bus_enabled": !buses.isEmpty, "bus_messages_7d": bucket(busMessages), "session_move_7d": switched,
                "$process_person_profile": false, "$ip": NSNull()]
    }

    /// Body of the PostHog capture call.
    public static func payload(distinctID: String, properties: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["api_key": projectKey, "event": "daily_active", "distinct_id": distinctID,
                                                    "properties": properties], options: [.sortedKeys])
    }
}
