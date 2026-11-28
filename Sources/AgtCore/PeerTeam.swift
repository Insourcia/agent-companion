import CryptoKit
import Foundation

// Peer-to-peer team: no server, the team's signed registry
// is copied to each member. The transport is the Go node (`node/`), driven by the daemon. Here is what depends
// on neither the network nor the daemon: the invitation link, what the two Macs exchange on joining, and the team
// state as this Mac keeps it. The registry, attestations and epoch keys are the space's
// (`EspaceCrypto`): the only changes are the address, replaced by a display name, and the node's peer ID,
// registered with each device.

/// Invitation link of a peer-to-peer team, sent by direct message:
///
/// `agentcompanion://rejoindre?pair=…&invitation=…&code=…&expire=…&relais=…&equipe=…&de=…`
///
/// - `pair`: peer ID of the inviter's node, `relais`: addresses of its relays, through which the joiner reaches it,
/// - `invitation` and `code`: slot and single-use secret of the pairing (SPAKE2: the code never goes over
///   the network, and a relay seeing the exchange go by learns nothing from it);
/// - `expire`: end of validity (seconds since 1970), which the inviting Mac enforces on its side;
/// - `equipe` and `de` are for display only: the actual team is the one in the handed-over registry, attested with the code.
public struct PeerInvitationLink: Equatable, Sendable {
    public var peer: String
    public var relays: [String]
    public var invitation: String
    public var code: String
    /// End of validity, in milliseconds.
    public var expire: Int64
    public var team: String?
    public var inviter: String?

    public init(peer: String, relays: [String], invitation: String, code: String, expire: Int64, team: String? = nil, inviter: String? = nil) {
        self.peer = peer; self.relays = relays; self.invitation = invitation; self.code = code; self.expire = expire
        self.team = team; self.inviter = inviter
    }

    public var url: String {
        var c = URLComponents()
        c.scheme = InvitationLink.scheme
        c.host = InvitationLink.host
        var items = [URLQueryItem(name: "pair", value: peer), URLQueryItem(name: "invitation", value: invitation),
                     URLQueryItem(name: "code", value: code), URLQueryItem(name: "expire", value: String(expire / 1000))]
        if let team, !team.isEmpty { items.append(URLQueryItem(name: "equipe", value: team)) }
        if let inviter, !inviter.isEmpty { items.append(URLQueryItem(name: "de", value: inviter)) }
        items += relays.map { URLQueryItem(name: "relais", value: $0) }
        c.queryItems = items
        c.percentEncodedQuery = c.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B").replacingOccurrences(of: "@", with: "%40")
        return c.string ?? ""
    }

    /// Reads a link pasted as is or in the middle of a message. Nil if there is none, if it is a space link (with
    /// a server), or if a field is missing or malformed.
    public init?(text: String) {
        guard let start = text.range(of: InvitationLink.scheme + "://", options: .caseInsensitive) else { return nil }
        let raw = String(text[start.lowerBound...].prefix { !$0.isWhitespace && $0 != ">" && $0 != "\"" && $0 != "'" && $0 != ")" })
        guard let c = URLComponents(string: raw), c.scheme?.lowercased() == InvitationLink.scheme,
              InvitationLink.acceptedHosts.contains(c.host?.lowercased() ?? "") else { return nil }
        var q: [String: String] = [:]
        var relays: [String] = []
        for item in c.queryItems ?? [] {
            guard let v = item.value?.trimmingCharacters(in: .whitespaces) else { continue }
            if item.name == "relais" { relays.append(v) } else { q[item.name] = v }
        }
        guard q["serveur"] == nil, let peer = q["pair"], SpaceCode.isIdentifier(peer), peer.count >= 40,
              let inv = q["invitation"], PeerTeam.isPlate(inv),
              let code = q["code"], (try? InvitationSecret(code: code)) != nil,
              let exp = q["expire"].flatMap(Int64.init), exp > 0,
              relays.count <= 12, relays.allSatisfy(PeerTeam.isRelayAddress) else { return nil }
        self.init(peer: peer, relays: relays, invitation: inv, code: code, expire: exp * 1000,
                  team: q["equipe"].map { String($0.prefix(80)) }, inviter: q["de"].map { String($0.prefix(80)) })
    }

