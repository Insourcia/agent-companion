import CryptoKit
import Foundation

// Channel of a space team for "same subject" cards and messages (ticket « App : cartes et messages
// par l'espace »). The server only sees opaque names and ciphertext:
// - an entry of the `cartes` bucket has `TeamSealed.opaqueName(clé logique)` as its key and a `TeamSealed`
//   (`kv` usage) as its value, which contains the logical key, so the server cannot move a value from one key
//   to another;
// - a message to the whole team is a `TeamSealed` (`messages` usage) on `msg.equipe`; a message to one person
//   is a `DirectSealed` on `msg.direct`, enveloped for their Macs and for the sender's (who reads it back).
//
// In both cases, the content says who sends it (short name in the bus envelope, owner of a card
// key) and the channel checks it against the account of the device that signed.

/// Members' short names on a space team's bus (`victor`), derived from their address. The addresses
/// are the registry's (`TeamState.emails`), signed in each account's entry: the server cannot
/// swap two names to divert a send.
public enum SpaceHandles {
    /// Local part of the address, in KV key characters (`prenom.nom@…` → `prenom-nom`).
    public static func base(_ email: String) -> String {
        let local = email.split(separator: "@", maxSplits: 1).first.map(String.init) ?? email
        return TeamCard.keyPart(local.replacingOccurrences(of: ".", with: "-"))
    }

    /// Whole address, when two members share the same local part (`nina-exemple-fr`).
    public static func full(_ email: String) -> String {
        TeamCard.keyPart(email.replacingOccurrences(of: "@", with: "-").replacingOccurrences(of: ".", with: "-"))
    }

    /// Account → short name, unique within the team. The same computation on every Mac gives the same names; `all`
    /// (broadcast) is never a member's name.
    public static func assign(_ members: [(account: String, email: String)]) -> [String: String] {
        var count: [String: Int] = [:]
        for m in members { count[base(m.email), default: 0] += 1 }
        var out: [String: String] = [:]
        var taken: Set<String> = []
        for m in members.sorted(by: { $0.account < $1.account }) {
            let b = base(m.email)
            var h = count[b] == 1 && b != "all" ? b : full(m.email)
            if taken.contains(h) || h == "all" { h = TeamCard.keyPart("\(h)-\(m.account)") }
            taken.insert(h)
            out[m.account] = h
        }
        return out
    }
}

/// Guard against replay of a team's messages. Each message signs an identifier and its time; the stream
/// timestamps what it receives and numbers it. A message passes if it is new, dated at the time the stream received it,
/// and if the stream has not gone backwards. Republished later by a member or by the server, it is refused: within the window
/// its identifier is known under another number, beyond it its time no longer matches, and a stream backdated to
/// make it match goes backwards. That is also what bounds how far a removed device can backdate: no further than the
/// window before the last message received.
public struct SpaceReplayGuard: Codable, Equatable, Sendable {
    /// Tolerated skew between the author's clock and the stream server's.
    public static let windowMs: Int64 = 10 * 60_000

    public struct Seen: Codable, Equatable, Sendable {
        /// Stream time and number under which the message was received.
        public var at: Int64
        public var seq: Int64
    }

    /// Identifier → receipt, for messages still within the window.
    public private(set) var seen: [String: Seen] = [:]
    /// Most recent stream time accepted.
    public private(set) var streamAt: Int64 = 0

    public init() {}

    /// nil if the message is accepted (and remembered); otherwise the reason for refusal. The same stream number read again
    /// (reader restarted) is not a replay.
    public mutating func refusal(id: String, sentAt t: Int64, streamAt ts: Int64, seq: Int64) -> String? {
        if let known = seen[id] { return known.seq == seq ? nil : L(format: "already received as number %lld", known.seq) }
        if ts < streamAt - Self.windowMs { return L("the stream dates it before messages already received") }
        if abs(t - ts) > Self.windowMs { return L("signed at a different time from when the stream received it") }
        seen[id] = Seen(at: ts, seq: seq)
        streamAt = max(streamAt, ts)
        // An identifier that left the window would no longer pass the time check: no need to keep it.
        seen = seen.filter { $0.value.at >= streamAt - 2 * Self.windowMs }
        return nil
    }
}

/// Verified registry, epoch keys and member names of a team, cached for the daemon.
public final class SpaceChannel: @unchecked Sendable {
    public struct Snapshot: Sendable {
        public let state: TeamState
        public let keyring: TeamKeyring
        /// Account → short name on the bus.
        public let handles: [String: String]
        public let loadedAt: Int64

        public func handle(of account: String) -> String? { handles[account] }
        public func account(of handle: String) -> String? { handles.first { $0.value == handle }?.key }
    }

