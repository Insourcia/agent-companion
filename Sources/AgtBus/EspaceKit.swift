import AgtCore
import Foundation

/// Proposition de kit par un membre : le kit entier qu'il voudrait voir publié, à partir de la version `base`.
public struct KitProposal: Codable, Equatable, Sendable {
    public var id: String
    /// Nom court de l'auteur, vérifié contre la signature à la lecture.
    public var by: String
    public var at: Int64
    public var note: String?
    public var base: Int
    public var bundle: KitBundle

    public init(id: String, by: String, at: Int64, note: String?, base: Int, bundle: KitBundle) {
        self.id = id; self.by = by; self.at = at; self.note = note; self.base = base; self.bundle = bundle
    }
}

/// Objets `kit` d'une équipe de l'espace, lus et écrits par le client `nats` dans le compte NATS de l'équipe.
/// Le serveur n'y voit que des noms opaques et du chiffré (`EspaceChannel`, usage `kit`) :
/// - `kit` : le kit publié, signé par un appareil d'admin (un kit signé par un autre membre est ignoré) ;
/// - `proposition.<id>` : une proposition, signée par son auteur.
///
/// Comme les cartes, un objet garde son nom opaque d'une rotation à l'autre ; son contenu est scellé sous la clé
/// de l'époque de sa publication, que tout membre actuel détient (chaque clé déroule la chaîne des précédentes).
public struct EspaceKit: Sendable {
    public let nats: String
    public let conn: NatsConn
    public let channel: EspaceChannel
    public static let bucket = EspaceChannel.kitBucket
    static let kitKey = "kit"
    static let proposalPrefix = "proposition."

    public init(nats: String, conn: NatsConn, channel: EspaceChannel) { self.nats = nats; self.conn = conn; self.channel = channel }

    var objects: NatsObjects { NatsObjects(nats: nats, conn: conn, bucket: Self.bucket, what: "objets du kit") }

    // MARK: Objets bruts

    func names() throws -> [String] { try objects.names() }
    func get(_ name: String) throws -> Data? { try objects.get(name) }
    func put(_ name: String, _ data: Data) throws { try objects.put(name, data) }
    func delete(_ name: String) throws { try objects.delete(name) }

    func open(_ data: Data, stored: String) -> EspaceChannel.OpenedValue? {
        do { return try channel.openValue(data, stored: stored, usage: EspaceChannel.kitUsage) } catch {
            AgtLog.shared.info("espace \(channel.team) : objet du kit \(stored.prefix(8))… ignoré : \(error)")
            return nil
        }
    }

    // MARK: Kit publié

    /// Le kit publié, s'il y en a un que ce Mac sait ouvrir et qu'un admin a signé.
    public func current() throws -> KitBundle? {
        let name = try channel.opaqueKey(Self.kitKey)
        guard let raw = try get(name), let o = open(raw, stored: name), o.key == Self.kitKey else { return nil }
        guard try channel.isAdmin(device: o.authorDevice) else {
            AgtLog.shared.info("espace \(channel.team) : kit signé par \(o.author), qui n'est pas admin : ignoré")
            return nil
        }
        guard let b = try? JSONDecoder().decode(KitBundle.self, from: o.value), (try? KitFolder.validate(b)) != nil else {
            AgtLog.shared.info("espace \(channel.team) : kit illisible ou dans un format inconnu (version plus récente de l'app ?)")
            return nil
        }
        return b
    }

    /// Publie un kit (admin seulement) : numéro suivant celui en place.
    @discardableResult
    public func publish(_ bundle: KitBundle, now: Int64 = nowMs()) throws -> KitBundle {
        guard try channel.isAdmin() else { throw AgtError.refused("seuls les admins de l'équipe publient le kit : faire une proposition") }
        try KitFolder.validate(bundle)
        var b = bundle
        b.version = (try current()?.version ?? 0) + 1
        b.publishedAt = now
        b.publishedBy = try channel.myHandle()
        let e = try channel.sealEntry(try JSONEncoder().encode(b), key: Self.kitKey, usage: EspaceChannel.kitUsage)
        try put(e.name, e.value)
        AgtLog.shared.info("espace \(channel.team) : kit \(b.version) publié (\(b.plugins.count) plugin(s), \(b.skillNames.count) skill(s))")
        return b
    }

    // MARK: Propositions

    /// Propositions en attente, de la plus ancienne à la plus récente.
    public func proposals() throws -> [KitProposal] {
        let kitName = try channel.opaqueKey(Self.kitKey)
        var out: [KitProposal] = []
        for n in try names() where n != kitName {
            guard let raw = try get(n), let o = open(raw, stored: n), o.key.hasPrefix(Self.proposalPrefix) else { continue }
            guard let p = try? JSONDecoder().decode(KitProposal.self, from: o.value), o.key == Self.proposalPrefix + p.id, p.by == o.author else {
                AgtLog.shared.info("espace \(channel.team) : proposition de kit illisible ou d'un autre auteur : ignorée")
                continue
            }
            out.append(p)
        }
        return out.sorted { $0.at < $1.at }
    }

    /// Dépose une proposition : le kit entier voulu, à partir de la version publiée.
    @discardableResult
    public func propose(_ bundle: KitBundle, note: String?, now: Int64 = nowMs()) throws -> KitProposal {
        try KitFolder.validate(bundle)
        var b = bundle
        b.version = 0; b.publishedAt = 0; b.publishedBy = ""
        let id = String(UUID().uuidString.lowercased().prefix(8))
        let p = KitProposal(id: id, by: try channel.myHandle(), at: now, note: note, base: try current()?.version ?? 0, bundle: b)
        let e = try channel.sealEntry(try JSONEncoder().encode(p), key: Self.proposalPrefix + id, usage: EspaceChannel.kitUsage)
        try put(e.name, e.value)
        return p
    }

    /// Retire une proposition : son auteur, ou un admin (après l'avoir acceptée ou refusée).
    public func removeProposal(_ id: String) throws {
        let key = Self.proposalPrefix + id
        let name = try channel.opaqueKey(key)
        guard let raw = try get(name), let o = open(raw, stored: name), o.key == key else { throw AgtError.notFound("proposition \(id) introuvable") }
        let admin = try channel.isAdmin()
        guard try o.author == channel.myHandle() || admin else { throw AgtError.refused("seul son auteur ou un admin retire une proposition") }
        try delete(name)
    }

    /// Accepte une proposition (admin) : elle devient le kit publié, puis disparaît.
    @discardableResult
    public func accept(_ id: String, now: Int64 = nowMs()) throws -> KitBundle {
        guard let p = try proposals().first(where: { $0.id == id }) else { throw AgtError.notFound("proposition \(id) introuvable") }
        var b = p.bundle
        if b.note == nil { b.note = p.note }
        let published = try publish(b, now: now)
        try removeProposal(id)
        return published
    }
}
