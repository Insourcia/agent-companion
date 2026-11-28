@testable import AgtCore
import Foundation
import Testing

/// Équipe en pair à pair : lien d'invitation, arrivée (ce que s'échangent les deux Mac par l'appariement du nœud),
/// registre copié chez chaque membre, retrait. Le nœud est hors jeu ici : son essai est dans `node/`.
@Suite struct PairTeamTests {
    static let pairA = "12D3KooWNw8dbf2pxRWQd1mjZhAGHE83sU9vC7yjjpyfXMQC7Fqa"
    static let pairB = "12D3KooWEMME5qaGcncuZJkc57fzN6vAf7C9AJR7MtTR218jtykq"
    static let relay = "/dns4/relay.agentcompanion.app/udp/443/quic-v1/p2p/12D3KooWHriTZsJadiPQKTRfWZuMMMHSJ1w65dk6M1kTR7yB9wW5"

    struct Mac {
        let identity: PairIdentity
        let keys: DeviceKeys
        let pair: String
    }

    static func mac(_ name: String, _ pair: String) throws -> Mac {
        Mac(identity: .generate(name: name), keys: try DeviceKeys.generate(preferEnclave: false), pair: pair)
    }

    /// Camille crée l'équipe, invite Éloïse, qui arrive par le lien.
    static func arrival() throws -> (team: PairLocalTeam, joined: PairLocalTeam, admin: Mac, guest: Mac, link: PairInvitationLink) {
        let admin = try mac("Camille", pairA), guest = try mac("Éloïse Martin", pairB)
        var team = try PairTeam.create(name: "Acme", identity: admin.identity, keys: admin.keys, pair: admin.pair, mac: "MacBook Pro")
        let (inv, secret) = try PairTeam.invite(&team, identity: admin.identity, for: "Éloïse")
        let link = PairInvitationLink(pair: admin.pair, relays: [relay], invitation: inv.id, code: secret.code, expire: inv.expire,
                                      team: team.nom, inviter: admin.identity.nom)
        let request = try JSONEncoder().encode(PairArrivalRequest(appareil: try guest.identity.device(keys: guest.keys, pair: guest.pair),
                                                                  nom: "  Éloïse   Martin ", mac: "MacBook Air"))
        let r = try PairTeam.admit(&team, request: request, peer: guest.pair, invitation: inv.id, secret: secret,
                                   identity: admin.identity, keys: admin.keys)
        #expect(r.arrived.nom == "Éloïse Martin")
        let joined = try PairTeam.accept(grant: r.grant, link: link, identity: guest.identity, keys: guest.keys, pair: guest.pair)
        return (team, joined, admin, guest, link)
    }

    @Test func linkRoundTrip() throws {
        let l = PairInvitationLink(pair: Self.pairA, relays: [Self.relay, "/dns4/relay.agentcompanion.app/tcp/443/p2p/12D3KooWHriTZsJadiPQKTRfWZuMMMHSJ1w65dk6M1kTR7yB9wW5"],
                                   invitation: "0f3a9c2e7b1d4a55", code: InvitationSecret.generate().code, expire: 1_796_000_000_000,
                                   team: "Acme & Co", inviter: "Camille+test@x")
        let read = PairInvitationLink(text: "Voici le lien : \(l.url) à ouvrir sur ton Mac")
        #expect(read == l)
        #expect(read?.circuitAddresses.first == Self.relay + "/p2p-circuit/p2p/" + Self.pairA)
        #expect(InvitationLink(text: l.url) == nil)
        let espace = InvitationLink(server: "https://equipe.acme.ts.net", invitation: "i_1", code: InvitationSecret.generate().code, email: "a@b.fr").url
        #expect(PairInvitationLink(text: espace) == nil)
        var bad = l; bad.relays = ["/dns4/x/p2p/\(Self.pairA)/p2p-circuit"]
        #expect(PairInvitationLink(text: bad.url) == nil)
        #expect(l.expired(now: 1_796_000_000_000) && !l.expired(now: 1_795_999_999_999))
    }