    /// Registry re-read at most every 10 minutes, or as soon as a content cites an unknown epoch or
    /// device. After a failure, no new attempt for 30 s. A forced re-read waits up to 2 s since
    /// the previous one if needed: forged content slows reading down without hammering the server, and legitimate content
    /// from a brand-new epoch is never lost.
    public static let maxAgeMs: Int64 = 10 * 60_000
    public static let retryMs: Int64 = 30_000
    public static let forceGapMs: Int64 = 2_000

    public static let kvUsage = "kv"
    public static let messageUsage = "messages"
    public static let teamSubject = "msg.equipe"
    public static let directSubject = "msg.direct"
    /// Card bucket, created by the server for each team.
    public static let cardsBucket = "cartes"
    /// Team kit objects (published kit, proposals): same sealing as the cards, `kit` usage.
    public static let kitUsage = "kit"
    public static let kitBucket = "kit"

    public let team: String
    public let account: String
    public let device: String
    let keys: DeviceKeys
    let load: @Sendable () throws -> (TeamState, TeamKeyring, [String: String])
    private let lock = NSLock()
    private var cached: Snapshot?
    private var lastLoad: Int64 = 0
    private var lastError: String?
    private var mustReload = false

    /// `load` returns the verified registry, the epoch keys this Mac can read and the members' short names.
    public init(team: String, account: String, device: String, keys: DeviceKeys,
                load: @escaping @Sendable () throws -> (TeamState, TeamKeyring, [String: String])) {
        self.team = team; self.account = account; self.device = device; self.keys = keys; self.load = load
    }

    /// Channel read from the space's account server.
    public convenience init(client: SpaceTeamClient, team: String) {
        nonisolated(unsafe) let c = client
        self.init(team: team, account: client.accountID, device: client.deviceID, keys: client.keys) {
            let state = try c.verifiedState(team)
            return (state, try c.keyring(team, state: state), state.handles)
        }
    }

    /// Last re-read failure, if it was not followed by a successful re-read.
    public var error: String? { lock.withLock { lastError } }

    /// Short name of this Mac according to the cached state, without calling the server.
    public var cachedHandle: String? { lock.withLock { cached?.handle(of: account) } }

    /// The registry changed from this Mac (approval, removal, role): re-read on next use, without waiting.
    public func invalidate() { lock.withLock { mustReload = true; lastLoad = 0 } }

    /// Cached state, re-read if it has aged or if `force`. A re-read failure keeps the previous state: the account
    /// server can be unreachable for a while without cutting off cards or messages.
    public func snapshot(force: Bool = false, now: Int64 = nowMs()) throws -> Snapshot {
        try lock.withLock {
            if let c = cached, !force, !mustReload, now - c.loadedAt < Self.maxAgeMs { return c }
            if force, cached != nil, lastError == nil, now - lastLoad < Self.forceGapMs {
                Thread.sleep(forTimeInterval: Double(Self.forceGapMs - (now - lastLoad)) / 1000)
            } else if now - lastLoad < Self.retryMs, !(force && lastError == nil) {
                if let c = cached { return c }
                if let e = lastError { throw SpaceError.transport(e) }
            }
            lastLoad = nowMs()
            do {
                let (state, keyring, handles) = try load()
                let s = Snapshot(state: state, keyring: keyring, handles: handles, loadedAt: lastLoad)
                cached = s
                lastError = nil
                mustReload = false
                return s
            } catch {
                lastError = "\(error)"
                if let c = cached { return c }
                throw error
            }
        }
    }

    /// Short name of this Mac in the team.
    public func myHandle() throws -> String {
        guard let h = try snapshot().handle(of: account) else { throw SpaceCryptoError.registry(L("this account is not a member of the team")) }
        return h
    }

    /// Opens with the cached state, and once more after a forced re-read if the author or the epoch are
    /// unknown to the cache (member just arrived, rotation since the last read).
    func withSnapshot<T>(epoch: Int, author: String, _ body: (Snapshot) throws -> T) throws -> T {
        var s = try snapshot()
        if epoch > s.state.epoch || s.state.sender(author, epoch: epoch) == nil {
            s = try snapshot(force: true)
        }
        return try body(s)
    }

    func authorAccount(_ s: Snapshot, device: String, epoch: Int) throws -> String {
        guard let d = s.state.sender(device, epoch: epoch) else { throw SpaceCryptoError.crypto(L(format: "author missing from the registry at epoch %lld", epoch)) }
        return d.account
    }

    // MARK: Card bucket

    struct KVPlain: Codable { var k: String; var v: String }