    public func expired(now: Int64 = nowMs()) -> Bool { now >= expire }

    /// Addresses at which to reach the inviter: each relay in the link, then the circuit to its node.
    public var circuitAddresses: [String] { relays.map { "\($0)/p2p-circuit/p2p/\(peer)" } }
}

/// Identity of this Mac in peer-to-peer teams: device and person identifiers (randomly generated, these
/// are not server accounts) and display name chosen by the person.
public struct PeerIdentity: Codable, Sendable, Equatable {
    enum CodingKeys: String, CodingKey { case device = "appareil", account = "compte", name = "nom" }
    public var device: String
    public var account: String
    public var name: String

    public init(device: String, account: String, name: String) { self.device = device; self.account = account; self.name = name }

    public static func generate(name: String) -> PeerIdentity {
        PeerIdentity(device: "a_" + SpaceCode.randomID().prefix(20), account: "c_" + SpaceCode.randomID().prefix(20), name: name)
    }

    /// What this Mac registers in the registry: its keys and its node's peer ID.
    public func device(keys: DeviceKeys, peer: String) throws -> RegistryDevice {
        var d = try keys.registryDevice(id: device, account: account)
        d.peer = peer
        return d
    }
}

/// Link created by this Mac. The secret is not here: it stays in the keychain, under `PeerTeam.secretName`.
public struct PeerInvitation: Codable, Sendable, Equatable {
    enum CodingKeys: String, CodingKey { case id, invitee = "pour", created = "cree", expire, state = "etat", arrival_name = "arrive_nom", arrival_device = "arrive_appareil", arrival_at = "arrive_le" }
    public enum State: String, Codable, Sendable { case open = "ouverte", used = "utilisee", cancelled = "annulee" }
    public var id: String
    /// For whom (the inviter's reminder, never verified).
    public var invitee: String?
    public var created: Int64
    public var expire: Int64
    public var state: State
    /// Arrival: name chosen by the person, registered device, date.
    public var arrival_name: String?
    public var arrival_device: String?
    public var arrival_at: Int64?

    public func open(now: Int64 = nowMs()) -> Bool { state == .open && now < expire }
}

/// Peer-to-peer team as this Mac keeps it: the whole registry (it exists nowhere else), the pinned
/// creation, its epoch envelopes, and the links it created.
public struct PeerLocalTeam: Codable, Sendable, Equatable {
    enum CodingKeys: String, CodingKey { case id, name = "nom", created = "cree", anchor = "ancre", entries = "entrees", envelopes = "enveloppes", macs, invitations, to_deliver = "a_remettre", lost, conflicts }
    public var id: String
    public var name: String
    public var created: Int64
    /// Hash of the creation entry: every registry read back must start from it.
    public var anchor: String
    public var entries: [RegistryRecord]
    /// Epoch → envelope of the key, sealed for this Mac.
    public var envelopes: [String: String]
    /// Device → Mac name, for display only (unsigned).
    public var macs: [String: String]
    public var invitations: [PeerInvitation]
    /// Device → epoch → envelope this Mac sealed for it and must hand over to it (new epoch after a
    /// removal), or that it received from another member and relays (`PeerTeamSync`).
    public var to_deliver: [String: [String: String]]
    /// Entries this Mac signed and lost in a fork between admins, to sign again on top of the winning chain.
    public var lost: [RegistryRecord]? = nil
    /// Conflicts between admins, shown until dismissed.
    public var conflicts: [PeerConflict]? = nil
}

/// What the joining machine hands over, encrypted by the pairing: its public keys and its name.
public struct PeerArrivalRequest: Codable, Sendable, Equatable {
    enum CodingKeys: String, CodingKey { case v, device = "appareil", name = "nom", mac }
    public var v = 1
    public var device: RegistryDevice
    public var name: String
    public var mac: String

