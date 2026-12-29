import Foundation
import GRDB

/// A configuration folder that has seen several Claude accounts: the user logs out and back in
/// instead of keeping one folder per account. There is no Anthropic login a third-party app can
/// offer; the clean way is one folder per account, logged in once through Claude Code's `/login`
/// (`profiles.add`). Each account keeps its login in the keychain there.
public struct AccountSwitch: Sendable, Hashable, Identifiable {
    public var profileID: Int64
    public var configDir: String
    public var label: String
    public var currentUUID: String
    public var currentEmail: String?
    public var otherUUID: String
    public var otherEmail: String?
    public var otherLastSeen: Int64

    public var id: String { "\(profileID):\(otherUUID)" }

    public init(profileID: Int64, configDir: String, label: String, currentUUID: String, currentEmail: String?,
                otherUUID: String, otherEmail: String?, otherLastSeen: Int64) {
        self.profileID = profileID; self.configDir = configDir; self.label = label
        self.currentUUID = currentUUID; self.currentEmail = currentEmail
        self.otherUUID = otherUUID; self.otherEmail = otherEmail; self.otherLastSeen = otherLastSeen
    }

    public var currentName: String { currentEmail ?? L(format: "account %@", String(currentUUID.prefix(8))) }
    public var otherName: String { otherEmail ?? L("another account") }

    /// Records that an account is logged in in this folder. `last_seen` is only rewritten once an hour.
    public static func record(_ db: Database, profileID: Int64, account: ClaudeAccount, at: Int64) throws {
        try db.execute(sql: """
            INSERT INTO profile_accounts(profile_id, account_uuid, email, first_seen, last_seen) VALUES(?, ?, ?, ?, ?)
            ON CONFLICT(profile_id, account_uuid) DO UPDATE SET email = coalesce(excluded.email, email), last_seen = excluded.last_seen
            WHERE last_seen < excluded.last_seen - 3600000 OR (excluded.email IS NOT NULL AND email IS NOT excluded.email)
            """, arguments: [profileID, account.uuid, account.email, at, at])
    }

    /// Tracked folders that have seen an account other than the current one, when that other account does not already
    /// have its own folder and at least one account of the folder was not dismissed with « Ignorer ». Most recent per folder.
    public static func detect(_ db: Database) throws -> [AccountSwitch] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT p.id, p.config_dir, p.label, p.account_uuid AS cur, p.account_email AS cur_email,
                   a.account_uuid AS other, a.email AS other_email, a.last_seen
            FROM profile_accounts a JOIN profiles p ON p.id = a.profile_id
            WHERE p.agent = 'claude-code' AND p.enabled = 1 AND p.account_uuid IS NOT NULL
              AND a.account_uuid != p.account_uuid
              AND NOT EXISTS (SELECT 1 FROM profiles o WHERE o.id != p.id AND o.account_uuid = a.account_uuid)
              -- « Ignorer » marque les comptes déjà vus : la question ne revient qu'avec un compte nouveau.
              AND EXISTS (SELECT 1 FROM profile_accounts n WHERE n.profile_id = p.id AND n.ignored = 0)
            ORDER BY a.last_seen DESC
            """)
        var seen = Set<Int64>()
        return rows.compactMap { r in
            let pid: Int64 = r["id"]
            guard seen.insert(pid).inserted else { return nil }
            let dir: String = r["config_dir"]
            return AccountSwitch(profileID: pid, configDir: dir, label: r["label"] ?? Self.folderLabel(dir),
                                 currentUUID: r["cur"], currentEmail: r["cur_email"],
                                 otherUUID: r["other"], otherEmail: r["other_email"], otherLastSeen: r["last_seen"])
        }
    }

    /// Other accounts seen in a folder (for `agco profiles`), most recent first.
    public static func others(_ db: Database, profileID: Int64) throws -> [(uuid: String, email: String?)] {
        try Row.fetchAll(db, sql: """
            SELECT a.account_uuid, a.email FROM profile_accounts a JOIN profiles p ON p.id = a.profile_id
            WHERE a.profile_id = ? AND a.account_uuid IS NOT p.account_uuid ORDER BY a.last_seen DESC
            """, arguments: [profileID]).map { ($0["account_uuid"], $0["email"]) }
    }

    /// « Ignorer »: accounts already seen in this folder no longer trigger the question; a third one does.
    public static func ignore(_ db: Database, profileID: Int64) throws {
        try db.execute(sql: "UPDATE profile_accounts SET ignored = 1 WHERE profile_id = ?", arguments: [profileID])
    }

    /// Name suggested for the second account's folder: the local part of the e-mail, otherwise « travail ».
    public static func suggestedName(email: String?, taken: Set<String> = []) -> String {
        var base = "travail"
        if let local = email?.split(separator: "@").first {
            let clean = String(local.lowercased().filter { c in c.isLetter || c.isNumber || c == "-" }.prefix(20))
            if !clean.isEmpty { base = clean }
        }
        var name = base, n = 2
        while taken.contains(name) { name = "\(base)-\(n)"; n += 1 }
        return name
    }

    static func folderLabel(_ dir: String) -> String {
        (dir as NSString).lastPathComponent.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    /// `/Users/x/.claude` → `~/.claude`.
    public static func shorten(_ dir: String) -> String {
        let home = NSHomeDirectory()
        return dir.hasPrefix(home) ? "~" + dir.dropFirst(home.count) : dir
    }
}