    /// Opaque name of a logical key, under the first epoch's key: stable across rotations, so that
    /// a member leaving does not make the whole bucket republish. A member who arrived after a rotation holds it
    /// too (each key unrolls the chain of previous ones). A former member could compute these names, but the
    /// server no longer lets them into the team's NATS account.
    public func opaqueKey(_ key: String) throws -> String {
        let s = try snapshot()
        guard let first = s.keyring.epochs.first else { throw SpaceCryptoError.unknownEpoch(1) }
        return TeamSealed.opaqueName(key, key: try s.keyring.key(first), team: team)
    }

    /// Sealed entry for key `key`: opaque name and value (JSON text, as `nats kv put` expects it), sealed
    /// under the most recent epoch's key. `usage` separates cards (`kv`) from kit objects (`kit`).
    public func sealEntry(_ value: Data, key: String, usage: String = kvUsage) throws -> (name: String, value: Data) {
        let s = try snapshot()
        guard let k = s.keyring.latest else { throw SpaceCryptoError.unknownEpoch(s.state.epoch) }
        let plain = try JSONEncoder().encode(KVPlain(k: key, v: String(decoding: value, as: UTF8.self)))
        let box = try TeamSealed.seal(plain, usage: usage, key: k, team: team, author: device, keys: keys)
        return (try opaqueKey(key), try JSONEncoder().encode(box))
    }

    /// Opened value: logical key, content, short name, account and device of the author.
    public struct OpenedValue: Sendable {
        public let key: String
        public let value: Data
        public let author: String
        public let authorAccount: String
        public let authorDevice: String
    }

    /// Opens a value stored under the opaque name `stored`. Refuses a moved value (logical key whose opaque
    /// name is not `stored`) or one of another usage.
    public func openValue(_ sealed: Data, stored: String, usage: String = kvUsage) throws -> OpenedValue {
        let box = try decode(TeamSealed.self, sealed)
        return try withSnapshot(epoch: box.ep, author: box.dev) { s in
            let plain = try decode(KVPlain.self, try box.open(usage: usage, state: s.state, keyring: s.keyring))
            guard try opaqueKey(plain.k) == stored else { throw SpaceCryptoError.crypto(L("value moved from another key")) }
            let acc = try authorAccount(s, device: box.dev, epoch: box.ep)
            guard let h = s.handle(of: acc) else { throw SpaceCryptoError.registry(L("author no longer a member")) }
            return OpenedValue(key: plain.k, value: Data(plain.v.utf8), author: h, authorAccount: acc, authorDevice: box.dev)
        }
    }

    /// Is the device currently a team admin's? (This Mac by default.)
    public func isAdmin(device id: String? = nil) throws -> Bool { try snapshot().state.isAdmin(device: id ?? device) }

    // MARK: Messages

    /// Member name for `to`: the exact name, or the only other member whose name starts with it, case aside
    /// (2026-11-29 to 12-12: sessions sent to "victor" six times, refused, while the member is "victor_jumbou").
    /// `to` unchanged when nothing or several names match: the send then refuses it with the list of members.
    public func member(_ to: String) -> String {
        guard to != "all", let s = try? snapshot(), s.account(of: to) == nil else { return to }
        let own = s.handle(of: account), prefix = to.lowercased()
        let found = s.handles.values.filter { $0 != own && $0.lowercased().hasPrefix(prefix) }
        return found.count == 1 ? found[0] : to
    }

    /// Recipient Macs of a content for `to` (short name): theirs and the sender's, who reads it back.
    /// `all`: every active Mac of the team.
    func recipients(_ to: String) throws -> (Snapshot, [RegistryDevice]) {
        var s = try snapshot()
        // Recipient unknown to the cache, or without a registered Mac: perhaps they just arrived.
        if to != "all", s.account(of: to).map({ s.state.devices(ofAccount: $0).isEmpty }) ?? true { s = try snapshot(force: true) }
        if to == "all" { return (s, s.state.activeDevices) }
        guard let acc = s.account(of: to) else {
            let known = s.handles.values.filter { $0 != s.handle(of: account) }.sorted()
            throw SpaceError.invalid(L(format: "“%@” is not a member of the team (members: %@)", to, known.isEmpty ? L("no one else") : known.joined(separator: ", ")))
        }
        let theirs = s.state.devices(ofAccount: acc)
        guard !theirs.isEmpty else { throw SpaceError.invalid(L(format: "“%@” has no Mac in the team registry yet", to)) }
        var seen: Set<String> = []
        return (s, (theirs + s.state.devices(ofAccount: account)).filter { seen.insert($0.id).inserted })
    }

