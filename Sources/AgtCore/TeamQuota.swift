import CryptoKit
import Foundation

/// What a member shares of their Claude quotas with a peer-to-peer team, when they turned it on for that team
/// (Settings › Team › Features). One snapshot per Mac: each Claude account read on it, its plan and, per window,
/// the percentage used and the reset time. Never the account's email, sessions, projects or costs.
///
/// It travels as a node item of kind `quota` (`PeerQuotaItem`), sealed and signed like a team card
/// (`SpaceChannel.sealEntry`, usage `quota`) under the logical key `_quota.<device>`: a member can only publish the
/// snapshot of their own Mac. Each new snapshot replaces the previous one; `shared: false` withdraws it.
public struct TeamQuotaShare: Codable, Sendable, Equatable {
    public static let kind = "quota"
    public static let usage = "quota"
    /// Prefix of the node item identifiers: receipts and give-ups of these items are not bus messages.
    public static let idPrefix = "quota-"

    public var v = 1
    /// When this Mac built the snapshot (ms). A colleague keeps only the most recent one per Mac.
    public var at: Int64
    /// False: the member stopped sharing; colleagues drop what they kept.
    public var shared: Bool
    public var accounts: [Account]

    public struct Account: Codable, Sendable, Equatable {
        /// Opaque identifier of the Claude account (`accountID`): the same account read on two Macs shows once.
        public var id: String
        /// Profile name on the member's Mac (`claude-2`).
        public var label: String
        public var plan: String?
        public var readAt: Int64
        public var windows: [Window]

        enum CodingKeys: String, CodingKey { case id, label, plan, readAt = "read_at", windows }

        public init(id: String, label: String, plan: String?, readAt: Int64, windows: [Window]) {
            self.id = id; self.label = label; self.plan = plan; self.readAt = readAt; self.windows = windows
        }
    }

    /// A quota window (`five_hour`, `seven_day`, `seven_day:<model>`): percentage used, rounded, and reset time.
    public struct Window: Codable, Sendable, Equatable {
        public var window: String
        public var used: Int
        public var resetsAt: Int64?

        enum CodingKeys: String, CodingKey { case window, used, resetsAt = "resets_at" }

        public init(window: String, used: Int, resetsAt: Int64?) { self.window = window; self.used = used; self.resetsAt = resetsAt }
    }

    public init(at: Int64, shared: Bool, accounts: [Account]) { self.at = at; self.shared = shared; self.accounts = accounts }

    public static func withdrawn(at: Int64) -> TeamQuotaShare { TeamQuotaShare(at: at, shared: false, accounts: []) }

    /// Logical key a Mac's snapshot is sealed under: the receiver checks it names the signing device.
    public static func key(device: String) -> String { "_quota.\(device)" }

    /// Opaque identifier of a Claude account within a team: two Macs of the team reading the same account give the
    /// same value, and the account's UUID is not sent.
    public static func accountID(_ uuid: String, team: String) -> String {
        Data(SHA256.hash(data: Data("agco-quota|\(team)|\(uuid)".utf8))).prefix(9).hex
    }

    /// What colleagues would see change: accounts, plans and windows, without the times of reading and building.
    /// Two snapshots with the same signature need not both be sent.
    public var signature: String {
        let parts = accounts.map { a in
            ([a.id, a.label, a.plan ?? ""] + a.windows.map { "\($0.window)=\($0.used)@\(($0.resetsAt ?? 0) / 60_000)" }).joined(separator: ",")
        }
        return (shared ? "1;" : "0;") + parts.joined(separator: ";")
    }

    public func encoded() throws -> Data { try JSONEncoder().encode(self) }

    public static func decode(_ data: Data) -> TeamQuotaShare? {
        guard let s = try? JSONDecoder().decode(TeamQuotaShare.self, from: data), s.v == 1 else { return nil }
        return s
    }
}

/// A snapshot as the node carries it: the opaque name and the sealed value of `SpaceChannel.sealEntry`.
public struct PeerQuotaItem: Codable, Sendable, Equatable {
    public var v = 1
    public var name: String
    public var sealed: String

    public init(name: String, sealed: Data) { self.name = name; self.sealed = String(decoding: sealed, as: UTF8.self) }

    public func encoded() throws -> Data { try JSONEncoder().encode(self) }

    public static func decode(_ data: Data) -> PeerQuotaItem? {
        guard let i = try? JSONDecoder().decode(PeerQuotaItem.self, from: data), i.v == 1, !i.name.isEmpty, !i.sealed.isEmpty else { return nil }
        return i
    }
}

