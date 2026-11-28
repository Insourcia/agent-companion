import CryptoKit
import Foundation

// Équipe en pair à pair : pas de serveur, le registre signé de
// l'équipe est copié chez chaque membre. Le transport est le nœud Go (`node/`), piloté par le démon. Ici, ce qui ne
// dépend ni du réseau ni du démon : le lien d'invitation, ce que s'échangent les deux Mac à l'arrivée, et l'état de
// l'équipe tel que ce Mac le garde. Le registre, les attestations et les clés d'époque sont ceux de l'espace
// (`EspaceCrypto`) : seuls changent l'adresse, remplacée par un nom d'affichage, et l'identifiant de pair du nœud,
// inscrit avec chaque appareil.

/// Lien d'invitation d'une équipe en pair à pair, envoyé par message direct :
///
/// `agentcompanion://rejoindre?pair=…&invitation=…&code=…&expire=…&relais=…&equipe=…&de=…`
///
/// - `pair` : identifiant de pair du nœud de qui invite, `relais` : adresses de ses relais, d'où l'arrivant le joint,
/// - `invitation` et `code` : plaque et secret à usage unique de l'appariement (SPAKE2 : le code ne passe jamais sur
///   le réseau, et un relais qui verrait passer l'échange n'en tire rien) ;
/// - `expire` : fin de validité (secondes depuis 1970), que le Mac qui invite fait respecter de son côté ;
/// - `equipe` et `de` ne servent qu'à l'affichage : l'équipe réelle est celle du registre remis, attesté avec le code.
public struct PairInvitationLink: Equatable, Sendable {
    public var pair: String
    public var relays: [String]
    public var invitation: String
    public var code: String
    /// Fin de validité, en millisecondes.
    public var expire: Int64
    public var team: String?
    public var inviter: String?

    public init(pair: String, relays: [String], invitation: String, code: String, expire: Int64, team: String? = nil, inviter: String? = nil) {
        self.pair = pair; self.relays = relays; self.invitation = invitation; self.code = code; self.expire = expire
        self.team = team; self.inviter = inviter
    }

    public var url: String {
        var c = URLComponents()
        c.scheme = InvitationLink.scheme
        c.host = InvitationLink.host
        var items = [URLQueryItem(name: "pair", value: pair), URLQueryItem(name: "invitation", value: invitation),
                     URLQueryItem(name: "code", value: code), URLQueryItem(name: "expire", value: String(expire / 1000))]
        if let team, !team.isEmpty { items.append(URLQueryItem(name: "equipe", value: team)) }
        if let inviter, !inviter.isEmpty { items.append(URLQueryItem(name: "de", value: inviter)) }
        items += relays.map { URLQueryItem(name: "relais", value: $0) }
        c.queryItems = items
        c.percentEncodedQuery = c.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B").replacingOccurrences(of: "@", with: "%40")
        return c.string ?? ""
    }

    /// Lit un lien collé tel quel ou au milieu d'un message. Nil s'il n'y en a pas, si c'est un lien d'espace (avec
    /// un serveur), ou si un champ manque ou est mal formé.
    public init?(text: String) {
        guard let start = text.range(of: InvitationLink.scheme + "://", options: .caseInsensitive) else { return nil }
        let raw = String(text[start.lowerBound...].prefix { !$0.isWhitespace && $0 != ">" && $0 != "\"" && $0 != "'" && $0 != ")" })
        guard let c = URLComponents(string: raw), c.scheme?.lowercased() == InvitationLink.scheme,
              c.host?.lowercased() == InvitationLink.host else { return nil }
        var q: [String: String] = [:]
        var relays: [String] = []
        for item in c.queryItems ?? [] {
            guard let v = item.value?.trimmingCharacters(in: .whitespaces) else { continue }
            if item.name == "relais" { relays.append(v) } else { q[item.name] = v }
        }
        guard q["serveur"] == nil, let pair = q["pair"], EspaceCode.isIdentifier(pair), pair.count >= 40,
              let inv = q["invitation"], PairTeam.isPlate(inv),
              let code = q["code"], (try? InvitationSecret(code: code)) != nil,
              let exp = q["expire"].flatMap(Int64.init), exp > 0,
              relays.count <= 12, relays.allSatisfy(PairTeam.isRelayAddress) else { return nil }
        self.init(pair: pair, relays: relays, invitation: inv, code: code, expire: exp * 1000,
                  team: q["equipe"].map { String($0.prefix(80)) }, inviter: q["de"].map { String($0.prefix(80)) })
    }

