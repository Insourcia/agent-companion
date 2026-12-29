import AgtCore
import Foundation

/// `cartes` bucket of a space team, read and written by the `nats` client in the team's NATS account.
/// The server only sees opaque names and sealed values there (`SpaceChannel`); the team service only sees
/// logical keys and plaintext, as in a team bus's bucket.
///
/// A value is only returned if its author was allowed to write it: their cards, their presence and their access
/// probe (`TeamKeys.isOwn`), or the `_espace` description signed by an admin device. It says which repositories
/// each Mac on the team follows: written by a plain member, it would make the others publish cards for repositories
/// that member chose. Admins write and maintain it, everyone else reads it.
public struct SpaceKV: TeamCardStore {
    public let inner: TeamKV
    public let channel: SpaceChannel
    public var bucket: String { inner.bucket }

    public init(nats: String, conn: NatsConn, channel: SpaceChannel) {
        inner = TeamKV(nats: nats, conn: conn, bucket: SpaceChannel.cardsBucket)
        self.channel = channel
    }

    /// Does the bucket exist, and is the team registry readable from this Mac (otherwise nothing can be read there)?
    public func bucketState() -> (exists: Bool, error: String?) {
        let s = inner.bucketState()
        guard s.exists else { return (false, s.error ?? L(format: "bucket %@ missing: the space server creates it with the team", bucket)) }
        do { _ = try channel.snapshot() } catch { return (false, L(format: "team registry: %@", "\(error)")) }
        return s
    }

    public func createBucket(ttl: String) throws {
        throw AgtError.refused(L("the cards bucket of a space team is created by the server, along with the team"))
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
            throw AgtError.refused(L("only a team admin describes the space and chooses the tracked repositories"))
        }
    }

    public func create(_ key: String, _ value: Data) throws {
        try checkMayWrite(key)
        let e = try channel.sealEntry(value, key: key)
        do { try inner.create(e.name, e.value) } catch TeamKVError.conflict {
            // A value nobody reads (written without the right to, or unreadable) does not occupy the key: it
            // gets replaced. Otherwise a member could block the description by writing anything in its place.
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

    /// Opaque name: 16 bytes of HMAC in hexadecimal. Any other key in the bucket is ignored.
    static func isOpaque(_ k: String) -> Bool { k.count == 32 && k.allSatisfy(\.isHexDigit) }

    /// Opens a value stored under the opaque name `stored`; nil (and a log line) if it is unreadable,
    /// moved from another key, or written by someone who did not have the right to.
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