extension PeerQuotaItem {
    /// Seals this Mac's snapshot for the team: readable by members only, signed by this Mac, bound to its key.
    public static func seal(_ share: TeamQuotaShare, channel: SpaceChannel) throws -> PeerQuotaItem {
        let e = try channel.sealEntry(try share.encoded(), key: TeamQuotaShare.key(device: channel.device), usage: TeamQuotaShare.usage)
        return PeerQuotaItem(name: e.name, sealed: e.value)
    }

    /// Opens a colleague's snapshot: signed by a member's Mac, about that same Mac, and not dated in the future
    /// (it would hide the following ones).
    public func open(channel: SpaceChannel, now: Int64 = nowMs()) throws -> TeamQuotaBook.Entry {
        let o = try channel.openValue(Data(sealed.utf8), stored: name, usage: TeamQuotaShare.usage)
        guard o.key == TeamQuotaShare.key(device: o.authorDevice) else { throw SpaceCryptoError.crypto(L("quotas of another Mac")) }
        guard let share = TeamQuotaShare.decode(o.value) else { throw SpaceCryptoError.format(L("unreadable quotas")) }
        guard share.at <= now + PeerReplayGuard.skewMs else { throw SpaceCryptoError.crypto(L("signed in the future")) }
        return TeamQuotaBook.Entry(account: o.authorAccount, device: o.authorDevice, receivedAt: now, share: share)
    }
}

/// Snapshots received from colleagues, per team and per Mac: the most recent one of each Mac, withdrawals included
/// (an older snapshot replayed after a withdrawal stays refused).
public struct TeamQuotaBook: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        /// Account of the member in the team registry, as the signature proved it.
        public var account: String
        public var device: String
        public var receivedAt: Int64
        public var share: TeamQuotaShare

        enum CodingKeys: String, CodingKey { case account, device, receivedAt = "received_at", share }

        public init(account: String, device: String, receivedAt: Int64, share: TeamQuotaShare) {
            self.account = account; self.device = device; self.receivedAt = receivedAt; self.share = share
        }
    }

    public var v = 1
    /// Team → device → latest snapshot.
    public var teams: [String: [String: Entry]] = [:]

    public init() {}

    /// Keeps the snapshot if it is newer than the one held for that Mac. True if what colleagues see changed.
    @discardableResult
    public mutating func apply(team: String, _ e: Entry) -> Bool {
        if let old = teams[team]?[e.device], old.share.at >= e.share.at { return false }
        teams[team, default: [:]][e.device] = e
        return true
    }

    /// Drops the teams this Mac left.
    public mutating func keep(teams ids: Set<String>) { teams = teams.filter { ids.contains($0.key) } }

    /// A colleague who shares, with their accounts merged across their Macs.
    public struct Person: Sendable, Equatable {
        public var account: String
        public var name: String
        /// Most recent snapshot among their Macs.
        public var updatedAt: Int64
        public var accounts: [TeamQuotaShare.Account]
    }

    /// Colleagues who share in a team: only current members (`members`: account → name), never `me`. The same
    /// Claude account seen on two Macs keeps its most recent reading. A window whose reset time has passed reads
    /// as reset (0 % used) until the next snapshot.
    public func people(team: String, members: [String: String], me: String, now: Int64) -> [Person] {
        var byAccount: [String: Person] = [:]
        for e in (teams[team] ?? [:]).values where e.share.shared && e.account != me {
            guard let name = members[e.account] else { continue }
            var p = byAccount[e.account] ?? Person(account: e.account, name: name, updatedAt: 0, accounts: [])
            p.updatedAt = max(p.updatedAt, e.share.at)
            for a in e.share.accounts {
                if let i = p.accounts.firstIndex(where: { $0.id == a.id }) {
                    if a.readAt > p.accounts[i].readAt { p.accounts[i] = a }
                } else {
                    p.accounts.append(a)
                }
            }
            byAccount[e.account] = p
        }
        return byAccount.values.map { p in
            var p = p
            p.accounts = p.accounts.map { a in
                var a = a
                a.windows = a.windows.map { w in
                    guard let r = w.resetsAt, r <= now else { return w }
                    return TeamQuotaShare.Window(window: w.window, used: 0, resetsAt: nil)
                }
                return a
            }.sorted { $0.label < $1.label }
            return p
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
