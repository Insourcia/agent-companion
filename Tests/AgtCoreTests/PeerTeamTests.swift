@testable import AgtCore
import Foundation
import Testing

/// Peer-to-peer team: invitation link, joining (what the two Macs exchange through node pairing),
/// registry copied to each member, removal. The node is out of play here: its test is in `node/`.
@Suite struct PeerTeamTests {
    static let peerA = "12D3KooWNw8dbf2pxRWQd1mjZhAGHE83sU9vC7yjjpyfXMQC7Fqa"
    static let peerB = "12D3KooWEMME5qaGcncuZJkc57fzN6vAf7C9AJR7MtTR218jtykq"
    static let relay = "/dns4/relay.agentcompanion.app/udp/443/quic-v1/p2p/12D3KooWHriTZsJadiPQKTRfWZuMMMHSJ1w65dk6M1kTR7yB9wW5"

    struct Mac {
        let identity: PeerIdentity
        let keys: DeviceKeys
        let peer: String
    }

    static func mac(_ name: String, _ peer: String) throws -> Mac {
        Mac(identity: .generate(name: name), keys: try DeviceKeys.generate(preferEnclave: false), peer: peer)
    }

    /// Camille creates the team and invites Éloïse, who joins through the link.
    static func arrival() throws -> (team: PeerLocalTeam, joined: PeerLocalTeam, admin: Mac, guest: Mac, link: PeerInvitationLink) {
        let admin = try mac("Camille", peerA), guest = try mac("Éloïse Martin", peerB)
        var team = try PeerTeam.create(name: "Acme", identity: admin.identity, keys: admin.keys, peer: admin.peer, mac: "MacBook Pro")
        let (inv, secret) = try PeerTeam.invite(&team, identity: admin.identity, for: "Éloïse")
        let link = PeerInvitationLink(peer: admin.peer, relays: [relay], invitation: inv.id, code: secret.code, expire: inv.expire,
                                      team: team.name, inviter: admin.identity.name)
        let request = try JSONEncoder().encode(PeerArrivalRequest(device: try guest.identity.device(keys: guest.keys, peer: guest.peer),
                                                                  name: "  Éloïse   Martin ", mac: "MacBook Air"))
        let r = try PeerTeam.admit(&team, request: request, peer: guest.peer, invitation: inv.id, secret: secret,
                                   identity: admin.identity, keys: admin.keys)
        #expect(r.arrived.name == "Éloïse Martin")
        let joined = try PeerTeam.accept(grant: r.grant, link: link, identity: guest.identity, keys: guest.keys, peer: guest.peer)
        return (team, joined, admin, guest, link)
    }

    @Test func linkRoundTrip() throws {
        let l = PeerInvitationLink(peer: Self.peerA, relays: [Self.relay, "/dns4/relay.agentcompanion.app/tcp/443/p2p/12D3KooWHriTZsJadiPQKTRfWZuMMMHSJ1w65dk6M1kTR7yB9wW5"],
                                   invitation: "0f3a9c2e7b1d4a55", code: InvitationSecret.generate().code, expire: 1_796_000_000_000,
                                   team: "Acme & Co", inviter: "Camille+test@x")
        let read = PeerInvitationLink(text: "Voici le lien : \(l.url) à ouvrir sur ton Mac")
        #expect(read == l)
        #expect(read?.circuitAddresses.first == Self.relay + "/p2p-circuit/p2p/" + Self.peerA)
        #expect(InvitationLink(text: l.url) == nil)
        let space = InvitationLink(server: "https://equipe.acme.ts.net", invitation: "i_1", code: InvitationSecret.generate().code, email: "a@b.fr").url
        #expect(PeerInvitationLink(text: space) == nil)
        var bad = l; bad.relays = ["/dns4/x/p2p/\(Self.peerA)/p2p-circuit"]
        #expect(PeerInvitationLink(text: bad.url) == nil)
        #expect(l.expired(now: 1_796_000_000_000) && !l.expired(now: 1_795_999_999_999))
        #expect(l.url.hasPrefix("agentcompanion://rejoindre?"))
        #expect(PeerInvitationLink(text: l.url.replacingOccurrences(of: "://rejoindre?", with: "://join?")) == l)
    }

