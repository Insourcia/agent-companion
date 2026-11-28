import CryptoKit
import Foundation

// Team operations of a Mac connected to a space: verified registry, epoch keys, invitations, adding one's
// own Macs, removing a member with a new epoch, recovery key. Networking goes through `SpaceClient`,
// encryption through `EspaceCrypto`. What stays on the Mac (pinned creation, registry head already seen, invitation
// secrets) goes through an `SpaceLocalStore`: the daemon stores it in its settings and the keychain, tests
// in memory.

public protocol SpaceLocalStore: AnyObject {
    func anchor(team: String) -> String?
    func setAnchor(_ digest: String, team: String) throws
    /// Last registry entry verified by this Mac.
    func head(team: String) -> RegistryHead?
    func setHead(_ head: RegistryHead, team: String) throws
    func secret(_ name: String) -> String?
    func setSecret(_ value: String, name: String) throws
    func deleteSecret(_ name: String)
}

public final class MemorySpaceStore: SpaceLocalStore {
    public var anchors: [String: String] = [:]
    public var heads: [String: RegistryHead] = [:]
    public var secrets: [String: String] = [:]
    public init() {}
    public func anchor(team: String) -> String? { anchors[team] }
    public func setAnchor(_ digest: String, team: String) throws { anchors[team] = digest }
    public func head(team: String) -> RegistryHead? { heads[team] }
    public func setHead(_ head: RegistryHead, team: String) throws { heads[team] = head }
    public func secret(_ name: String) -> String? { secrets[name] }
    public func setSecret(_ value: String, name: String) throws { secrets[name] = value }
    public func deleteSecret(_ name: String) { secrets[name] = nil }
}

/// Device seen by the server for a member, with its public keys.
public struct ServerDevice: Sendable, Equatable {
    public var name: String
    public var device: RegistryDevice
}

public struct ServerMember: Sendable, Equatable {
    public var account: String
    public var email: String
    public var role: String
    public var devices: [ServerDevice]
}

/// State of a team as this Mac verified it (`space.team.status`).
public struct TeamStatus: Codable, Sendable, Equatable {
    public struct Device: Codable, Sendable, Equatable {
        enum CodingKeys: String, CodingKey { case id, account, email, person, name, admin, isMe = "is_me", fingerprint }
        public var id: String
        public var account: String
        public var email: String?
        /// Display name of the person (peer-to-peer team, no address).
        public var person: String?
        public var name: String?
        public var admin: Bool
        public var isMe: Bool
        public var fingerprint: String
    }
    public var team: String
    public var epoch: Int
    public var team_fingerprint: String
    public var readable: [Int]
    public var recovery: Bool
    public var admin: Bool
    public var devices: [Device]
    /// Macs of my account known to the server but missing from the registry: to add with a code from an already registered Mac.
    public var to_confirm: [Device]
    /// Epochs whose envelope served to this Mac opens to a key the registry did not commit to.
    public var refused_keys: [Int]
    /// Devices gone from the server and just removed from the registry (new epoch).
    public var removed: [String]
}

public struct PendingInvitation: Codable, Sendable, Equatable {
    enum CodingKeys: String, CodingKey { case id, email, expire, status, device, fingerprint, isMine = "is_mine" }
    public enum Status: String, Codable, Sendable { case pending, proof_ok, proof_invalid, secret_absent }
    public var id: String
    public var email: String
    public var expire: Int64
    public var status: Status
    public var device: String?
    public var fingerprint: String?
    /// Invitation to my own address: it is adding another of my Macs.
    public var isMine: Bool

    public init(id: String, email: String, expire: Int64, status: Status, device: String? = nil, fingerprint: String? = nil, isMine: Bool) {
        self.id = id; self.email = email; self.expire = expire; self.status = status
        self.device = device; self.fingerprint = fingerprint; self.isMine = isMine
    }
}

public struct ReceivedInvitation: Codable, Sendable, Equatable {
    public var id: String
    public var team: String
    public var name: String
    /// This Mac already responded: it is waiting for the admin's approval.
    public var responded: Bool
}

public final class SpaceTeamClient {
    public let server: String
    public let token: String
    public let accountID: String
    /// Address of this account, as it enters the registry.
    public let email: String
    public let deviceID: String
    public let keys: DeviceKeys
    public let store: SpaceLocalStore
    let http: SpaceClient