    public func expired(now: Int64 = nowMs()) -> Bool { now >= expire }

    /// Adresses où joindre qui invite : chaque relais du lien, puis le circuit vers son nœud.
    public var circuitAddresses: [String] { relays.map { "\($0)/p2p-circuit/p2p/\(pair)" } }
}

/// Identité de ce Mac dans les équipes pair à pair : identifiants d'appareil et de personne (tirés au hasard, ce
/// ne sont pas des comptes d'un serveur) et nom d'affichage choisi par la personne.
public struct PairIdentity: Codable, Sendable, Equatable {
    public var appareil: String
    public var compte: String
    public var nom: String

    public init(appareil: String, compte: String, nom: String) { self.appareil = appareil; self.compte = compte; self.nom = nom }

    public static func generate(name: String) -> PairIdentity {
        PairIdentity(appareil: "a_" + EspaceCode.randomID().prefix(20), compte: "c_" + EspaceCode.randomID().prefix(20), nom: name)
    }

    /// Ce que ce Mac inscrit au registre : ses clés et l'identifiant de pair de son nœud.
    public func device(keys: DeviceKeys, pair: String) throws -> RegistryDevice {
        var d = try keys.registryDevice(id: appareil, account: compte)
        d.pair = pair
        return d
    }
}

/// Lien créé par ce Mac. Le secret n'est pas ici : il reste au trousseau, sous `PairTeam.secretName`.
public struct PairInvitation: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable { case ouverte, utilisee, annulee }
    public var id: String
    /// Pour qui (aide-mémoire de qui invite, jamais vérifié).
    public var pour: String?
    public var cree: Int64
    public var expire: Int64
    public var etat: State
    /// Arrivée : nom choisi par la personne, appareil inscrit, date.
    public var arrive_nom: String?
    public var arrive_appareil: String?
    public var arrive_le: Int64?

    public func open(now: Int64 = nowMs()) -> Bool { etat == .ouverte && now < expire }
}

/// Équipe en pair à pair telle que ce Mac la garde : le registre entier (il n'est nulle part ailleurs), la création
/// épinglée, ses enveloppes d'époque, et les liens qu'il a créés.
public struct PairLocalTeam: Codable, Sendable, Equatable {
    public var id: String
    public var nom: String
    public var cree: Int64
    /// Empreinte de la création : tout registre relu doit partir d'elle.
    public var ancre: String
    public var entrees: [RegistryRecord]
    /// Époque → enveloppe de la clé, scellée pour ce Mac.
    public var enveloppes: [String: String]
    /// Appareil → nom du Mac, pour l'affichage seulement (non signé).
    public var macs: [String: String]
    public var invitations: [PairInvitation]
    /// Appareil → époque → enveloppe que ce Mac a scellée pour lui et doit lui remettre (nouvelle époque après un
    /// retrait). La remise passe par le bus de l'équipe (étape 4 du plan).
    public var a_remettre: [String: [String: String]]
}

/// Ce que la machine qui arrive remet, chiffré par l'appariement : ses clés publiques et son nom.
public struct PairArrivalRequest: Codable, Sendable, Equatable {
    public var v = 1
    public var appareil: RegistryDevice
    public var nom: String
    public var mac: String

    public init(appareil: RegistryDevice, nom: String, mac: String) { self.appareil = appareil; self.nom = nom; self.mac = mac }
}

/// Ce que la machine qui invite remet en retour : le registre de l'équipe, l'arrivant déjà inscrit (avec
/// l'attestation du lien), et la clé de l'époque courante enveloppée pour lui.
public struct PairArrivalGrant: Codable, Sendable, Equatable {
    public var v = 1
    public var equipe: String
    public var nom: String
    public var cree: Int64
    public var entrees: [RegistryRecord]
    public var enveloppes: [String: String]
    public var macs: [String: String]
}

