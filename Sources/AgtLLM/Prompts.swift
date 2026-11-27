import Foundation

/// Prompts des tâches (§7.2) : `Resources/prompts/<type>.md`, embarqués dans le binaire.
/// La première ligne porte la version (`<!-- version: journal-1 -->`), enregistrée avec chaque exécution.
public enum Prompts {
    public struct Prompt: Sendable {
        public let version: String
        public let text: String
    }

    static func load(_ bytes: [UInt8]) -> Prompt {
        let s = String(decoding: bytes, as: UTF8.self)
        var lines = s.components(separatedBy: "\n")
        var version = "?"
        if let first = lines.first, first.hasPrefix("<!--"), let r = first.range(of: "version:") {
            version = first[r.upperBound...].replacingOccurrences(of: "-->", with: "").trimmingCharacters(in: .whitespaces)
            lines.removeFirst()
        }
        return Prompt(version: version, text: lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public static func prompt(_ t: TaskType) -> Prompt {
        switch t {
        case .titre: return load(PackageResources.titre_md)
        case .journal: return load(PackageResources.journal_md)
        case .retrospective: return load(PackageResources.retrospective_md)
        case .rapport: return load(PackageResources.rapport_md)
        case .nettoyage: return load(PackageResources.nettoyage_md)
        case .doublons: return load(PackageResources.doublons_md)
        case .export: return load(PackageResources.export_md)
        case .recherche: return load(PackageResources.recherche_md)
        }
    }

    /// Seconde phase de la recherche par le modèle : le tri des sessions candidates.
    public static var rechercheTri: Prompt { load(PackageResources.recherche_tri_md) }
}