    public init(device: RegistryDevice, name: String, mac: String) { self.device = device; self.name = name; self.mac = mac }
}

/// What the inviting machine hands back: the team registry, the joiner already registered (with
/// the link's attestation), and the current epoch's key enveloped for it.
public struct PeerArrivalGrant: Codable, Sendable, Equatable {
    enum CodingKeys: String, CodingKey { case v, team = "equipe", name = "nom", created = "cree", entries = "entrees", envelopes = "enveloppes", macs }
    public var v = 1
    public var team: String
    public var name: String
    public var created: Int64
    public var entries: [RegistryRecord]
    public var envelopes: [String: String]
    public var macs: [String: String]
}

public enum PeerTeam {
    /// Key of peer-to-peer teams where the app and the daemon store teams by server (keychain, Team pane).
    public static let server = "pair-a-pair"
    /// Default link lifetime, in days.
    public static let linkDays = 7
    public static let linkDaysMax = 30

    /// Invitation slot: what the node accepts (a-z, 0-9, "-", 4 to 64 characters).
    public static func isPlate(_ s: String) -> Bool {
        (4...64).contains(s.count) && s.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    /// Relay address of a link: a multiaddr ending in `/p2p/<identifiant>`, without a circuit.
    public static func isRelayAddress(_ s: String) -> Bool {
        guard s.hasPrefix("/"), s.count <= 200, !s.contains("p2p-circuit"), let r = s.range(of: "/p2p/", options: .backwards) else { return false }
        let id = s[r.upperBound...]
        return SpaceCode.isIdentifier(String(id)) && s.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
    }

    /// Keychain name of a link's secret.
    public static func secretName(team: String, invitation: String) -> String { "lien \(team) \(invitation)" }

    // MARK: Creation

    public static func create(name: String, identity: PeerIdentity, keys: DeviceKeys, peer: String, mac: String,
                              now: Int64 = nowMs()) throws -> PeerLocalTeam {
        guard let teamName = SpaceCode.normalizedName(name) else { throw SpaceCryptoError.format(L("invalid team name")) }
        let id = "p_" + SpaceCode.randomID().prefix(24)
        let me = try identity.device(keys: keys, peer: peer)
        let c = try RegistryWriter(team: id, me: me, keys: keys).creation(name: identity.name)
        let team = PeerLocalTeam(id: id, name: teamName, created: now, anchor: c.entry.digest, entries: [c.entry.record(device: me.id)],
                                 envelopes: ["1": c.envelopes[me.id]!], macs: [me.id: mac], invitations: [], to_deliver: [:])
        _ = try state(team)
        return team
    }

    // MARK: Lecture

    /// Replays the stored registry, from the pinned creation.
    public static func state(_ team: PeerLocalTeam) throws -> TeamState {
        try TeamState.replay(team.entries, team: team.id, anchor: team.anchor)
    }

    public static func keyring(_ team: PeerLocalTeam, state: TeamState, identity: PeerIdentity, keys: DeviceKeys) throws -> TeamKeyring {
        var env: [Int: String] = [:]
        for (k, v) in team.envelopes { if let e = Int(k) { env[e] = v } }
        return try TeamKeyring(state: state, envelopes: env, recipientID: identity.device, recipient: keys)
    }

    /// Peer IDs the node must admit: the team's active devices, except this Mac.
    public static func peers(_ team: PeerLocalTeam, identity: PeerIdentity) -> [String] {
        guard let st = try? state(team) else { return [] }
        return st.activeDevices.filter { $0.id != identity.device }.compactMap(\.peer)
    }

    /// Verified state, in the form the app reads for a space team (`space.team.status`).
    public static func status(_ team: PeerLocalTeam, identity: PeerIdentity, keys: DeviceKeys) throws -> TeamStatus {
        let st = try state(team)
        let ring = try keyring(team, state: st, identity: identity, keys: keys)
        let devices = st.activeDevices.map { d in
            TeamStatus.Device(id: d.id, account: d.account, email: st.emails[d.account], person: st.names[d.account], name: team.macs[d.id],
                              admin: st.admins.contains(d.account), isMe: d.id == identity.device, fingerprint: d.fingerprint)
        }
        return TeamStatus(team: team.id, epoch: st.epoch, team_fingerprint: st.fingerprint, readable: ring.epochs,
                          recovery: st.recoveryKey != nil, admin: st.isAdmin(device: identity.device), devices: devices,
                          to_confirm: [], refused_keys: ring.refused, removed: [])
    }

    /// Links still open, in the form of a space's invitations.
    public static func pendingInvitations(_ team: PeerLocalTeam, now: Int64 = nowMs()) -> [PendingInvitation] {
        team.invitations.filter { $0.open(now: now) }.map {
            PendingInvitation(id: $0.id, email: $0.invitee ?? "", expire: $0.expire, status: .pending, isMine: false)
        }
    }

    // MARK: Invitation

    /// New link: the invitation is recorded in the team, the secret returned for the keychain. Reserved to admins
    /// (the registry only accepts another account's device when signed by an admin).
    public static func invite(_ team: inout PeerLocalTeam, identity: PeerIdentity, for label: String?, days: Int = linkDays,
                              now: Int64 = nowMs()) throws -> (PeerInvitation, InvitationSecret) {
        let st = try state(team)
        guard st.isAdmin(device: identity.device) else { throw SpaceCryptoError.registry(L("only a team admin can invite")) }
        let d = min(max(days, 1), linkDaysMax)
        let inv = PeerInvitation(id: String(SpaceCode.randomID().prefix(16)), invitee: label.flatMap(SpaceCode.normalizedName),
                                 created: now, expire: now + Int64(d) * 86_400_000, state: .open)
        team.invitations.removeAll { !$0.open(now: now) && now - $0.expire > 30 * 86_400_000 }
        team.invitations.append(inv)
        return (inv, InvitationSecret.generate())
    }

    /// Inviter's side, on arrival through link `invitation`: checks what the joiner hands over, registers it in the registry
    /// (with the link's attestation and the current key enveloped for it), consumes the link and returns the payload to hand
    /// back. `peer` is the peer ID authenticated by the channel, not the one the joiner declares.
    public static func admit(_ team: inout PeerLocalTeam, request raw: Data, peer: String, invitation: String, secret: InvitationSecret,
                             identity: PeerIdentity, keys: DeviceKeys, now: Int64 = nowMs()) throws -> (grant: Data, arrived: PeerArrivalRequest) {
        guard let i = team.invitations.firstIndex(where: { $0.id == invitation }), team.invitations[i].open(now: now) else {
            throw SpaceCryptoError.registry(L("link already used, cancelled or expired"))
        }
        guard let req = try? JSONDecoder().decode(PeerArrivalRequest.self, from: raw), req.v == 1 else {
            throw SpaceCryptoError.format(L("unreadable join request"))
        }
        let dev = req.device
        guard dev.wellFormed, dev.peer == peer else { throw SpaceCryptoError.format(L("the device presented does not match the connected machine")) }
        guard let name = SpaceCode.normalizedName(req.name) else { throw SpaceCryptoError.format(L("invalid display name")) }
        let st = try state(team)
        guard st.devices[dev.id] == nil, st.label(account: dev.account) == nil else {
            throw SpaceCryptoError.registry(L("this device or this person is already in the team"))
        }
        guard !st.activeDevices.contains(where: { $0.peer == peer }) else { throw SpaceCryptoError.registry(L("this node is already in the team")) }
        guard let me = st.devices[identity.device]?.device, st.isAdmin(device: identity.device) else {
            throw SpaceCryptoError.registry(L("only a team admin can let someone in"))
        }
        let ring = try keyring(team, state: st, identity: identity, keys: keys)
        let r = try RegistryWriter(team: team.id, me: me, keys: keys)
            .add([dev], names: [dev.account: name], state: st, current: try ring.key(st.epoch), invitation: (invitation, secret))
        var next = team
        next.entries.append(r.entry.record(device: identity.device))
        _ = try state(next)
        next.macs[dev.id] = SpaceCode.normalizedName(req.mac) ?? dev.id
        next.invitations[i].state = .used
        next.invitations[i].arrival_name = name
        next.invitations[i].arrival_device = dev.id
        next.invitations[i].arrival_at = now
        let grant = PeerArrivalGrant(team: team.id, name: team.name, created: team.created, entries: next.entries,
                                     envelopes: [String(st.epoch): r.envelopes[dev.id]!], macs: next.macs)
        team = next
        var arrived = req
        arrived.name = name
        return (try JSONEncoder().encode(grant), arrived)
    }

    /// Joiner's side: checks the handed-over registry (this Mac is registered in it as it presented itself, the attestation
    /// matches the link's code, the inviter is a member) and returns the team to keep, with the creation pinned.
    public static func accept(grant raw: Data, link: PeerInvitationLink, identity: PeerIdentity, keys: DeviceKeys,
                              peer: String) throws -> PeerLocalTeam {
        guard let g = try? JSONDecoder().decode(PeerArrivalGrant.self, from: raw), g.v == 1, SpaceCode.isIdentifier(g.team) else {
            throw SpaceCryptoError.format(L("unreadable join response"))
        }
        let st = try TeamState.replay(g.entries, team: g.team)
        let me = try identity.device(keys: keys, peer: peer)
        guard let mine = st.devices[me.id], mine.active, mine.device == me else {
            throw SpaceCryptoError.registry(L("this Mac is not in the registry handed over, or not with its keys"))
        }
        guard st.checkAttestation(invitation: link.invitation, secret: try InvitationSecret(code: link.code), device: me) else {
            throw SpaceCryptoError.registry(L("the registry attestation does not match the link: registry refused"))
        }
        guard st.activeDevices.contains(where: { $0.peer == link.peer }) else {
            throw SpaceCryptoError.registry(L("the inviting machine is not in the registry handed over"))
        }
        let team = PeerLocalTeam(id: g.team, name: SpaceCode.normalizedName(g.name) ?? g.team, created: g.created, anchor: st.genesis,
                                 entries: g.entries, envelopes: g.envelopes, macs: g.macs.filter { st.devices[$0.key] != nil },
                                 invitations: [], to_deliver: [:])
        let ring = try keyring(team, state: st, identity: identity, keys: keys)
        guard ring.latest?.epoch == st.epoch else { throw SpaceCryptoError.crypto(L("the team key handed over does not open on this Mac")) }
        return team
    }

    // MARK: Retrait

    /// Removes a person (all their Macs): new epoch, enveloped for each remaining device. This Mac keeps
    /// its own envelope and records the others', to hand over to them.
    public static func remove(_ team: inout PeerLocalTeam, account: String, identity: PeerIdentity, keys: DeviceKeys) throws {
        let st = try state(team)
        guard let me = st.devices[identity.device]?.device, st.isAdmin(device: identity.device) else {
            throw SpaceCryptoError.registry(L("only an admin can remove a member"))
        }
        guard account != identity.account else { throw SpaceCryptoError.registry(L("an admin cannot remove themselves from the team")) }
        guard st.activeAccounts.contains(account) else { throw SpaceCryptoError.registry(L("unknown person, or already removed")) }
        let ring = try keyring(team, state: st, identity: identity, keys: keys)
        let r = try RegistryWriter(team: team.id, me: me, keys: keys).remove(accounts: [account], state: st, current: try ring.key(st.epoch))
        var next = team
        next.entries.append(r.entry.record(device: identity.device))
        let after = try state(next)
        let epoch = String(r.key.epoch)
        for (dev, env) in r.envelopes {
            if dev == identity.device { next.envelopes[epoch] = env } else { next.to_deliver[dev, default: [:]][epoch] = env }
        }
        for gone in st.activeDevices where after.devices[gone.id]?.active == false { next.to_deliver[gone.id] = nil }
        team = next
    }
}