    /// Bus message (text in the scripts' format) for `to` (short name, or `all`). Returns the subject and the content.
    public func sealMessage(_ text: String, to: String) throws -> (subject: String, payload: Data) {
        if to == "all" {
            let s = try snapshot()
            guard let k = s.keyring.latest else { throw SpaceCryptoError.unknownEpoch(s.state.epoch) }
            let box = try TeamSealed.seal(Data(text.utf8), usage: Self.messageUsage, key: k, team: team, author: device, keys: keys)
            return (Self.teamSubject, try JSONEncoder().encode(box))
        }
        let (s, recipients) = try recipients(to)
        let box = try DirectSealed.seal(Data(text.utf8), team: team, epoch: s.state.epoch, author: device, keys: keys, recipients: recipients)
        return (Self.directSubject, try JSONEncoder().encode(box))
    }

    /// Same sealing as `sealMessage`, for a peer-to-peer team: also returns the Macs that must receive it, this one
    /// excluded (the team's active Macs for `all`, otherwise the recipient's and the sender's other Macs).
    public func sealForDevices(_ text: String, to: String) throws -> (subject: String, payload: Data, devices: [RegistryDevice]) {
        let sealed = try sealMessage(text, to: to)
        let devices = to == "all" ? try snapshot().state.activeDevices : try recipients(to).1
        return (sealed.subject, sealed.payload, devices.filter { $0.id != device })
    }

    // MARK: Envois

    /// Send objects (sessions, files), created by the server for each team, deleted after 7 days.
    public static let sendsBucket = "envois"

    /// Send for `to` (short name, or `all`): a single-use key enveloped for each recipient Mac, never
    /// the team key; a member who leaves the team will not read a send that was not meant for them.
    public func sealSend(_ data: Data, to: String, chunkSize: Int = 512 << 10) throws -> Data {
        let (s, recipients) = try recipients(to)
        let (m, chunks) = try DirectSealed.sealChunks(data, chunkSize: chunkSize, team: team, epoch: s.state.epoch, author: device,
                                                      keys: keys, recipients: recipients)
        return try SendPacket.encode(manifest: m, chunkSize: chunkSize, chunks: chunks)
    }

    public struct OpenedSend: Sendable {
        public let data: Data
        /// Short name and account of the sender.
        public let author: String
        public let authorAccount: String
    }

    /// Opens a send meant for this Mac, signed by a team member.
    public func openSend(_ packet: Data) throws -> OpenedSend {
        let (m, chunks) = try SendPacket.decode(packet)
        guard m.dest[device] != nil else { throw SpaceCryptoError.crypto(L("this send is not meant for this Mac")) }
        return try withSnapshot(epoch: m.ep, author: m.dev) { s in
            let data = try m.openChunks(chunks, state: s.state, me: device, recipient: keys)
            let acc = try authorAccount(s, device: m.dev, epoch: m.ep)
            guard let h = s.handle(of: acc) else { throw SpaceCryptoError.registry(L("author no longer a member")) }
            return OpenedSend(data: data, author: h, authorAccount: acc)
        }
    }

    /// Opened message: text, author's short name, identifier and time they signed (`SpaceReplayGuard`).
    public struct OpenedMessage: Sendable, Equatable {
        public let text: String
        public let author: String
        public let id: String
        public let sentAt: Int64
    }

    /// Opens a message from the stream. nil if it does not concern this Mac (direct message between two other members).
    public func openMessage(_ payload: Data, subject: String) throws -> OpenedMessage? {
        switch subject {
        case Self.teamSubject:
            let box = try decode(TeamSealed.self, payload)
            return try withSnapshot(epoch: box.ep, author: box.dev) { s in
                let text = String(decoding: try box.open(usage: Self.messageUsage, state: s.state, keyring: s.keyring), as: UTF8.self)
                return OpenedMessage(text: text, author: try handle(s, device: box.dev, epoch: box.ep), id: box.id, sentAt: box.t)
            }
        case Self.directSubject:
            let box = try decode(DirectSealed.self, payload)
            guard box.dest[device] != nil else { return nil }
            return try withSnapshot(epoch: box.ep, author: box.dev) { s in
                let text = String(decoding: try box.open(state: s.state, me: device, recipient: keys), as: UTF8.self)
                return OpenedMessage(text: text, author: try handle(s, device: box.dev, epoch: box.ep), id: box.id, sentAt: box.t)
            }
        default:
            throw SpaceCryptoError.format(L(format: "unexpected subject %@", subject))
        }
    }

    func handle(_ s: Snapshot, device: String, epoch: Int) throws -> String {
        let acc = try authorAccount(s, device: device, epoch: epoch)
        guard let h = s.handle(of: acc) else { throw SpaceCryptoError.registry(L("author no longer a member")) }
        return h
    }

    func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw SpaceCryptoError.format(L("unreadable content")) }
    }
}