    public init(server: String, token: String, accountID: String, email: String, deviceID: String, keys: DeviceKeys, store: SpaceLocalStore) {
        self.server = server; self.token = token; self.accountID = accountID; self.deviceID = deviceID
        self.email = SpaceCode.normalizedEmail(email) ?? email
        self.keys = keys; self.store = store; http = SpaceClient(server: server)
    }

    public func me() throws -> RegistryDevice { try keys.registryDevice(id: deviceID, account: accountID) }

    func call(_ method: String, _ path: String, _ body: [String: Any]? = nil) throws -> [String: Any] {
        try http.call(method, path, body: body, token: token)
    }

    public static func joinSecretName(team: String) -> String { "rejoindre \(team)" }
    static func inviteSecretName(_ invitation: String) -> String { "invitation \(invitation)" }

    // MARK: Lecture

    public func records(_ team: String) throws -> [RegistryRecord] {
        let o = try call("GET", "/v1/equipes/\(team)/registre")
        return (o["entrees"] as? [[String: Any]] ?? []).compactMap { e in
            guard let seq = e["seq"] as? Int, let prev = e["precedent"] as? String, let dig = e["empreinte"] as? String,
                  let body = e["entree"] as? String, let sig = e["signature"] as? String, let dev = e["appareil"] as? String else { return nil }
            return RegistryRecord(seq: seq, previous: prev, fingerprint: dig, entry: body, signature: sig, device: dev)
        }
    }

    /// Replays the registry. The creation is pinned the first time this Mac can prove it: it signed it, or
    /// the attestation of whoever registered it matches the code it typed. There is no other way: a Mac
    /// registered without a code has no means of telling the team's registry from one crafted by the server.
    /// After that, every registry must extend the last one this Mac verified.
    public func verifiedState(_ team: String) throws -> TeamState {
        let recs = try records(team)
        guard !recs.isEmpty else { throw SpaceCryptoError.registry(L("empty registry: the team has no key yet")) }
        if let a = store.anchor(team: team) {
            let st = try TeamState.replay(recs, team: team, anchor: a)
            if let seen = store.head(team: team), !st.extends(seen) {
                throw SpaceCryptoError.registry(L("the server presents a registry older than the one this Mac has already seen, or another registry: refused"))
            }
            try remember(st)
            return st
        }
        let st = try TeamState.replay(recs, team: team)
        let me = try me()
        guard let mine = st.devices[deviceID], mine.device == me else {
            throw SpaceCryptoError.registry(L("this Mac is not yet in the team registry"))
        }
        if recs[0].device == deviceID {
            try store.setAnchor(st.genesis, team: team)
            try remember(st)
            return st
        }
        guard let pending = store.secret(Self.joinSecretName(team: team)) else {
            throw SpaceCryptoError.registry(L("this Mac has no code to verify this team's registry: ask for a code from a Mac already registered"))
        }
        let parts = pending.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, let secret = try? InvitationSecret(code: parts[1]),
              st.checkAttestation(invitation: parts[0], secret: secret, device: me) else {
            throw SpaceCryptoError.registry(L("the attestation does not match the code entered on this Mac: registry refused"))
        }
        try store.setAnchor(st.genesis, team: team)
        try remember(st)
        store.deleteSecret(Self.joinSecretName(team: team))
        return st
    }

    private func remember(_ st: TeamState) throws {
        if store.head(team: st.team) != st.headMark { try store.setHead(st.headMark, team: st.team) }
    }

    public func envelopes(_ team: String) throws -> [Int: String] {
        let o = try call("GET", "/v1/equipes/\(team)/enveloppes")
        var out: [Int: String] = [:]
        for (k, v) in o["enveloppes"] as? [String: String] ?? [:] { if let e = Int(k) { out[e] = v } }
        return out
    }

    public func keyring(_ team: String, state: TeamState) throws -> TeamKeyring {
        try TeamKeyring(state: state, envelopes: try envelopes(team), recipientID: deviceID, recipient: keys)
    }

    public func members(_ team: String) throws -> [ServerMember] {
        let o = try call("GET", "/v1/equipes/\(team)")
        return (o["membres"] as? [[String: Any]] ?? []).compactMap { m in
            guard let acc = m["compte"] as? String else { return nil }
            let devs = (m["appareils"] as? [[String: Any]] ?? []).compactMap { d -> ServerDevice? in
                guard let id = d["id"] as? String, let a = d["cle_accord"] as? String, let s = d["cle_signature"] as? String else { return nil }
                return ServerDevice(name: (d["nom"] as? String) ?? id, device: RegistryDevice(id: id, account: acc, agreement_key: a, signing_key: s))
            }
            return ServerMember(account: acc, email: (m["email"] as? String) ?? "", role: (m["role"] as? String) ?? "membre", devices: devs)
        }
    }

