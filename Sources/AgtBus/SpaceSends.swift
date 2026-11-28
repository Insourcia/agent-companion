import AgtCore
import Foundation

/// Sends of a space team (sessions, files) in the `envois` Object Store: encrypted for the recipient's Macs
/// and the sender's (`SpaceChannel.sealSend`), under a random opaque name. The server
/// deletes them after 7 days; a send to one person is deleted as soon as they have received it.
public struct SpaceSends: Sendable {
    public let channel: SpaceChannel
    public let objects: NatsObjects
    /// Beyond this, the send is refused: the space is not a backup transfer service.
    public static let maxBytes = 200 << 20

    public init(nats: String, conn: NatsConn, channel: SpaceChannel) {
        self.channel = channel
        objects = NatsObjects(nats: nats, conn: conn, bucket: SpaceChannel.sendsBucket, what: "transfers")
    }

    /// Encrypts and stores the send; returns its identifier and its encrypted size.
    public func put(_ content: SendContent) throws -> (id: String, size: Int) {
        let packed = try content.packed()
        guard packed.count <= Self.maxBytes else {
            throw AgtError.refused(L(format: "transfer of %lld MB once compressed, the maximum is %lld MB", packed.count >> 20, Self.maxBytes >> 20))
        }
        let sealed: Data
        do { sealed = try channel.sealSend(packed, to: content.to) } catch { throw AgtError.refused("\(error)") }
        let id = SendPointer.newID()
        try objects.put(id, sealed)
        return (id, sealed.count)
    }

    public struct Received: Sendable {
        public let content: SendContent
        public let author: String
    }

    /// Send opened and verified; nil if it is no longer there (already received, or expired).
    public func fetch(_ id: String) throws -> Received? {
        guard SpaceKV.isOpaque(id) else { throw AgtError.invalid(L(format: "invalid transfer identifier: %@", id)) }
        guard let raw = try objects.get(id) else { return nil }
        let opened: SpaceChannel.OpenedSend
        do { opened = try channel.openSend(raw) } catch { throw AgtError.refused(L(format: "unreadable transfer: %@", "\(error)")) }
        return Received(content: try SendContent.unpacked(opened.data), author: opened.author)
    }

    public func delete(_ id: String) throws {
        guard SpaceKV.isOpaque(id) else { return }
        try objects.delete(id)
    }

    /// Text of the message announcing the send (the `envoi:<id>` pointer at the end of the line).
    public static func announcement(_ c: SendContent, id: String, size: Int) -> String {
        let mb = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
        var head: String
        switch c.kind {
        case .session:
            let branch = c.session?.git?.branch.map { L(format: ", branch %@", $0) } ?? ""
            head = L(format: "session “%@” to resume (%@%@)", c.name, mb, branch)
        case .file:
            head = L(format: "file “%@” dropped (%@)", c.name, mb)
        }
        if let n = c.note?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty { head = L(format: "%@: %@", head, n) }
        let pointer = SendPointer.format(id)
        let max = 4000 - pointer.count - 3
        if head.count > max { head = String(head.prefix(max - 1)) + "…" }
        return "\(head) · \(pointer)"
    }
}
