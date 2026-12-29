import AgtCore
import AgtQuota
import Foundation
import GRDB

/// One-time Claude account loans between two Macs of a peer-to-peer team.
///
/// Tokens only exist in memory while sending/receiving and in the recipient's Keychain afterwards. The JSON book and every
/// socket response contain metadata only. Delivery is effectively once: the signed content ID is persisted before the node
/// event is acknowledged, so a replay cannot recreate a removed profile.
final class PeerAccountLoans: @unchecked Sendable {
    static let ttlSeconds = 7 * 86_400

    let d: Daemon
    let node: NodeService
    let store: PeerStore
    let buses: PeerBuses
    let secrets: AccountLoanSecrets
    init(_ d: Daemon, node: NodeService, store: PeerStore, buses: PeerBuses, secrets: AccountLoanSecrets? = nil) {
        self.d = d; self.node = node; self.store = store; self.buses = buses
        self.secrets = secrets ?? AccountLoanSecrets(supportDir: d.paths)
    }

    // MARK: Sending

    /// Runs the official interactive flow, then seals the token for the selected Mac. The command's stdout/stderr may contain
    /// the token: neither is logged or included in an error.
    private func setupToken(profile: ProfileRow) throws -> String {
        let r = try ClaudeCLI.run(["setup-token"], cwd: NSHomeDirectory(), configDir: profile.configDir, timeout: 15 * 60)
        guard r.status == 0, !r.timedOut else { throw AgtError.refused(L("claude setup-token did not finish; nothing was sent")) }
        guard let token = AccountLoanSetupToken.parse(r.stdout + "\n" + r.stderr) else {
            throw AgtError.refused(L("Claude Code returned no setup token; nothing was sent"))
        }
        return token
    }

    private func profile(_ id: Int64) throws -> ProfileRow {
        guard let p = try d.db.read({ try ProfileRow.fetchAll($0) }).first(where: { $0.id == id && $0.agent == "claude-code" }) else {
            throw AgtError.notFound(L("Claude Code profile not found"))
        }
        return p
    }

    func lend(team: String, device: String, profileID: Int64) throws -> JSONValue {
        guard let id = Services.peerIdentity(d), store.load().contains(where: { $0.id == team }),
              let c = buses.configs().first(where: { $0.peer?.team == team }), let ch = buses.channel(for: c) else {
            throw AgtError.invalid(L("unknown peer-to-peer team on this Mac"))
        }
        let snapshot = try ch.snapshot()
        guard let recipient = snapshot.state.activeDevices.first(where: { $0.id == device }), recipient.account != id.account,
              let recipientPeer = recipient.peer, let recipientName = snapshot.handle(of: recipient.account) else {
            throw AgtError.invalid(L("choose another member's active Mac"))
        }
        let source = try profile(profileID)
        guard !secrets.isLoanProfile(configDir: source.configDir) else {
            throw AgtError.refused(L("a borrowed account cannot be lent again"))
        }
        guard let accountUUID = source.accountUUID else {
            throw AgtError.refused(L("this profile's Claude account is not identified yet; open it once, then retry"))
        }
        let packet = AccountLoanPacket(recipientAccount: recipient.account, recipientDevice: recipient.id,
                                       profileLabel: source.displayLabel, accountUUID: accountUUID,
                                       accountEmail: source.accountEmail, token: try setupToken(profile: source))
        let sealed = try AccountLoanItem.seal(packet, channel: ch, recipient: recipient)
        let box = try JSONDecoder().decode(DirectSealed.self, from: sealed)
        let itemID = AccountLoanPacket.idPrefix + box.id
        do {
            _ = try buses.callForTeam("send", ["id": itemID, "team": team, "kind": AccountLoanPacket.kind,
                                               "to": [recipientPeer], "payload": sealed.base64EncodedString(),
                                               "ttl_seconds": Self.ttlSeconds], timeout: 20)
        } catch {
            throw AgtError.refused(L("the account loan could not be sent; no token was kept by Agent Companion"))
        }
        var book = secrets.load()
        book.rememberOutgoing(team: team, id: box.id, packet: packet,
                              lenderName: snapshot.handle(of: id.account) ?? id.name,
                              lenderAccount: id.account, lenderDevice: id.device, recipientName: recipientName, at: box.t)
        try secrets.save(book)
        d.server.notifyChanged(["account_loans"])
        AgtLog.shared.info("pair à pair : accès au profil \(source.displayLabel) prêté à \(recipientName) (élément \(box.id.prefix(8)))")
        return ["id": .string(box.id), "team": .string(team), "recipient": .string(recipientName)]
    }

    // MARK: Receiving

    /// False only for a transient failure: the event then stays on the node and is retried. Invalid content is acknowledged
    /// so it cannot loop forever. The token is never included in logs or notifications.
    func receive(team: String, payload: Data, from: String) -> Bool {
        guard let c = buses.configs().first(where: { $0.peer?.team == team }), let ch = buses.channel(for: c) else { return true }
        do {
            let item = try AccountLoanItem.open(payload, channel: ch)
            let snap = try ch.snapshot()
            guard snap.state.devices[item.authorDevice]?.device.peer == from else {
                throw SpaceCryptoError.crypto(L("account loan came from a different Mac than its signer"))
            }
            let recipientName = try ch.myHandle()
            var book = secrets.load()
            guard book.accept(team: team, item: item, recipientName: recipientName) else { return true }
            let dir = try installProfile(item)
            _ = book.mark(item.id, status: .active, configDir: dir)
            try secrets.store(item.packet.token, id: item.id)
            try secrets.save(book)
            d.server.notifyChanged(["profiles", "account_loans", "quotas"])
            buses.notify(L(format: "%@ lent you their Claude account", item.authorName),
                         L(format: "The profile “%@” is ready. Their token is in this Mac's Keychain.", item.packet.profileLabel))
            AgtLog.shared.info("pair à pair : accès Claude reçu de \(item.authorName), profil \(dir)")
            return true
        } catch let e as SpaceCryptoError {
            AgtLog.shared.info("pair à pair : prêt d'accès refusé : \(e)")
            return true
        } catch {
            AgtLog.shared.error("pair à pair : prêt d'accès non enregistré : \(error)")
            return false
        }
    }