    // MARK: Writing

    /// Submits an entry built on the most recent state, with its envelopes in the same write; if another
    /// device wrote in the meantime (409), re-reads the registry and rebuilds it once.
    @discardableResult
    func append(_ team: String, _ build: (TeamState, TeamKeyring) throws -> (SignedEntry, epoch: Int?, envelopes: [String: String])) throws -> TeamState {
        for attempt in 0..<2 {
            let st = try verifiedState(team)
            let ring = try keyring(team, state: st)
            let (entry, epoch, env) = try build(st, ring)
            do {
                try call("POST", "/v1/equipes/\(team)/registre", entry.request(epoch: epoch ?? st.epoch, envelopes: env))
            } catch SpaceError.server(let status, _, _) where status == 409 && attempt == 0 {
                continue
            }
            return try verifiedState(team)
        }
        throw SpaceCryptoError.registry(L("the registry is moving too fast, try again"))
    }

    /// First registry entry of a team this Mac just created, and the epoch 1 key.
    public func createRegistry(_ team: String, recovery: Bool = false) throws -> RecoveryKey? {
        let r = recovery ? RecoveryKey.generate() : nil
        let c = try RegistryWriter(team: team, me: try me(), keys: keys).creation(email: email, recovery: r)
        try call("POST", "/v1/equipes/\(team)/registre", c.entry.request(epoch: 1, envelopes: c.envelopes))
        try store.setAnchor(c.entry.digest, team: team)
        try store.setHead(RegistryHead(seq: 1, fingerprint: c.entry.digest, epoch: 1), team: team)
        return r
    }

    /// Invites an address and returns the code to hand over outside the server. This Mac keeps the code and the address: on
    /// approval, it is this address, not what the server says, that enters the registry with the account.
    /// Inviting one's own address means adding another of one's Macs (open to any member).
    public func invite(_ team: String, email: String) throws -> (id: String, code: String) {
        guard let email = SpaceCode.normalizedEmail(email) else { throw SpaceError.invalid(L("invalid email address")) }
        let secret = InvitationSecret.generate()
        let o = try call("POST", "/v1/equipes/\(team)/invitations", ["email": email, "empreinte_secret": secret.serverDigest])
        guard let inv = o["invitation"] as? [String: Any], let id = inv["id"] as? String, SpaceCode.isIdentifier(id) else {
            throw SpaceError.transport(L("incomplete invitation response"))
        }
        try store.setSecret("\(secret.code) \(email)", name: Self.inviteSecretName(id))
        return (id, secret.code)
    }

    /// Code of an invitation created on this Mac, and the invited address.
    func invited(_ id: String) -> (secret: InvitationSecret, email: String)? {
        guard let v = store.secret(Self.inviteSecretName(id)) else { return nil }
        let parts = v.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, let secret = try? InvitationSecret(code: parts[0]) else { return nil }
        return (secret, parts[1])
    }

    public func teamInvitations(_ team: String) throws -> [PendingInvitation] {
        let o = try call("GET", "/v1/equipes/\(team)/invitations")
        return (o["invitations"] as? [[String: Any]] ?? []).compactMap { item in
            guard let inv = item["invitation"] as? [String: Any], let id = inv["id"] as? String else { return nil }
            let address = (inv["email"] as? String) ?? ""
            var p = PendingInvitation(id: id, email: address, expire: (inv["expire"] as? NSNumber)?.int64Value ?? 0,
                                      status: .pending, isMine: SpaceCode.normalizedEmail(address) == email)
            if let dev = invitedDevice(item) {
                p.device = dev.name
                p.fingerprint = dev.device.fingerprint
                if let mine = invited(id) {
                    p.status = mine.secret.checkProof((inv["preuve"] as? String) ?? "", invitation: id, device: dev.device) ? .proof_ok : .proof_invalid
                } else {
                    p.status = .secret_absent
                }
            }
            return p
        }
    }

