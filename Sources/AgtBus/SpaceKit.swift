import AgtCore
import Foundation

/// Kit proposal from a member: the whole kit they would like published, based on version `base`.
public struct KitProposal: Codable, Equatable, Sendable {
    public var id: String
    /// Author's short name, checked against the signature when read.
    public var by: String
    public var at: Int64
    public var note: String?
    public var base: Int
    public var bundle: KitBundle

    public init(id: String, by: String, at: Int64, note: String?, base: Int, bundle: KitBundle) {
        self.id = id; self.by = by; self.at = at; self.note = note; self.base = base; self.bundle = bundle
    }
}

/// `kit` objects of a space team, read and written by the `nats` client in the team's NATS account.
/// The server only sees opaque names and ciphertext there (`SpaceChannel`, `kit` usage):
/// - `kit`: the published kit, signed by an admin device (a kit signed by another member is ignored);
/// - `proposition.<id>`: a proposal, signed by its author.
///
/// Like cards, an object keeps its opaque name across rotations; its content is sealed under the key
/// of the epoch it was published in, which every current member holds (each key unrolls the chain of previous ones).
public struct SpaceKit: Sendable {
    public let nats: String
    public let conn: NatsConn
    public let channel: SpaceChannel
    public static let bucket = SpaceChannel.kitBucket
    static let kitKey = "kit"
    static let proposalPrefix = "proposition."

    public init(nats: String, conn: NatsConn, channel: SpaceChannel) { self.nats = nats; self.conn = conn; self.channel = channel }

    var objects: NatsObjects { NatsObjects(nats: nats, conn: conn, bucket: Self.bucket, what: "kit objects") }

    // MARK: Objets bruts

    func names() throws -> [String] { try objects.names() }
    func get(_ name: String) throws -> Data? { try objects.get(name) }
    func put(_ name: String, _ data: Data) throws { try objects.put(name, data) }
    func delete(_ name: String) throws { try objects.delete(name) }

    func open(_ data: Data, stored: String) -> SpaceChannel.OpenedValue? {
        do { return try channel.openValue(data, stored: stored, usage: SpaceChannel.kitUsage) } catch {
            AgtLog.shared.info("espace \(channel.team) : objet du kit \(stored.prefix(8))… ignoré : \(error)")
            return nil
        }
    }

    // MARK: Published kit

    /// The published kit, if there is one this Mac can open and an admin signed.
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

    /// Publishes a kit (admin only): number following the current one.
    @discardableResult
    public func publish(_ bundle: KitBundle, now: Int64 = nowMs()) throws -> KitBundle {
        guard try channel.isAdmin() else { throw AgtError.refused(L("only team admins publish the kit: make a proposal instead")) }
        try KitFolder.validate(bundle)
        var b = bundle
        b.version = (try current()?.version ?? 0) + 1
        b.publishedAt = now
        b.publishedBy = try channel.myHandle()
        let e = try channel.sealEntry(try JSONEncoder().encode(b), key: Self.kitKey, usage: SpaceChannel.kitUsage)
        try put(e.name, e.value)
        AgtLog.shared.info("espace \(channel.team) : kit \(b.version) publié (\(b.plugins.count) plugin(s), \(b.skillNames.count) skill(s))")
        return b
    }

    // MARK: Propositions

    /// Pending proposals, oldest to newest.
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

    /// Submits a proposal: the whole desired kit, based on the published version.
    @discardableResult
    public func propose(_ bundle: KitBundle, note: String?, now: Int64 = nowMs()) throws -> KitProposal {
        try KitFolder.validate(bundle)
        var b = bundle
        b.version = 0; b.publishedAt = 0; b.publishedBy = ""
        let id = String(UUID().uuidString.lowercased().prefix(8))
        let p = KitProposal(id: id, by: try channel.myHandle(), at: now, note: note, base: try current()?.version ?? 0, bundle: b)
        let e = try channel.sealEntry(try JSONEncoder().encode(p), key: Self.proposalPrefix + id, usage: SpaceChannel.kitUsage)
        try put(e.name, e.value)
        return p
    }

    /// Withdraws a proposal: its author, or an admin (after accepting or rejecting it).
    public func removeProposal(_ id: String) throws {
        let key = Self.proposalPrefix + id
        let name = try channel.opaqueKey(key)
        guard let raw = try get(name), let o = open(raw, stored: name), o.key == key else { throw AgtError.notFound(L(format: "proposal %@ not found", id)) }
        let admin = try channel.isAdmin()
        guard try o.author == channel.myHandle() || admin else { throw AgtError.refused(L("only its author or an admin can withdraw a proposal")) }
        try delete(name)
    }

    /// Accepts a proposal (admin): it becomes the published kit, then disappears.
    @discardableResult
    public func accept(_ id: String, now: Int64 = nowMs()) throws -> KitBundle {
        guard let p = try proposals().first(where: { $0.id == id }) else { throw AgtError.notFound(L(format: "proposal %@ not found", id)) }
        var b = p.bundle
        if b.note == nil { b.note = p.note }
        let published = try publish(b, now: now)
        try removeProposal(id)
        return published
    }
}