    @Test func arrivalCopiesTheSignedRegistry() throws {
        let (team, joined, admin, guest, _) = try Self.arrival()
        #expect(joined.id == team.id && joined.anchor == team.anchor && joined.entries == team.entries)
        #expect(joined.name == "Acme")
        let a = try PeerTeam.status(team, identity: admin.identity, keys: admin.keys)
        let b = try PeerTeam.status(joined, identity: guest.identity, keys: guest.keys)
        #expect(a.team_fingerprint == b.team_fingerprint && a.admin && !b.admin)
        #expect(Set(b.devices.compactMap(\.person)) == ["Camille", "Éloïse Martin"])
        #expect(b.devices.first { $0.isMe }?.name == "MacBook Air")
        #expect(b.readable == [1])
        #expect(PeerTeam.peers(team, identity: admin.identity) == [Self.peerB])
        #expect(PeerTeam.peers(joined, identity: guest.identity) == [Self.peerA])
        #expect(team.invitations.first?.state == .used && team.invitations.first?.arrival_name == "Éloïse Martin")
        #expect(PeerTeam.pendingInvitations(team).isEmpty)
        // The name goes as base64 in the signed body: the registry stays ASCII.
        let st = try PeerTeam.state(joined)
        #expect(st.names[guest.identity.account] == "Éloïse Martin" && st.emails.isEmpty)
        #expect(st.handles[guest.identity.account] != nil)
    }