    /// Idempotent so a retry after a crash can finish the same installation without duplicating the profile.
    private func installProfile(_ item: AccountLoanItem) throws -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let name = "pret-\(item.authorName)-\(String(item.id.prefix(8)))"
        let dir = ProfileSetup.directory(home: home, name: ProfileSetup.sanitize(name) ?? name)
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir) {
            _ = try ProfileSetup.create(home: home, name: name)
        } else if !fm.fileExists(atPath: (dir as NSString).appendingPathComponent("projects")) {
            throw AgtError.refused(L(format: "the loan profile folder %@ already exists and is not a Claude profile", dir))
        }
        // Start from an ordinary local profile's configuration, never from another loan.
        let rows = try d.db.read { try ProfileRow.fetchAll($0) }
        if let source = rows.first(where: { $0.agent == "claude-code" && $0.enabled && $0.configDir != dir && !secrets.isLoanProfile(configDir: $0.configDir) }) {
            _ = try ProfileSetup.share(from: source.configDir, to: dir, statuslineDir: StatuslineHook.dir(d.paths.supportDir).path)
        }
        try writeAccountIdentity(item.packet, configDir: dir)
        let label = L(format: "%@'s %@ (loan)", item.authorName, item.packet.profileLabel)
        try d.db.write { db in
            try db.execute(sql: """
                INSERT INTO profiles(agent, config_dir, label, enabled, discovered_at, account_uuid, account_email)
                VALUES('claude-code', ?, ?, 1, ?, ?, ?)
                ON CONFLICT(config_dir) DO UPDATE SET label=excluded.label, enabled=1,
                  account_uuid=excluded.account_uuid, account_email=excluded.account_email
                """, arguments: [dir, label, nowMs(), item.packet.accountUUID, item.packet.accountEmail])
        }
        return dir
    }

    private func writeAccountIdentity(_ packet: AccountLoanPacket, configDir: String) throws {
        guard let uuid = packet.accountUUID else { return }
        let file = ClaudeAccount.file(configDir: configDir)
        var root: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: file), let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            root = existing
        }
        var account = root["oauthAccount"] as? [String: Any] ?? [:]
        account["accountUuid"] = uuid
        if let email = packet.accountEmail { account["emailAddress"] = email }
        root["oauthAccount"] = account
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: URL(fileURLWithPath: file), options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
    }

    // MARK: Removal and cleanup

    func remove(_ id: String) throws -> JSONValue {
        guard let record = secrets.load().records[id] else { throw AgtError.notFound(L("account loan not found")) }
        switch record.direction {
        case .incoming:
            if let dir = record.configDir {
                let norm = (dir as NSString).standardizingPath
                if Services.live?.snapshot().contains(where: { ($0.configDir as NSString).standardizingPath == norm }) == true {
                    throw AgtError.refused(L("stop the sessions on this borrowed profile before removing it"))
                }
            }
            secrets.delete(id: id)
            var book = secrets.load()
            _ = book.mark(id, status: .removed)
            try secrets.save(book)
            if let dir = record.configDir {
                try d.db.write { try $0.execute(sql: "UPDATE profiles SET enabled=0 WHERE config_dir=?", arguments: [dir]) }
                let url = URL(fileURLWithPath: dir)
                if FileManager.default.fileExists(atPath: dir) {
                    _ = try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                }
            }
            d.server.notifyChanged(["profiles", "account_loans", "quotas"])
            return ["id": .string(id), "removed": true]
        case .outgoing:
            // This only cancels an item still queued on the sender's node. A token already delivered cannot be revoked here.
            _ = try? node.call("unsend", ["id": AccountLoanPacket.idPrefix + id], timeout: 5)
            var book = secrets.load()
            _ = book.mark(id, status: .cancelled)
            try secrets.save(book)
            d.server.notifyChanged(["account_loans"])
            return ["id": .string(id), "cancelled": true]
        }
    }

    func purge(team: String) {
        let previous = secrets.load()
        for r in previous.records.values where r.team == team && r.direction == .incoming {
            if let dir = r.configDir {
                try? d.db.write { try $0.execute(sql: "UPDATE profiles SET enabled=0 WHERE config_dir=?", arguments: [dir]) }
            }
        }
        secrets.deleteAll(team: team)
        var book = previous
        book.keep(teams: Set(store.load().map(\.id)))
        try? secrets.save(book)
        d.server.notifyChanged(["profiles", "account_loans", "quotas"])
    }

    // MARK: Socket methods

    func register() {
        d.server.register("peer.account-loans") { p in
            let team = try Services.string(p, "team")
            let records = self.secrets.load().list(team: team)
            return ["loans": try JSONValue.from(records)]
        }
        d.server.register("peer.account-loans.lend") { p in
            let team = try Services.string(p, "team"), device = try Services.string(p, "device")
            guard let profile = p?["profile"]?.intValue else { throw AgtError.invalid(L("profile expected")) }
            return try self.lend(team: team, device: device, profileID: profile)
        }
        d.server.register("peer.account-loans.remove") { p in
            let id = try Services.string(p, "id")
            return try self.remove(id)
        }
    }
}
