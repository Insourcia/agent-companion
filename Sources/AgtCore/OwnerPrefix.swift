import Foundation

/// Préfixe de propriétaire posé devant un nom de session (« RJ · Reprise du skill job-search ») pour qu'une liste
/// Remote Control partagée dise à qui est chaque session. Il reste dans le nom ; la liste de l'app l'atténue.
public enum OwnerPrefix {
    /// Sépare « RJ · » du reste du nom : des initiales (1 à 4 lettres majuscules), le point médian, puis un nom
    /// non vide. Rend nil quand le nom n'a pas cette forme.
    public static func split(_ name: String) -> (prefix: String, rest: String)? {
        guard let r = name.range(of: #"^\p{Lu}{1,4} · (?=\S)"#, options: .regularExpression) else { return nil }
        return (String(name[r]), String(name[r.upperBound...]))
    }
}
