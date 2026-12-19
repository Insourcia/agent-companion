import Foundation

/// A one-time Claude Code account loan between two Macs of a peer-to-peer team.
///
/// The OAuth token is sealed for exactly one recipient device with `DirectSealed`: unlike team quotas, it must never be
/// readable with the team key. The plaintext also names the recipient, so a ciphertext cannot be redirected to another
/// member. Metadata is persisted separately and never contains the token.
public struct AccountLoanPacket: Codable, Sendable, Equatable {
    public static let kind = "account-loan"
    public static let idPrefix = "account-loan-"
    public static let maxTokenBytes = 16 * 1024

    public var v = 1
    public var marker = "agco-account-loan"
    public var recipientAccount: String
    public var recipientDevice: String
    public var profileLabel: String
    public var accountUUID: String?
    public var accountEmail: String?
    public var token: String

    enum CodingKeys: String, CodingKey {
        case v, marker, recipientAccount = "recipient_account", recipientDevice = "recipient_device"
        case profileLabel = "profile_label", accountUUID = "account_uuid", accountEmail = "account_email", token
    }

    public init(recipientAccount: String, recipientDevice: String, profileLabel: String,
                accountUUID: String?, accountEmail: String?, token: String) {
        self.recipientAccount = recipientAccount
        self.recipientDevice = recipientDevice
        self.profileLabel = profileLabel
        self.accountUUID = accountUUID
        self.accountEmail = accountEmail
        self.token = token
    }

    public func encoded() throws -> Data {
        guard marker == "agco-account-loan", SpaceCode.isIdentifier(recipientAccount), SpaceCode.isIdentifier(recipientDevice),
              !profileLabel.isEmpty, profileLabel.count <= 160, !token.isEmpty, token.utf8.count <= Self.maxTokenBytes,
              Space.isPlain(token), AccountLoanSetupToken.parse(token) == token else { throw SpaceCryptoError.format(L("invalid account loan")) }
        return try JSONEncoder().encode(self)
    }

    public static func decode(_ data: Data) throws -> AccountLoanPacket {
        guard let p = try? JSONDecoder().decode(AccountLoanPacket.self, from: data), p.v == 1,
              p.marker == "agco-account-loan", SpaceCode.isIdentifier(p.recipientAccount),
              SpaceCode.isIdentifier(p.recipientDevice), !p.profileLabel.isEmpty, p.profileLabel.count <= 160,
              !p.token.isEmpty, p.token.utf8.count <= maxTokenBytes, Space.isPlain(p.token),
              AccountLoanSetupToken.parse(p.token) == p.token else {
            throw SpaceCryptoError.format(L("unreadable account loan"))
        }
        return p
    }
}

/// Sealed token and the signed identities established while opening it.
public struct AccountLoanItem: Sendable {
    public let id: String
    public let sentAt: Int64
    public let packet: AccountLoanPacket
    public let authorAccount: String
    public let authorDevice: String
    public let authorName: String

    public static func seal(_ packet: AccountLoanPacket, channel: SpaceChannel, recipient: RegistryDevice) throws -> Data {
        guard recipient.id == packet.recipientDevice, recipient.account == packet.recipientAccount,
              let peer = recipient.peer, !peer.isEmpty else { throw SpaceCryptoError.registry(L("invalid account-loan recipient")) }
        let s = try channel.snapshot()
        guard s.state.activeDevices.contains(recipient) else { throw SpaceCryptoError.registry(L("account-loan recipient is not an active Mac")) }
        let plain = try packet.encoded()
        return try JSONEncoder().encode(DirectSealed.seal(plain, team: channel.team, epoch: s.state.epoch, author: channel.device,
                                                          keys: channel.keys, recipients: [recipient]))
    }

    public static func open(_ sealed: Data, channel: SpaceChannel) throws -> AccountLoanItem {
        let box = try channel.decode(DirectSealed.self, sealed)
        guard box.dest.count == 1, box.dest[channel.device] != nil else {
            throw SpaceCryptoError.crypto(L("this account loan is not meant for this Mac alone"))
        }
        return try channel.withSnapshot(epoch: box.ep, author: box.dev) { s in
            let plain = try box.open(state: s.state, me: channel.device, recipient: channel.keys)
            let packet = try AccountLoanPacket.decode(plain)
            guard packet.recipientDevice == channel.device, packet.recipientAccount == channel.account else {
                throw SpaceCryptoError.crypto(L("account loan redirected to another recipient"))
            }
            let account = try channel.authorAccount(s, device: box.dev, epoch: box.ep)
            guard let name = s.handle(of: account) else { throw SpaceCryptoError.registry(L("account lender is no longer a member")) }
            return AccountLoanItem(id: box.id, sentAt: box.t, packet: packet, authorAccount: account,
                                   authorDevice: box.dev, authorName: name)
        }
    }
}

/// Public metadata of a loan. This is safe to return to the app and to persist: there is no token in it.
public struct AccountLoanRecord: Codable, Sendable, Equatable, Identifiable {
    public enum Direction: String, Codable, Sendable { case incoming, outgoing }
    public enum Status: String, Codable, Sendable { case active, sent, cancelled, removed }

    public var id: String
    public var team: String
    public var direction: Direction
    public var status: Status
    public var at: Int64
    public var lenderName: String
    public var lenderAccount: String
    public var lenderDevice: String
    public var recipientName: String
    public var recipientAccount: String
    public var recipientDevice: String
    public var profileLabel: String
    public var accountUUID: String?
    public var accountEmail: String?
    public var configDir: String?

