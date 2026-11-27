import Foundation

/// Choix des quotas de la barre des menus (réglage `menubar.quotas`), repris d'Agent Burn Custom : vide =
/// automatique, `icone` = l'icône seule, sinon les profils choisis, dans l'ordre où ils s'empilent, de haut en bas.
/// Comme dans Agent Burn depuis dd954cc, cet ordre est propre à la barre : il ne suit pas les onglets de la vue
/// Quotas, et le changer ne les réordonne pas.
public enum MenuBarSelection {
    /// Deux valeurs au plus, une par ligne : au-delà, l'élément de barre s'élargit.
    public static let limit = 2
    public static let iconOnly = "icone"

    /// Profils enregistrés, dans leur ordre et sans doublon ; vide en automatique comme pour l'icône seule.
    public static func chosen(_ saved: String) -> [Int64] {
        var seen = Set<Int64>()
        return saved.split(separator: ",")
            .compactMap { Int64($0.trimmingCharacters(in: .whitespaces)) }
            .filter { seen.insert($0).inserted }
    }

    /// Profils affichés, de haut en bas : ceux enregistrés qui existent encore, dans l'ordre enregistré ; s'il n'en
    /// reste aucun, le choix automatique.
    public static func displayed(available: [Int64], saved: String, automatic: () -> [Int64]) -> [Int64] {
        if saved == iconOnly { return [] }
        let hits = chosen(saved).filter(available.contains)
        if !hits.isEmpty { return Array(hits.prefix(limit)) }
        return Array(automatic().prefix(limit))
    }

    /// Réglage après avoir coché ou décoché un profil : ceux déjà affichés gardent leur ligne, un profil ajouté va
    /// en bas. Tout décocher laisse l'icône seule.
    public static func toggled(_ id: Int64, on: Bool, displayed: [Int64], saved: String) -> String {
        var ids = saved == iconOnly ? [] : displayed
        ids.removeAll { $0 == id }
        if on { ids.append(id) }
        return ids.isEmpty ? iconOnly : ids.prefix(limit).map(String.init).joined(separator: ",")
    }

    /// Réglage qui échange les deux lignes, nil s'il n'y en a pas deux. Depuis l'automatique, le choix devient
    /// explicite : les deux mêmes profils, dans l'autre ordre.
    public static func swapped(displayed: [Int64]) -> String? {
        guard displayed.count == 2 else { return nil }
        return displayed.reversed().map(String.init).joined(separator: ",")
    }
}