    @Test func arrivalCopiesTheSignedRegistry() throws {
        let (team, joined, admin, guest, _) = try Self.arrival()
        #expect(joined.id == team.id && joined.ancre == team.ancre && joined.entrees == team.entrees)
        #expect(joined.nom == "Acme")
        let a = try PairTeam.status(team, identity: admin.identity, keys: admin.keys)
        let b = try PairTeam.status(joined, identity: guest.identity, keys: guest.keys)
        #expect(a.empreinte_equipe == b.empreinte_equipe && a.admin && !b.admin)
        #expect(Set(b.appareils.compactMap(\.personne)) == ["Camille", "Éloïse Martin"])
        #expect(b.appareils.first { $0.moi }?.nom == "MacBook Air")
        #expect(b.lisibles == [1])
        #expect(PairTeam.peers(team, identity: admin.identity) == [Self.pairB])
        #expect(PairTeam.peers(joined, identity: guest.identity) == [Self.pairA])
        #expect(team.invitations.first?.etat == .utilisee && team.invitations.first?.arrive_nom == "Éloïse Martin")
        #expect(PairTeam.pendingInvitations(team).isEmpty)
        // Le nom passe en base64 dans le corps signé : le registre reste en ASCII.
        let st = try PairTeam.state(joined)
        #expect(st.names[guest.identity.compte] == "Éloïse Martin" && st.emails.isEmpty)
        #expect(st.handles[guest.identity.compte] != nil)
    }