public enum PairTeam {
    /// Clé des équipes pair à pair là où l'app et le démon rangent les équipes par serveur (trousseau, volet Équipe).
    public static let server = "pair-a-pair"
    /// Durée d'un lien par défaut, en jours.
    public static let linkDays = 7
    public static let linkDaysMax = 30

    /// Plaque d'une invitation : ce que le nœud accepte (a-z, 0-9, « - », de 4 à 64).
    public static func isPlate(_ s: String) -> Bool {
        (4...64).contains(s.count) && s.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    /// Adresse de relais d'un lien : une multiaddr qui finit par `/p2p/<identifiant>`, sans circuit.
    public static func isRelayAddress(_ s: String) -> Bool {
        guard s.hasPrefix("/"), s.count <= 200, !s.contains("p2p-circuit"), let r = s.range(of: "/p2p/", options: .backwards) else { return false }
        let id = s[r.upperBound...]
        return EspaceCode.isIdentifier(String(id)) && s.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
    }

    /// Nom du secret d'un lien au trousseau.
    public static func secretName(team: String, invitation: String) -> String { "lien \(team) \(invitation)" }

    // MARK: Création

    public static func create(name: String, identity: PairIdentity, keys: DeviceKeys, pair: String, mac: String,
                              now: Int64 = nowMs()) throws -> PairLocalTeam {
        guard let teamName = EspaceCode.normalizedName(name) else { throw EspaceCryptoError.format("nom d'équipe invalide") }
        let id = "p_" + EspaceCode.randomID().prefix(24)
        let me = try identity.device(keys: keys, pair: pair)
        let c = try RegistryWriter(team: id, me: me, keys: keys).creation(name: identity.nom)
        let team = PairLocalTeam(id: id, nom: teamName, cree: now, ancre: c.entry.digest, entrees: [c.entry.record(device: me.id)],
                                 enveloppes: ["1": c.envelopes[me.id]!], macs: [me.id: mac], invitations: [], a_remettre: [:])
        _ = try state(team)
        return team
    }

    // MARK: Lecture

    /// Rejoue le registre gardé, depuis la création épinglée.
    public static func state(_ team: PairLocalTeam) throws -> TeamState {
        try TeamState.replay(team.entrees, team: team.id, anchor: team.ancre)
    }

    public static func keyring(_ team: PairLocalTeam, state: TeamState, identity: PairIdentity, keys: DeviceKeys) throws -> TeamKeyring {
        var env: [Int: String] = [:]
        for (k, v) in team.enveloppes { if let e = Int(k) { env[e] = v } }
        return try TeamKeyring(state: state, envelopes: env, recipientID: identity.appareil, recipient: keys)
    }

    /// Identifiants de pair à faire admettre par le nœud : les appareils actifs de l'équipe, sauf ce Mac.
    public static func peers(_ team: PairLocalTeam, identity: PairIdentity) -> [String] {
        guard let st = try? state(team) else { return [] }
        return st.activeDevices.filter { $0.id != identity.appareil }.compactMap(\.pair)
    }

    /// État vérifié, sous la forme que l'app lit pour une équipe d'espace (`espace.equipe.etat`).
    public static func status(_ team: PairLocalTeam, identity: PairIdentity, keys: DeviceKeys) throws -> TeamStatus {
        let st = try state(team)
        let ring = try keyring(team, state: st, identity: identity, keys: keys)
        let devices = st.activeDevices.map { d in
            TeamStatus.Device(id: d.id, compte: d.compte, email: st.emails[d.compte], personne: st.names[d.compte], nom: team.macs[d.id],
                              admin: st.admins.contains(d.compte), moi: d.id == identity.appareil, empreinte: d.fingerprint)
        }
        return TeamStatus(equipe: team.id, epoque: st.epoch, empreinte_equipe: st.fingerprint, lisibles: ring.epochs,
                          secours: st.recoveryKey != nil, admin: st.isAdmin(device: identity.appareil), appareils: devices,
                          a_confirmer: [], cles_refusees: ring.refused, retires: [])
    }

    /// Liens encore ouverts, sous la forme des invitations d'un espace.
    public static func pendingInvitations(_ team: PairLocalTeam, now: Int64 = nowMs()) -> [PendingInvitation] {
        team.invitations.filter { $0.open(now: now) }.map {
            PendingInvitation(id: $0.id, email: $0.pour ?? "", expire: $0.expire, statut: .attente, mienne: false)
        }
    }

    // MARK: Invitation

    /// Nouveau lien : l'invitation est notée dans l'équipe, le secret rendu pour le trousseau. Réservé aux admins
    /// (le registre n'accepte l'appareil d'un autre compte que signé par un admin).
    public static func invite(_ team: inout PairLocalTeam, identity: PairIdentity, for label: String?, days: Int = linkDays,
                              now: Int64 = nowMs()) throws -> (PairInvitation, InvitationSecret) {
        let st = try state(team)
        guard st.isAdmin(device: identity.appareil) else { throw EspaceCryptoError.registry("seul un admin de l'équipe invite") }
        let d = min(max(days, 1), linkDaysMax)
        let inv = PairInvitation(id: String(EspaceCode.randomID().prefix(16)), pour: label.flatMap(EspaceCode.normalizedName),
                                 cree: now, expire: now + Int64(d) * 86_400_000, etat: .ouverte)
        team.invitations.removeAll { !$0.open(now: now) && now - $0.expire > 30 * 86_400_000 }
        team.invitations.append(inv)
        return (inv, InvitationSecret.generate())
    }

    /// Côté qui invite, à l'arrivée par le lien `invitation` : vérifie ce que remet l'arrivant, l'inscrit au registre
    /// (avec l'attestation du lien et la clé courante enveloppée pour lui), consomme le lien et rend la charge à lui
    /// remettre. `peer` est l'identifiant de pair authentifié par le canal, pas celui que l'arrivant déclare.
    public static func admit(_ team: inout PairLocalTeam, request raw: Data, peer: String, invitation: String, secret: InvitationSecret,
                             identity: PairIdentity, keys: DeviceKeys, now: Int64 = nowMs()) throws -> (grant: Data, arrived: PairArrivalRequest) {
        guard let i = team.invitations.firstIndex(where: { $0.id == invitation }), team.invitations[i].open(now: now) else {
            throw EspaceCryptoError.registry("lien déjà utilisé, annulé ou expiré")
        }
        guard let req = try? JSONDecoder().decode(PairArrivalRequest.self, from: raw), req.v == 1 else {
            throw EspaceCryptoError.format("demande d'entrée illisible")
        }
        let dev = req.appareil
        guard dev.wellFormed, dev.pair == peer else { throw EspaceCryptoError.format("l'appareil présenté ne correspond pas à la machine connectée") }
        guard let name = EspaceCode.normalizedName(req.nom) else { throw EspaceCryptoError.format("nom d'affichage invalide") }
        let st = try state(team)
        guard st.devices[dev.id] == nil, st.label(account: dev.compte) == nil else {
            throw EspaceCryptoError.registry("cet appareil ou cette personne est déjà dans l'équipe")
        }
        guard !st.activeDevices.contains(where: { $0.pair == peer }) else { throw EspaceCryptoError.registry("ce nœud est déjà dans l'équipe") }
        guard let me = st.devices[identity.appareil]?.device, st.isAdmin(device: identity.appareil) else {
            throw EspaceCryptoError.registry("seul un admin de l'équipe fait entrer quelqu'un")
        }
        let ring = try keyring(team, state: st, identity: identity, keys: keys)
        let r = try RegistryWriter(team: team.id, me: me, keys: keys)
            .add([dev], names: [dev.compte: name], state: st, current: try ring.key(st.epoch), invitation: (invitation, secret))
        var next = team
        next.entrees.append(r.entry.record(device: identity.appareil))
        _ = try state(next)
        next.macs[dev.id] = EspaceCode.normalizedName(req.mac) ?? dev.id
        next.invitations[i].etat = .utilisee
        next.invitations[i].arrive_nom = name
        next.invitations[i].arrive_appareil = dev.id
        next.invitations[i].arrive_le = now
        let grant = PairArrivalGrant(equipe: team.id, nom: team.nom, cree: team.cree, entrees: next.entrees,
                                     enveloppes: [String(st.epoch): r.envelopes[dev.id]!], macs: next.macs)
        team = next
        var arrived = req
        arrived.nom = name
        return (try JSONEncoder().encode(grant), arrived)
    }

    /// Côté qui arrive : vérifie le registre remis (ce Mac y est inscrit tel qu'il s'est présenté, l'attestation
    /// correspond au code du lien, qui invite est membre) et rend l'équipe à garder, création épinglée.
    public static func accept(grant raw: Data, link: PairInvitationLink, identity: PairIdentity, keys: DeviceKeys,
                              pair: String) throws -> PairLocalTeam {
        guard let g = try? JSONDecoder().decode(PairArrivalGrant.self, from: raw), g.v == 1, EspaceCode.isIdentifier(g.equipe) else {
            throw EspaceCryptoError.format("réponse d'entrée illisible")
        }
        let st = try TeamState.replay(g.entrees, team: g.equipe)
        let me = try identity.device(keys: keys, pair: pair)
        guard let mine = st.devices[me.id], mine.active, mine.device == me else {
            throw EspaceCryptoError.registry("ce Mac n'est pas inscrit au registre remis, ou pas avec ses clés")
        }
        guard st.checkAttestation(invitation: link.invitation, secret: try InvitationSecret(code: link.code), device: me) else {
            throw EspaceCryptoError.registry("l'attestation du registre ne correspond pas au lien : registre refusé")
        }
        guard st.activeDevices.contains(where: { $0.pair == link.pair }) else {
            throw EspaceCryptoError.registry("la machine qui invite n'est pas dans le registre remis")
        }
        let team = PairLocalTeam(id: g.equipe, nom: EspaceCode.normalizedName(g.nom) ?? g.equipe, cree: g.cree, ancre: st.genesis,
                                 entrees: g.entrees, enveloppes: g.enveloppes, macs: g.macs.filter { st.devices[$0.key] != nil },
                                 invitations: [], a_remettre: [:])
        let ring = try keyring(team, state: st, identity: identity, keys: keys)
        guard ring.latest?.epoch == st.epoch else { throw EspaceCryptoError.crypto("la clé de l'équipe remise ne s'ouvre pas sur ce Mac") }
        return team
    }

    // MARK: Retrait

    /// Retire une personne (tous ses Mac) : nouvelle époque, enveloppée pour chaque appareil restant. Ce Mac garde
    /// la sienne et note celles des autres, à leur remettre.
    public static func remove(_ team: inout PairLocalTeam, account: String, identity: PairIdentity, keys: DeviceKeys) throws {
        let st = try state(team)
        guard let me = st.devices[identity.appareil]?.device, st.isAdmin(device: identity.appareil) else {
            throw EspaceCryptoError.registry("seul un admin retire un membre")
        }
        guard account != identity.compte else { throw EspaceCryptoError.registry("un admin ne se retire pas lui-même de l'équipe") }
        guard st.activeAccounts.contains(account) else { throw EspaceCryptoError.registry("personne inconnue ou déjà retirée") }
        let ring = try keyring(team, state: st, identity: identity, keys: keys)
        let r = try RegistryWriter(team: team.id, me: me, keys: keys).remove(accounts: [account], state: st, current: try ring.key(st.epoch))
        var next = team
        next.entrees.append(r.entry.record(device: identity.appareil))
        let after = try state(next)
        let epoch = String(r.key.epoch)
        for (dev, env) in r.envelopes {
            if dev == identity.appareil { next.enveloppes[epoch] = env } else { next.a_remettre[dev, default: [:]][epoch] = env }
        }
        for gone in st.activeDevices where after.devices[gone.id]?.active == false { next.a_remettre[gone.id] = nil }
        team = next
    }
}
