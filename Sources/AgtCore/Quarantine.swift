import CoreServices
import Foundation

/// Attribut de quarantaine de macOS (`com.apple.quarantine`), celui qu'un navigateur pose sur un téléchargement : à
/// l'ouverture, Gatekeeper contrôle une app, une image disque ou un script venus d'ailleurs et demande confirmation.
/// Le démon n'est pas en bac à sable : rien ne le pose pour lui.
public enum Quarantine {
    public static let attribute = "com.apple.quarantine"

    /// Marque `url` comme venu d'ailleurs. Rend `false` si l'attribut n'a pas pu être posé (volume sans attributs
    /// étendus) : le fichier reste, sans la protection.
    @discardableResult
    public static func mark(_ url: URL, agent: String = "Agent Companion") -> Bool {
        var u = url
        var v = URLResourceValues()
        v.quarantineProperties = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
            kLSQuarantineAgentNameKey as String: agent,
        ]
        do { try u.setResourceValues(v) } catch {
            AgtLog.shared.info("quarantaine non posée sur \(url.lastPathComponent) : \(error.localizedDescription)")
            return false
        }
        return isMarked(url)
    }

    public static func isMarked(_ url: URL) -> Bool {
        getxattr(url.path, attribute, nil, 0, 0, 0) > 0
    }
}