    @Test func linkServesOnce() throws {
        let admin = try Self.mac("Camille", Self.pairA), guest = try Self.mac("Éloïse", Self.pairB)
        var team = try PairTeam.create(name: "Acme", identity: admin.identity, keys: admin.keys, pair: admin.pair, mac: "Mac")
        let (inv, secret) = try PairTeam.invite(&team, identity: admin.identity, for: nil)
        let req = try JSONEncoder().encode(PairArrivalRequest(appareil: try guest.identity.device(keys: guest.keys, pair: guest.pair), nom: "Éloïse", mac: "Mac"))
        _ = try PairTeam.admit(&team, request: req, peer: guest.pair, invitation: inv.id, secret: secret, identity: admin.identity, keys: admin.keys)
        let other = try Self.mac("Intrus", "12D3KooWQ6Pwt9MuiEPoakhZKprbZs5hCyDPZRUynhdGdBHup3m2")
        let req2 = try JSONEncoder().encode(PairArrivalRequest(appareil: try other.identity.device(keys: other.keys, pair: other.pair), nom: "Intrus", mac: "Mac"))
        #expect(throws: EspaceCryptoError.self) {
            try PairTeam.admit(&team, request: req2, peer: other.pair, invitation: inv.id, secret: secret, identity: admin.identity, keys: admin.keys)
        }
    }

    @Test func expiredOrCancelledLinkRefused() throws {
        let admin = try Self.mac("Camille", Self.pairA), guest = try Self.mac("Éloïse", Self.pairB)
        var team = try PairTeam.create(name: "Acme", identity: admin.identity, keys: admin.keys, pair: admin.pair, mac: "Mac")
        let (inv, secret) = try PairTeam.invite(&team, identity: admin.identity, for: nil, days: 7, now: 1_000)
        let req = try JSONEncoder().encode(PairArrivalRequest(appareil: try guest.identity.device(keys: guest.keys, pair: guest.pair), nom: "Éloïse", mac: "Mac"))
        #expect(throws: EspaceCryptoError.self) {
            try PairTeam.admit(&team, request: req, peer: guest.pair, invitation: inv.id, secret: secret, identity: admin.identity,
                               keys: admin.keys, now: 1_000 + 7 * 86_400_000)
        }
        team.invitations[0].etat = .annulee
        #expect(throws: EspaceCryptoError.self) {
            try PairTeam.admit(&team, request: req, peer: guest.pair, invitation: inv.id, secret: secret, identity: admin.identity, keys: admin.keys, now: 2_000)
        }
    }

    /// L'appareil présenté doit être celui du canal : un arrivant ne fait pas admettre le nœud d'un autre.
    @Test func peerMustMatchTheChannel() throws {
        let admin = try Self.mac("Camille", Self.pairA), guest = try Self.mac("Éloïse", Self.pairB)
        var team = try PairTeam.create(name: "Acme", identity: admin.identity, keys: admin.keys, pair: admin.pair, mac: "Mac")
        let (inv, secret) = try PairTeam.invite(&team, identity: admin.identity, for: nil)
        let req = try JSONEncoder().encode(PairArrivalRequest(appareil: try guest.identity.device(keys: guest.keys, pair: guest.pair), nom: "Éloïse", mac: "Mac"))
        #expect(throws: EspaceCryptoError.self) {
            try PairTeam.admit(&team, request: req, peer: "12D3KooWQ6Pwt9MuiEPoakhZKprbZs5hCyDPZRUynhdGdBHup3m2", invitation: inv.id,
                               secret: secret, identity: admin.identity, keys: admin.keys)
        }
        #expect(team.invitations[0].open())
    }

    /// Un registre remis sans l'attestation du lien (fabriqué par un autre que qui a créé le lien) est refusé.
    @Test func grantNeedsTheLinkAttestation() throws {
        let (team, _, admin, guest, link) = try Self.arrival()
        let grant = try JSONEncoder().encode(PairArrivalGrant(equipe: team.id, nom: team.nom, cree: team.cree, entrees: team.entrees,
                                                              enveloppes: [:], macs: [:]))
        var other = link
        other.code = InvitationSecret.generate().code
        #expect(throws: EspaceCryptoError.self) {
            try PairTeam.accept(grant: grant, link: other, identity: guest.identity, keys: guest.keys, pair: guest.pair)
        }
        var elsewhere = link
        elsewhere.pair = "12D3KooWQ6Pwt9MuiEPoakhZKprbZs5hCyDPZRUynhdGdBHup3m2"
        #expect(throws: EspaceCryptoError.self) {
            try PairTeam.accept(grant: grant, link: elsewhere, identity: guest.identity, keys: guest.keys, pair: guest.pair)
        }
        _ = admin
    }

    @Test func onlyAdminsInvite() throws {
        let (_, joined, _, guest, _) = try Self.arrival()
        var t = joined
        #expect(throws: EspaceCryptoError.self) { try PairTeam.invite(&t, identity: guest.identity, for: nil) }
    }

    /// Retrait : nouvelle époque, le retiré ne l'a pas, les enveloppes des restants attendent d'être remises.
    @Test func removalOpensAnEpoch() throws {
        var (team, _, admin, guest, _) = try Self.arrival()
        try PairTeam.remove(&team, account: guest.identity.compte, identity: admin.identity, keys: admin.keys)
        let st = try PairTeam.status(team, identity: admin.identity, keys: admin.keys)
        #expect(st.epoque == 2 && st.lisibles == [1, 2])
        #expect(st.appareils.map(\.moi) == [true])
        #expect(PairTeam.peers(team, identity: admin.identity).isEmpty)
        #expect(team.a_remettre.isEmpty)
        #expect(throws: EspaceCryptoError.self) {
            try PairTeam.remove(&team, account: admin.identity.compte, identity: admin.identity, keys: admin.keys)
        }
    }

    @Test func names() {
        #expect(EspaceCode.normalizedName("  Jean\t Dupont ") == "Jean Dupont")
        #expect(EspaceCode.normalizedName("   ") == nil)
        #expect(EspaceCode.normalizedName(String(repeating: "a", count: 61)) == nil)
        #expect(EspaceCode.normalizedName("a\u{0007}b") == nil)
        let r = EspaceCode.registryName("Zoé")!
        #expect(EspaceCode.isRegistryBody(Data(r.utf8)) && EspaceCode.name(fromRegistry: r) == "Zoé")
        #expect(EspaceCode.name(fromRegistry: Data(" Zoé".utf8).base64EncodedString()) == nil)
    }
}
