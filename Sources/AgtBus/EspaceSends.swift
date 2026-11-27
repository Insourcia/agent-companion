import AgtCore
import Foundation

/// Envois d'une équipe de l'espace (sessions, fichiers) dans l'Object Store `envois` : chiffrés pour les Mac du
/// destinataire et ceux de l'expéditeur (`EspaceChannel.sealSend`), sous un nom opaque tiré au hasard. Le serveur
/// les efface au bout de 7 jours ; un envoi à une personne l'est dès qu'elle l'a reçu.
public struct EspaceSends: Sendable {
    public let channel: EspaceChannel
    public let objects: NatsObjects
    /// Au-delà, l'envoi est refusé : l'espace n'est pas un service de transfert de sauvegardes.
    public static let maxBytes = 200 << 20

    public init(nats: String, conn: NatsConn, channel: EspaceChannel) {
        self.channel = channel
        objects = NatsObjects(nats: nats, conn: conn, bucket: EspaceChannel.sendsBucket, what: "envois")
    }

    /// Chiffre et range l'envoi ; rend son identifiant et sa taille chiffrée.
    public func put(_ content: EnvoiContent) throws -> (id: String, size: Int) {
        let packed = try content.packed()
        guard packed.count <= Self.maxBytes else {
            throw AgtError.refused("envoi de \(packed.count >> 20) Mo une fois compressé, pour un maximum de \(Self.maxBytes >> 20) Mo")
        }
        let sealed: Data
        do { sealed = try channel.sealSend(packed, to: content.to) } catch { throw AgtError.refused("\(error)") }
        let id = EnvoiPointer.newID()
        try objects.put(id, sealed)
        return (id, sealed.count)
    }

    public struct Received: Sendable {
        public let content: EnvoiContent
        public let author: String
    }

    /// Envoi ouvert et vérifié ; nil s'il n'est plus là (déjà reçu, ou expiré).
    public func fetch(_ id: String) throws -> Received? {
        guard EspaceKV.isOpaque(id) else { throw AgtError.invalid("identifiant d'envoi invalide : \(id)") }
        guard let raw = try objects.get(id) else { return nil }
        let opened: EspaceChannel.OpenedSend
        do { opened = try channel.openSend(raw) } catch { throw AgtError.refused("envoi illisible : \(error)") }
        return Received(content: try EnvoiContent.unpacked(opened.data), author: opened.author)
    }

    public func delete(_ id: String) throws {
        guard EspaceKV.isOpaque(id) else { return }
        try objects.delete(id)
    }

    /// Texte du message qui annonce l'envoi (le pointeur `envoi:<id>` en fin de ligne).
    public static func announcement(_ c: EnvoiContent, id: String, size: Int) -> String {
        let mb = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
        var head: String
        switch c.kind {
        case .session:
            let branch = c.session?.git?.branch.map { ", branche \($0)" } ?? ""
            head = "session « \(c.name) » à reprendre (\(mb)\(branch))"
        case .fichier:
            head = "fichier « \(c.name) » déposé (\(mb))"
        }
        if let n = c.note?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty { head += " : \(n)" }
        let pointer = EnvoiPointer.format(id)
        let max = 4000 - pointer.count - 3
        if head.count > max { head = String(head.prefix(max - 1)) + "…" }
        return "\(head) · \(pointer)"
    }
}