    @Test func linkServesOnce() throws {
        let admin = try Self.mac("Camille", Self.peerA), guest = try Self.mac("Éloïse", Self.peerB)
        var team = try PeerTeam.create(name: "Acme", identity: admin.identity, keys: admin.keys, peer: admin.peer, mac: "Mac")
        let (inv, secret) = try PeerTeam.invite(&team, identity: admin.identity, for: nil)
        let req = try JSONEncoder().encode(PeerArrivalRequest(device: try guest.identity.device(keys: guest.keys, peer: guest.peer), name: "Éloïse", mac: "Mac"))
        _ = try PeerTeam.admit(&team, request: req, peer: guest.peer, invitation: inv.id, secret: secret, identity: admin.identity, keys: admin.keys)
        let other = try Self.mac("Intrus", "12D3KooWQ6Pwt9MuiEPoakhZKprbZs5hCyDPZRUynhdGdBHup3m2")
        let req2 = try JSONEncoder().encode(PeerArrivalRequest(device: try other.identity.device(keys: other.keys, peer: other.peer), name: "Intrus", mac: "Mac"))
        #expect(throws: SpaceCryptoError.self) {
            try PeerTeam.admit(&team, request: req2, peer: other.peer, invitation: inv.id, secret: secret, identity: admin.identity, keys: admin.keys)
        }
    }

    @Test func expiredOrCancelledLinkRefused() throws {
        let admin = try Self.mac("Camille", Self.peerA), guest = try Self.mac("Éloïse", Self.peerB)
        var team = try PeerTeam.create(name: "Acme", identity: admin.identity, keys: admin.keys, peer: admin.peer, mac: "Mac")
        let (inv, secret) = try PeerTeam.invite(&team, identity: admin.identity, for: nil, days: 7, now: 1_000)
        let req = try JSONEncoder().encode(PeerArrivalRequest(device: try guest.identity.device(keys: guest.keys, peer: guest.peer), name: "Éloïse", mac: "Mac"))
        #expect(throws: SpaceCryptoError.self) {
            try PeerTeam.admit(&team, request: req, peer: guest.peer, invitation: inv.id, secret: secret, identity: admin.identity,
                               keys: admin.keys, now: 1_000 + 7 * 86_400_000)
        }
        team.invitations[0].state = .cancelled
        #expect(throws: SpaceCryptoError.self) {
            try PeerTeam.admit(&team, request: req, peer: guest.peer, invitation: inv.id, secret: secret, identity: admin.identity, keys: admin.keys, now: 2_000)
        }
    }

    /// The presented device must be the channel's: a joiner cannot get someone else's node admitted.
    @Test func peerMustMatchTheChannel() throws {
        let admin = try Self.mac("Camille", Self.peerA), guest = try Self.mac("Éloïse", Self.peerB)
        var team = try PeerTeam.create(name: "Acme", identity: admin.identity, keys: admin.keys, peer: admin.peer, mac: "Mac")
        let (inv, secret) = try PeerTeam.invite(&team, identity: admin.identity, for: nil)
        let req = try JSONEncoder().encode(PeerArrivalRequest(device: try guest.identity.device(keys: guest.keys, peer: guest.peer), name: "Éloïse", mac: "Mac"))
        #expect(throws: SpaceCryptoError.self) {
            try PeerTeam.admit(&team, request: req, peer: "12D3KooWQ6Pwt9MuiEPoakhZKprbZs5hCyDPZRUynhdGdBHup3m2", invitation: inv.id,
                               secret: secret, identity: admin.identity, keys: admin.keys)
        }
        #expect(team.invitations[0].open())
    }

    /// A registry handed over without the link's attestation (forged by someone other than the link's creator) is rejected.
    @Test func grantNeedsTheLinkAttestation() throws {
        let (team, _, admin, guest, link) = try Self.arrival()
        let grant = try JSONEncoder().encode(PeerArrivalGrant(team: team.id, name: team.name, created: team.created, entries: team.entries,
                                                              envelopes: [:], macs: [:]))
        var other = link
        other.code = InvitationSecret.generate().code
        #expect(throws: SpaceCryptoError.self) {
            try PeerTeam.accept(grant: grant, link: other, identity: guest.identity, keys: guest.keys, peer: guest.peer)
        }
        var elsewhere = link
        elsewhere.peer = "12D3KooWQ6Pwt9MuiEPoakhZKprbZs5hCyDPZRUynhdGdBHup3m2"
        #expect(throws: SpaceCryptoError.self) {
            try PeerTeam.accept(grant: grant, link: elsewhere, identity: guest.identity, keys: guest.keys, peer: guest.peer)
        }
        _ = admin
    }

    @Test func onlyAdminsInvite() throws {
        let (_, joined, _, guest, _) = try Self.arrival()
        var t = joined
        #expect(throws: SpaceCryptoError.self) { try PeerTeam.invite(&t, identity: guest.identity, for: nil) }
    }

    /// Removal: new epoch, the removed member does not have it, the remaining members' envelopes wait to be delivered.
    @Test func removalOpensAnEpoch() throws {
        var (team, _, admin, guest, _) = try Self.arrival()
        try PeerTeam.remove(&team, account: guest.identity.account, identity: admin.identity, keys: admin.keys)
        let st = try PeerTeam.status(team, identity: admin.identity, keys: admin.keys)
        #expect(st.epoch == 2 && st.readable == [1, 2])
        #expect(st.devices.map(\.isMe) == [true])
        #expect(PeerTeam.peers(team, identity: admin.identity).isEmpty)
        #expect(team.to_deliver.isEmpty)
        #expect(throws: SpaceCryptoError.self) {
            try PeerTeam.remove(&team, account: admin.identity.account, identity: admin.identity, keys: admin.keys)
        }
    }

    @Test func names() {
        #expect(SpaceCode.normalizedName("  Jean\t Dupont ") == "Jean Dupont")
        #expect(SpaceCode.normalizedName("   ") == nil)
        #expect(SpaceCode.normalizedName(String(repeating: "a", count: 61)) == nil)
        #expect(SpaceCode.normalizedName("a\u{0007}b") == nil)
        let r = SpaceCode.registryName("Zoé")!
        #expect(SpaceCode.isRegistryBody(Data(r.utf8)) && SpaceCode.name(fromRegistry: r) == "Zoé")
        #expect(SpaceCode.name(fromRegistry: Data(" Zoé".utf8).base64EncodedString()) == nil)
    }
}
