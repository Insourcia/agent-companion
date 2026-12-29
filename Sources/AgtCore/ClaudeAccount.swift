import Foundation

/// Claude account of a profile, read from Claude Code's account file (`oauthAccount`).
/// Two folders can carry the same account (seen: `~/.claude` and `~/.claude-1`), and a folder can switch
/// accounts after a `/login`. The account, not the folder, carries the quotas.
public struct ClaudeAccount: Equatable, Sendable {
    public let uuid: String
    public let email: String?

    public init(uuid: String, email: String?) { self.uuid = uuid; self.email = email }

    /// Account file: `~/.claude.json` for `~/.claude`, `<dossier>/.claude.json` for other profiles.
    public static func file(configDir: String) -> String {
        let dir = (configDir as NSString).standardizingPath
        let home = (NSHomeDirectory() as NSString).standardizingPath
        return dir == home + "/.claude" ? home + "/.claude.json" : dir + "/.claude.json"
    }

    public static func read(configDir: String) -> ClaudeAccount? {
        FileManager.default.contents(atPath: file(configDir: configDir)).flatMap(parse)
    }

    public static func parse(_ data: Data) -> ClaudeAccount? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = root["oauthAccount"] as? [String: Any],
              let uuid = account["accountUuid"] as? String, !uuid.isEmpty else { return nil }
        return ClaudeAccount(uuid: uuid, email: (account["emailAddress"] as? String).flatMap { $0.isEmpty ? nil : $0 })
    }
}
