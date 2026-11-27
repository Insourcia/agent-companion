import Foundation

/// Nom des fils du bus qui ne sont pas ceux d'une session du correspondant. Dans AgtCore parce que le démon les
/// crée et que l'app les nomme à l'écran.
public enum BusThreads {
    /// Fil d'une session de ce poste qui écrit à un correspondant dont elle ne tient aucun fil : sa propre
    /// étiquette suivie du nom du correspondant, en lettres et chiffres (un nom de fil est aussi un nom de fichier
    /// pour les scripts). L'étiquette seule est déjà le fil de ses diffusions à tous.
    public static func own(tag: String, remote: String) -> String {
        let name = String(String.UnicodeScalarView(remote.unicodeScalars.filter { $0.isASCII && CharacterSet.alphanumerics.contains($0) }))
        return tag + (name.isEmpty ? "x" : name)
    }

    /// Étiquette de la session de ce poste qui a ouvert `thread`, si c'est un fil à elle (`own`) et non celui d'une
    /// session du correspondant.
    public static func ownTag(_ thread: String, remote: String) -> String? {
        let tag = String(thread.prefix(8))
        return thread.count > 8 && thread == own(tag: tag, remote: remote) ? tag : nil
    }
}