    enum CodingKeys: String, CodingKey {
        case id, team, direction, status, at, lenderName = "lender_name", lenderAccount = "lender_account"
        case lenderDevice = "lender_device", recipientName = "recipient_name", recipientAccount = "recipient_account"
        case recipientDevice = "recipient_device", profileLabel = "profile_label", accountUUID = "account_uuid"
        case accountEmail = "account_email", configDir = "config_dir"
    }

    public init(id: String, team: String, direction: Direction, status: Status, at: Int64,
                lenderName: String, lenderAccount: String, lenderDevice: String,
                recipientName: String, recipientAccount: String, recipientDevice: String,
                profileLabel: String, accountUUID: String?, accountEmail: String?, configDir: String? = nil) {
        self.id = id; self.team = team; self.direction = direction; self.status = status; self.at = at
        self.lenderName = lenderName; self.lenderAccount = lenderAccount; self.lenderDevice = lenderDevice
        self.recipientName = recipientName; self.recipientAccount = recipientAccount; self.recipientDevice = recipientDevice
        self.profileLabel = profileLabel; self.accountUUID = accountUUID; self.accountEmail = accountEmail; self.configDir = configDir
    }
}

/// Metadata and replay state, per team and per signed content ID. Distinct loans never replace one another.
public struct AccountLoanBook: Codable, Sendable, Equatable {
    public var v = 1
    public private(set) var records: [String: AccountLoanRecord] = [:]
    private var guards: [String: PeerReplayGuard] = [:]

    public init() {}

    /// Accepts a newly opened loan once. The caller persists the returned book and stores the token before acknowledging
    /// the node event. A replay, including one after a local removal, is ignored.
    public mutating func accept(team: String, item: AccountLoanItem, recipientName: String, now: Int64 = nowMs()) -> Bool {
        guard guards[team, default: PeerReplayGuard()].refusal(id: item.id, sentAt: item.sentAt, now: now) == nil,
              records[item.id] == nil else { return false }
        let p = item.packet
        records[item.id] = AccountLoanRecord(id: item.id, team: team, direction: .incoming, status: .active, at: item.sentAt,
            lenderName: item.authorName, lenderAccount: item.authorAccount, lenderDevice: item.authorDevice,
            recipientName: recipientName, recipientAccount: p.recipientAccount, recipientDevice: p.recipientDevice,
            profileLabel: p.profileLabel, accountUUID: p.accountUUID, accountEmail: p.accountEmail)
        return true
    }

    public mutating func rememberOutgoing(team: String, id: String, packet: AccountLoanPacket,
                                          lenderName: String, lenderAccount: String, lenderDevice: String,
                                          recipientName: String, at: Int64 = nowMs()) {
        records[id] = AccountLoanRecord(id: id, team: team, direction: .outgoing, status: .sent, at: at,
            lenderName: lenderName, lenderAccount: lenderAccount, lenderDevice: lenderDevice,
            recipientName: recipientName, recipientAccount: packet.recipientAccount, recipientDevice: packet.recipientDevice,
            profileLabel: packet.profileLabel, accountUUID: packet.accountUUID, accountEmail: packet.accountEmail)
    }

    @discardableResult
    public mutating func mark(_ id: String, status: AccountLoanRecord.Status, configDir: String? = nil) -> Bool {
        guard var r = records[id] else { return false }
        r.status = status
        if let configDir { r.configDir = configDir }
        records[id] = r
        return true
    }

    public mutating func keep(teams ids: Set<String>) {
        records = records.filter { ids.contains($0.value.team) }
        guards = guards.filter { ids.contains($0.key) }
    }

    public func list(team: String) -> [AccountLoanRecord] {
        records.values.filter { $0.team == team }.sorted { $0.at > $1.at }
    }
}

/// Keychain-backed token lookup used by launches and quota reads. Only metadata touches the JSON file.
public struct AccountLoanSecrets: Sendable {
    public let bookURL: URL
    private let secrets: SpaceSecrets

    public init(supportDir: AgtPaths = AgtPaths(), secrets: SpaceSecrets = SpaceSecrets(service: AgtIdentity.keychainService("account-loans"))) {
        bookURL = supportDir.supportDir.appendingPathComponent("pair-a-pair/account-loans.json")
        self.secrets = secrets
    }

    public static func keychainAccount(_ id: String) -> String { "account-loan \(id)" }

    public func load() -> AccountLoanBook {
        guard let data = try? Data(contentsOf: bookURL), let book = try? JSONDecoder().decode(AccountLoanBook.self, from: data), book.v == 1 else {
            return AccountLoanBook()
        }
        return book
    }

    public func save(_ book: AccountLoanBook) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: bookURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(book).write(to: bookURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: bookURL.path)
    }

    public func store(_ token: String, id: String) throws {
        try secrets.set(token, for: Self.keychainAccount(id))
    }

    public func token(id: String) -> String? { secrets.get(Self.keychainAccount(id)) }

    public func token(configDir: String) -> String? {
        let norm = (configDir as NSString).standardizingPath
        for r in load().records.values where r.direction == .incoming && r.status == .active && r.configDir == norm {
            return token(id: r.id)
        }
        return nil
    }

    public func hasToken(configDir: String) -> Bool { token(configDir: configDir) != nil }

    public func delete(id: String) { secrets.delete(Self.keychainAccount(id)) }

    public func deleteAll(team: String? = nil) {
        for r in load().records.values where team == nil || r.team == team { delete(id: r.id) }
    }
}

/// Official `claude setup-token` output, parsed in memory. Errors deliberately never include command output.
public enum AccountLoanSetupToken {
    public static func parse(_ output: String) -> String? {
        let pattern = #"sk-ant-[A-Za-z0-9_-]{16,}"#
        guard let range = output.range(of: pattern, options: .regularExpression) else { return nil }
        return String(output[range])
    }
}
