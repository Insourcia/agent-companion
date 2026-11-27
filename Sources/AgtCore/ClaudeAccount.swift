import Foundation

/// Compte Claude d'un profil, lu dans le fichier de compte de Claude Code (`oauthAccount`).
/// Deux dossiers peuvent porter le même compte (vécu : `~/.claude` et `~/.claude-1`), et un dossier peut changer de
/// compte après un `/login`. C'est le compte, pas le dossier, qui porte les quotas.
public struct ClaudeAccount: Equatable, Sendable {
    public let uuid: String
    public let email: String?

    public init(uuid: String, email: String?) { self.uuid = uuid; self.email = email }

    /// Fichier de compte : `~/.claude.json` pour `~/.claude`, `<dossier>/.claude.json` pour les autres profils.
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
