import Foundation
import GRDB

/// What the user works with at the moment: an account, a model and an effort, in one place ("Right now, I use").
/// New sessions start with it, and so do the sessions resumed after a pause when `resumes` is on: left alone, a
/// session comes back with the account and the model it had, however old they are.
///
/// The account is the pinned profile (`profiles.pinned`), the same setting as in Settings › Profiles.
public struct CurrentSetup: Codable, Sendable, Equatable {
    public static let key = "sessions.current_setup"
    public static let accountKey = "profiles.pinned"
    /// Sessions that keep their own account, model and effort (JSON list of ids).
    public static let ownKey = "sessions.own_setup"
    /// Aliases offered in the interface: Claude Code resolves each to the latest version.
    public static let models = ["opus", "sonnet", "haiku", "fable"]

    public var account: Int64?
    public var model: String?
    public var effort: String?
    /// Also for resumed sessions. Off until the setup is chosen: a profile pinned before it existed only concerned
    /// new sessions.
    public var resumes = false

    enum CodingKeys: String, CodingKey { case model, effort, resumes }

    public init(account: Int64? = nil, model: String? = nil, effort: String? = nil, resumes: Bool = false) {
        self.account = account; self.model = model; self.effort = effort; self.resumes = resumes
    }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        effort = try c.decodeIfPresent(String.self, forKey: .effort)
        resumes = try c.decodeIfPresent(Bool.self, forKey: .resumes) ?? false
    }

    private static func value(_ db: Database, _ key: String) throws -> String? {
        try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [key])
    }

    private static func put(_ db: Database, _ key: String, _ value: String?) throws {
        guard let value else { return try db.execute(sql: "DELETE FROM settings WHERE key=?", arguments: [key]) }
        try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       arguments: [key, value])
    }

    /// False until something was chosen here.
    public static func isChosen(_ db: Database) throws -> Bool { try value(db, key) != nil }

    public static func load(_ db: Database) throws -> CurrentSetup {
        var s = try value(db, key).flatMap { try? JSONDecoder().decode(CurrentSetup.self, from: Data($0.utf8)) } ?? CurrentSetup()
        s.account = try value(db, accountKey).flatMap(Int64.init)
        return s
    }

    public func save(_ db: Database) throws {
        try Self.put(db, Self.key, String(decoding: try JSONEncoder().encode(self), as: UTF8.self))
        try Self.put(db, Self.accountKey, account.map(String.init))
    }

    public static func ownSessions(_ db: Database) throws -> [String] {
        try value(db, ownKey).flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? []
    }

    public static func setOwn(_ db: Database, session id: String, on: Bool) throws {
        let list = try ownSessions(db).filter { $0 != id } + (on ? [id] : [])
        try put(db, ownKey, list.isEmpty ? nil : String(decoding: try JSONEncoder().encode(list), as: UTF8.self))
    }

    /// Command line options, the model last (`Lifecycle.storedModel` reads it back from there).
    public static func options(model: String?, effort: String?) -> [String] {
        (effort.map { ["--effort", $0] } ?? []) + (model.map { ["--model", $0] } ?? [])
    }

    public static func suffix(model: String?, effort: String?) -> String {
        options(model: model, effort: effort).map { " " + ($0.hasPrefix("--") ? $0 : shellQuoted($0)) }.joined()
    }
}

/// What resuming a session changes to match the current setup. Nil fields are left as the session has them.
public struct ResumeSetup: Codable, Sendable, Hashable {
    public enum Reason: String, Codable, Sendable {
        /// Matches the current setup.
        case current
        /// Its cache is still warm: another account or another model would read the whole conversation again at full
        /// price, so only the effort follows (and only with a model whose cache survives it).
        case warm
        /// The session keeps its own settings, as asked.
        case own
    }

    public var account: ResumeProfile?
    public var model: String?
    public var effort: String?
    public var reason: Reason

    public init(account: ResumeProfile? = nil, model: String? = nil, effort: String? = nil, reason: Reason) {
        self.account = account; self.model = model; self.effort = effort; self.reason = reason
    }

    /// Nil when nothing is set for resumed sessions, or for a session that is not Claude Code's. `from`: the profile it
    /// would resume in on its own.
    public static func plan(_ db: Database, sessionID id: String, from: Int64?, now: Int64 = nowMs()) throws -> ResumeSetup? {
        let s = try CurrentSetup.load(db)
        guard s.resumes, s.account != nil || s.model != nil || s.effort != nil, !OpenCode.isSessionID(id) else { return nil }
        if try CurrentSetup.ownSessions(db).contains(id) { return ResumeSetup(reason: .own) }
        if let c = try PromptCache.load(db, sessionID: id), c.isWarm(at: Date(timeIntervalSince1970: Double(now) / 1000)),
           try !isExhausted(db, profile: from, now: now) {
            return ResumeSetup(effort: EffortLevel.keepsCache(model: c.model) ? s.effort : nil, reason: .warm)
        }
        var account: ResumeProfile?
        if let a = s.account, a != from,
           let r = try Row.fetchOne(db, sql: "SELECT config_dir, label FROM profiles WHERE id=? AND enabled=1 AND agent='claude-code'", arguments: [a]) {
            let dir: String = r["config_dir"]
            account = ResumeProfile(profileID: a, configDir: dir, label: ResumeProfile.label(r["label"], configDir: dir), reason: .current)
        }
        return ResumeSetup(account: account, model: s.model, effort: s.effort, reason: .current)
    }

    /// An account at its limit answers nothing: its warm cache is no reason to stay on it. A reading older than an hour
    /// proves nothing.
    static func isExhausted(_ db: Database, profile: Int64?, now: Int64) throws -> Bool {
        guard let profile else { return false }
        return try Bool.fetchOne(db, sql: """
            SELECT 1 FROM (SELECT utilization, resets_at, max(read_at) FROM quota_readings
                           WHERE profile_id=? AND "window" IN ('five_hour', 'seven_day') AND read_at > ? GROUP BY "window")
            WHERE utilization >= 99.5 AND resets_at > ? LIMIT 1
            """, arguments: [profile, now - 3_600_000, now]) ?? false
    }
}