    func invitedDevice(_ item: [String: Any]) -> ServerDevice? {
        guard let d = item["appareil"] as? [String: Any], let id = d["id"] as? String, let acc = d["compte"] as? String,
              let a = d["cle_accord"] as? String, let s = d["cle_signature"] as? String else { return nil }
        return ServerDevice(name: (d["nom"] as? String) ?? id, device: RegistryDevice(id: id, account: acc, agreement_key: a, signing_key: s))
    }

    /// The inviter verifies the proof with the code, registers the device in the registry (attestation included, and
    /// the current key enveloped for it in the same submission), then makes it a member on the server. Can be replayed if a
    /// step failed.
    ///
    /// The account of the device the server presents must be the invited address's: an account already in the
    /// registry appears there under that address, and an address already in the registry does not enter under a second account.
    /// Without this, an invitee colluding with the server could get their keys filed under someone else's account.
    public func approve(_ team: String, invitation id: String) throws {
        let o = try call("GET", "/v1/equipes/\(team)/invitations")
        guard let item = (o["invitations"] as? [[String: Any]] ?? []).first(where: { ($0["invitation"] as? [String: Any])?["id"] as? String == id }),
              let inv = item["invitation"] as? [String: Any] else { throw SpaceError.invalid(L("unknown or closed invitation")) }
        guard let dev = invitedDevice(item) else { throw SpaceError.invalid(L("the invitee has not replied yet")) }
        guard let mine = invited(id) else {
            throw SpaceError.invalid(L("this invitation's code is not on this Mac: approve it from the Mac that created it"))
        }
        guard dev.device.wellFormed, mine.secret.checkProof((inv["preuve"] as? String) ?? "", invitation: id, device: dev.device) else {
            throw SpaceError.invalid(L("the invitee's proof does not match the code: cancel the invitation"))
        }
        let st = try verifiedState(team)
        if st.devices[dev.device.id] == nil {
            if let known = st.emails[dev.device.account] {
                guard known == mine.email else {
                    throw SpaceError.invalid(L(format: "the device presented is filed under %@'s account, not under %@: cancel the invitation", known, mine.email))
                }
            } else if st.emails.values.contains(mine.email) {
                throw SpaceError.invalid(L(format: "%@ is already in the registry under another account: cancel the invitation", mine.email))
            }
            try append(team) { st, ring in
                let r = try RegistryWriter(team: team, me: try self.me(), keys: self.keys)
                    .add([dev.device], emails: [dev.device.account: mine.email], state: st, current: try ring.key(st.epoch),
                         invitation: (id, mine.secret))
                return (r.entry, st.epoch, r.envelopes)
            }
        }
        try call("POST", "/v1/equipes/\(team)/invitations/\(id)/approuver")
        store.deleteSecret(Self.inviteSecretName(id))
    }

    /// Cancels an invitation that is still open (an admin, or whoever created it); its code, if it is on this Mac, is
    /// forgotten.
    public func cancelInvitation(_ team: String, invitation id: String) throws {
        try call("DELETE", "/v1/equipes/\(team)/invitations/\(id)")
        store.deleteSecret(Self.inviteSecretName(id))
    }

    /// Invitations addressed to this account, excluding those this Mac itself created to add another Mac.
    public func receivedInvitations() throws -> [ReceivedInvitation] {
        let o = try call("GET", "/v1/invitations")
        return (o["invitations"] as? [[String: Any]] ?? []).compactMap { item in
            guard let inv = item["invitation"] as? [String: Any], let id = inv["id"] as? String, SpaceCode.isIdentifier(id),
                  let t = item["equipe"] as? [String: Any], let team = t["id"] as? String, SpaceCode.isIdentifier(team),
                  store.secret(Self.inviteSecretName(id)) == nil else { return nil }
            return ReceivedInvitation(id: id, team: team, name: (t["nom"] as? String) ?? team, responded: (inv["appareil"] as? String) != nil)
        }
    }

    /// The invitee enters the code received out of band: proves knowing it and keeps it to verify the attestation.
    public func join(invitation id: String, code: String) throws {
        let secret = try InvitationSecret(code: code)
        guard SpaceCode.isIdentifier(id), let inv = try receivedInvitations().first(where: { $0.id == id }) else {
            throw SpaceError.invalid(L("unknown or expired invitation"))
        }
        try call("POST", "/v1/invitations/\(id)/repondre", ["preuve": secret.proof(invitation: id, device: try me())])
        try store.setSecret("\(id) \(secret.code)", name: Self.joinSecretName(team: inv.team))
    }

