import Foundation

/// Team cards of a peer-to-peer team (`TeamCard`, presence), Mac to Mac through the node. There is no shared bucket:
/// each Mac sends the whole set of its own entries as one sealed snapshot, and each colleague keeps the latest
/// snapshot of every Mac. A key belongs to the member who signed it (`TeamKeys.isOwn`): a snapshot carrying another
/// member's keys loses them on arrival.
public struct TeamCardsShare: Codable, Sendable, Equatable {
    public static let kind = "cards"
    public static let usage = "cards"
    /// Prefix of the node item identifiers: receipts and give-ups of these items are not bus messages.
    public static let idPrefix = "cards-"

    public var v = 1
    /// When this Mac built the snapshot (ms). A colleague keeps only the most recent one per Mac.
    public var at: Int64
    /// Logical key (`<identity>.<session>`, `_membre.<identity>`) → value, as a bucket would hold it.
    public var entries: [String: String]

    public init(at: Int64, entries: [String: String]) { self.at = at; self.entries = entries }

    /// Logical key a Mac's snapshot is sealed under: the receiver checks it names the signing device.
    public static func key(device: String) -> String { "_cards.\(device)" }

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return try e.encode(self)
    }

    public static func decode(_ data: Data) -> TeamCardsShare? {
        guard let s = try? JSONDecoder().decode(TeamCardsShare.self, from: data), s.v == 1 else { return nil }
        return s
    }

    /// What colleagues would see change. Two snapshots with the same signature need not both be sent.
    public var signature: String {
        entries.keys.sorted().map { "\($0)=\(entries[$0] ?? "")" }.joined(separator: "\n")
    }
}

/// A sealed snapshot as the node carries it (item of kind `cards`).
public struct PeerCardsItem: Codable, Sendable, Equatable {
    public var v = 1
    public var name: String
    public var sealed: String

    public init(name: String, sealed: Data) { self.name = name; self.sealed = String(decoding: sealed, as: UTF8.self) }

    public func encoded() throws -> Data { try JSONEncoder().encode(self) }

    public static func decode(_ data: Data) -> PeerCardsItem? {
        guard let i = try? JSONDecoder().decode(PeerCardsItem.self, from: data), i.v == 1, !i.name.isEmpty, !i.sealed.isEmpty else { return nil }
        return i
    }

    /// Seals this Mac's snapshot for the team: readable by members only, signed by this Mac, bound to its key.
    public static func seal(_ share: TeamCardsShare, channel: SpaceChannel) throws -> PeerCardsItem {
        let e = try channel.sealEntry(try share.encoded(), key: TeamCardsShare.key(device: channel.device), usage: TeamCardsShare.usage)
        return PeerCardsItem(name: e.name, sealed: e.value)
    }

    /// Opens a colleague's snapshot: signed by a member's Mac, about that same Mac, not dated in the future (it would
    /// hide the following ones). Keeps only the keys that belong to the signer.
    public func open(channel: SpaceChannel, now: Int64 = nowMs()) throws -> PeerCardBook.Entry {
        let o = try channel.openValue(Data(sealed.utf8), stored: name, usage: TeamCardsShare.usage)
        guard o.key == TeamCardsShare.key(device: o.authorDevice) else { throw SpaceCryptoError.crypto(L("cards of another Mac")) }
        guard let share = TeamCardsShare.decode(o.value) else { throw SpaceCryptoError.format(L("unreadable cards")) }
        guard share.at <= now + PeerReplayGuard.skewMs else { throw SpaceCryptoError.crypto(L("signed in the future")) }
        let own = share.entries.filter { TeamKeys.isOwn($0.key, identity: o.author) }
        return PeerCardBook.Entry(author: o.author, device: o.authorDevice, at: share.at, entries: own)
    }
}

/// Snapshots received from colleagues, per team and per Mac: the most recent one of each Mac.
public struct PeerCardBook: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        /// Member name in the team registry, as the signature proved it.
        public var author: String
        public var device: String
        public var at: Int64
        public var entries: [String: String]

        public init(author: String, device: String, at: Int64, entries: [String: String]) {
            self.author = author; self.device = device; self.at = at; self.entries = entries
        }
    }

    public var v = 1
    /// Team → device → latest snapshot.
    public var teams: [String: [String: Entry]] = [:]

    public init() {}

    /// Keeps the snapshot if it is newer than the one held for that Mac. True if something changed.
    public mutating func apply(team: String, _ e: Entry) -> Bool {
        if let old = teams[team]?[e.device], old.at >= e.at { return false }
        teams[team, default: [:]][e.device] = e
        return true
    }

    public mutating func keep(teams ids: Set<String>) { teams = teams.filter { ids.contains($0.key) } }

    /// Colleagues' entries of a team, from snapshots younger than `maxAgeMs` (a bucket would have expired the rest).
    /// Where two Macs of the same member hold the same key, the newer snapshot wins.
    public func entries(team: String, now: Int64, maxAgeMs: Int64) -> [String: String] {
        var out: [String: (at: Int64, value: String)] = [:]
        for e in (teams[team] ?? [:]).values where now - e.at < maxAgeMs {
            for (k, v) in e.entries where (out[k]?.at ?? .min) < e.at { out[k] = (e.at, v) }
        }
        return out.mapValues(\.value)
    }
}
