import AgtCore
import Foundation

/// Seau `cartes` d'une équipe de l'espace, lu et écrit par le client `nats` dans le compte NATS de l'équipe.
/// Le serveur n'y voit que des noms opaques et des valeurs scellées (`EspaceChannel`) ; le service d'équipe n'y voit
/// que des clés logiques et du clair, comme dans le seau d'un bus d'équipe.
///
/// Une valeur n'est rendue que si son auteur avait le droit de l'écrire : ses cartes, sa présence et son essai
/// d'accès (`TeamKeys.isOwn`), ou la description `_espace` signée par un appareil d'admin. Elle dit quels dépôts
/// chaque Mac de l'équipe suit : écrite par un simple membre, elle ferait publier aux autres les cartes de dépôts
/// qu'il a choisis. Les admins l'écrivent et l'entretiennent, les autres la lisent.
public struct EspaceKV: TeamCardStore {
    public let inner: TeamKV
    public let channel: EspaceChannel
    public var bucket: String { inner.bucket }

    public init(nats: String, conn: NatsConn, channel: EspaceChannel) {
        inner = TeamKV(nats: nats, conn: conn, bucket: EspaceChannel.cardsBucket)
        self.channel = channel
    }

    /// Le seau existe-t-il, et le registre de l'équipe est-il lisible depuis ce Mac (sinon rien ne s'y lit) ?
    public func bucketState() -> (exists: Bool, error: String?) {
        let s = inner.bucketState()
        guard s.exists else { return (false, s.error ?? "seau \(bucket) absent : le serveur de l'espace le crée avec l'équipe") }
        do { _ = try channel.snapshot() } catch { return (false, "registre de l'équipe : \(error)") }
        return s
    }

    public func createBucket(ttl: String) throws {
        throw AgtError.refused("le seau des cartes d'une équipe de l'espace est créé par le serveur, avec l'équipe")
    }

    func name(_ key: String) throws -> String { try channel.opaqueKey(key) }

    public func put(_ key: String, _ value: Data) throws {
        let e = try channel.sealEntry(value, key: key)
        try inner.put(e.name, e.value)
    }
    public func delete(_ key: String) throws { try inner.delete(name(key)) }
    public func purge(_ key: String) throws { try inner.purge(name(key)) }
    public func info() throws -> (ttlHours: Double?, history: Int?) { try inner.info() }

    public func get(_ key: String) throws -> String? {
        let n = try name(key)
        return try inner.get(n).flatMap { open($0, stored: n)?.value }
    }

    public func all() throws -> [(key: String, value: String)] {
        try inner.keys().filter(Self.isOpaque).compactMap { n in try inner.get(n).flatMap { open($0, stored: n) } }
    }

    public func entry(_ key: String) throws -> TeamKVEntry? {
        let n = try name(key)
        guard let e = try inner.entry(n), let o = open(String(decoding: e.value, as: UTF8.self), stored: n) else { return nil }
        return TeamKVEntry(key: key, value: Data(o.value.utf8), revision: e.revision, writtenAt: e.writtenAt)
    }

    public var spaceSignedByAdmin: Bool { true }
    public var writesSpace: Bool { (try? channel.isAdmin()) ?? false }

    func checkMayWrite(_ key: String) throws {
        guard key != TeamKeys.space || writesSpace else {
            throw AgtError.refused("seul un admin de l'équipe décrit l'espace et choisit les dépôts suivis")
        }
    }

    public func create(_ key: String, _ value: Data) throws {
        try checkMayWrite(key)
        let e = try channel.sealEntry(value, key: key)
        do { try inner.create(e.name, e.value) } catch TeamKVError.conflict {
            // Une valeur que personne ne lit (écrite sans en avoir le droit, ou illisible) n'occupe pas la clé : elle
            // est remplacée. Sinon un membre bloquerait la description en écrivant n'importe quoi à sa place.
            guard let raw = try inner.entry(e.name), open(String(decoding: raw.value, as: UTF8.self), stored: e.name) == nil else {
                throw TeamKVError.conflict(key)
            }
            do { try inner.update(e.name, e.value, revision: raw.revision) } catch TeamKVError.conflict { throw TeamKVError.conflict(key) }
        }
    }

    public func update(_ key: String, _ value: Data, revision: UInt64) throws {
        try checkMayWrite(key)
        let e = try channel.sealEntry(value, key: key)
        do { try inner.update(e.name, e.value, revision: revision) } catch TeamKVError.conflict { throw TeamKVError.conflict(key) }
    }

    /// Nom opaque : 16 octets d'HMAC en hexadécimal. Toute autre clé du seau est ignorée.
    static func isOpaque(_ k: String) -> Bool { k.count == 32 && k.allSatisfy(\.isHexDigit) }

    /// Ouvre une valeur rangée sous le nom opaque `stored` ; nil (et une ligne au journal) si elle est illisible,
    /// déplacée d'une autre clé, ou écrite par quelqu'un qui n'en avait pas le droit.
    func open(_ raw: String, stored: String) -> (key: String, value: String)? {
        do {
            let o = try channel.openValue(Data(raw.utf8), stored: stored)
            if o.key == TeamKeys.space {
                guard try channel.isAdmin(device: o.authorDevice) else {
                    AgtLog.shared.info("espace \(channel.team) : description de l'espace écrite par \(o.author), qui n'est pas admin : ignorée")
                    return nil
                }
            } else if !TeamKeys.isOwn(o.key, identity: o.author) {
                AgtLog.shared.info("espace \(channel.team) : \(o.key) écrit par \(o.author), qui n'en est pas propriétaire : ignoré")
                return nil
            }
            return (o.key, String(decoding: o.value, as: UTF8.self))
        } catch {
            AgtLog.shared.info("espace \(channel.team) : entrée \(stored.prefix(8))… ignorée : \(error)")
            return nil
        }
    }
}