    /// Adds another Mac of my account: an invitation to my own address, whose code is typed on that other Mac.
    /// The code proves both ways: to me, that the keys presented by the server are the new Mac's;
    /// to it, that the registry it receives is the one I see.
    public func inviteOwnDevice(_ team: String) throws -> (id: String, code: String) {
        try invite(team, email: email)
    }

    /// Removes a member: the server cuts their connections, then a new epoch is enveloped for the
    /// remaining devices. Removing oneself only does the first part: another member will do the rotation.
    public func removeMember(_ team: String, account: String) throws {
        try call("DELETE", "/v1/equipes/\(team)/membres/\(account)")
        guard account != accountID else { return }
        try append(team) { st, ring in
            let r = try RegistryWriter(team: team, me: try self.me(), keys: self.keys)
                .remove(accounts: [account], state: st, current: try ring.key(st.epoch))
            return (r.entry, r.key.epoch, r.envelopes)
        }
    }

    /// Appoints or removes an admin, on the server (API rights) and in the registry (signing rights).
    public func setRole(_ team: String, account: String, admin: Bool) throws {
        try call("PUT", "/v1/equipes/\(team)/membres/\(account)/role", ["role": admin ? "admin" : "membre"])
        try append(team) { st, _ in
            (try RegistryWriter(team: team, me: try self.me(), keys: self.keys).setRole(account: account, admin: admin, state: st), nil, [:])
        }
    }

    public func addRecovery(_ team: String) throws -> RecoveryKey {
        let r = RecoveryKey.generate()
        try append(team) { st, ring in
            (try RegistryWriter(team: team, me: try self.me(), keys: self.keys).setRecovery(r, state: st, current: try ring.key(st.epoch)), nil, [:])
        }
        return r
    }

    /// Verified state, with reconciliation: devices still registered but gone from the server (account removed,
    /// device revoked) are removed from the registry by an admin, with a new epoch.
    public func status(_ team: String, reconcile: Bool = true) throws -> TeamStatus {
        var st = try verifiedState(team)
        var members = try members(team)
        let onServer = Set(members.flatMap { $0.devices.map(\.device.id) })
        var removed: [String] = []
        if reconcile {
            // An invitee registered just before being made a member on the server has not left.
            let invited: Set<String> = st.isAdmin(device: deviceID)
                ? Set(((try? call("GET", "/v1/equipes/\(team)/invitations"))?["invitations"] as? [[String: Any]] ?? [])
                    .compactMap { invitedDevice($0)?.device.id })
                : []
            let gone = st.isAdmin(device: deviceID)
                ? st.activeDevices.filter { !onServer.contains($0.id) && !invited.contains($0.id) && $0.id != deviceID } : []
            if !gone.isEmpty {
                st = try append(team) { st, ring in
                    let ids = gone.map(\.id).filter { st.devices[$0]?.active == true }
                    guard !ids.isEmpty else { throw SpaceError.invalid(L("already removed")) }
                    let r = try RegistryWriter(team: team, me: try self.me(), keys: self.keys).remove(devices: ids, state: st, current: try ring.key(st.epoch))
                    return (r.entry, r.key.epoch, r.envelopes)
                }
                removed = gone.map(\.id)
                members = try self.members(team)
            }
        }
        let ring = try keyring(team, state: st)
        // The address comes from the registry; the Mac's name, which has no consequence, from the server.
        let names = Dictionary(members.flatMap { m in m.devices.map { ($0.device.id, $0.name) } }, uniquingKeysWith: { a, _ in a })
        func row(_ d: RegistryDevice) -> TeamStatus.Device {
            TeamStatus.Device(id: d.id, account: d.account, email: st.emails[d.account], person: st.names[d.account], name: names[d.id],
                              admin: st.admins.contains(d.account), isMe: d.id == deviceID, fingerprint: d.fingerprint)
        }
        let pending = members.first { $0.account == accountID }?.devices.filter { st.devices[$0.device.id] == nil }.map { sd in
            TeamStatus.Device(id: sd.device.id, account: accountID, email: nil, person: nil, name: sd.name, admin: false, isMe: false, fingerprint: sd.device.fingerprint)
        } ?? []
        return TeamStatus(team: team, epoch: st.epoch, team_fingerprint: st.fingerprint, readable: ring.epochs,
                          recovery: st.recoveryKey != nil, admin: st.isAdmin(device: deviceID),
                          devices: st.activeDevices.map(row), to_confirm: pending, refused_keys: ring.refused, removed: removed)
    }
}
