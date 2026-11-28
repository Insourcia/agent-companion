import CryptoKit
import Foundation

// Opérations d'équipe d'un Mac connecté à un espace : registre vérifié, clés d'époque, invitations, ajout de ses
// propres Mac, retrait d'un membre avec nouvelle époque, clé de secours. Le réseau passe par `EspaceClient`, le
// chiffrement par `EspaceCrypto`. Ce qui reste sur le Mac (création épinglée, tête du registre déjà vue, secrets
// d'invitation) passe par un `EspaceLocalStore` : le démon le range dans ses réglages et le trousseau, les tests
// en mémoire.

public protocol EspaceLocalStore: AnyObject {
    func anchor(team: String) -> String?
    func setAnchor(_ digest: String, team: String) throws
    /// Dernière entrée du registre vérifiée par ce Mac.
    func head(team: String) -> RegistryHead?
    func setHead(_ head: RegistryHead, team: String) throws
    func secret(_ name: String) -> String?
    func setSecret(_ value: String, name: String) throws
    func deleteSecret(_ name: String)
}

public final class MemoryEspaceStore: EspaceLocalStore {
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

/// Appareil vu par le serveur pour un membre, avec ses clés publiques.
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

/// État d'une équipe tel que ce Mac l'a vérifié (`espace.equipe.etat`).
public struct TeamStatus: Codable, Sendable, Equatable {
    public struct Device: Codable, Sendable, Equatable {
        public var id: String
        public var compte: String
        public var email: String?
        /// Nom d'affichage de la personne (équipe en pair à pair, sans adresse).
        public var personne: String?
        public var nom: String?
        public var admin: Bool
        public var moi: Bool
        public var empreinte: String
    }
    public var equipe: String
    public var epoque: Int
    public var empreinte_equipe: String
    public var lisibles: [Int]
    public var secours: Bool
    public var admin: Bool
    public var appareils: [Device]
    /// Mac de mon compte connus du serveur, absents du registre : à ajouter avec un code depuis un Mac déjà inscrit.
    public var a_confirmer: [Device]
    /// Époques dont l'enveloppe servie à ce Mac s'ouvre sur une clé que le registre n'a pas engagée.
    public var cles_refusees: [Int]
    /// Appareils partis du serveur et retirés du registre à l'instant (nouvelle époque).
    public var retires: [String]
}

public struct PendingInvitation: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable { case attente, preuve_ok, preuve_fausse, secret_absent }
    public var id: String
    public var email: String
    public var expire: Int64
    public var statut: Status
    public var appareil: String?
    public var empreinte: String?
    /// Invitation à ma propre adresse : c'est l'ajout d'un autre de mes Mac.
    public var mienne: Bool

    public init(id: String, email: String, expire: Int64, statut: Status, appareil: String? = nil, empreinte: String? = nil, mienne: Bool) {
        self.id = id; self.email = email; self.expire = expire; self.statut = statut
        self.appareil = appareil; self.empreinte = empreinte; self.mienne = mienne
    }
}

public struct ReceivedInvitation: Codable, Sendable, Equatable {
    public var id: String
    public var equipe: String
    public var nom: String
    /// Ce Mac a déjà répondu : il attend l'approbation de l'admin.
    public var repondu: Bool
}

public final class EspaceTeamClient {
    public let server: String
    public let token: String
    public let accountID: String
    /// Adresse de ce compte, telle qu'elle entre au registre.
    public let email: String
    public let deviceID: String
    public let keys: DeviceKeys
    public let store: EspaceLocalStore
    let http: EspaceClient

    public init(server: String, token: String, accountID: String, email: String, deviceID: String, keys: DeviceKeys, store: EspaceLocalStore) {
        self.server = server; self.token = token; self.accountID = accountID; self.deviceID = deviceID
        self.email = EspaceCode.normalizedEmail(email) ?? email
        self.keys = keys; self.store = store; http = EspaceClient(server: server)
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
            return RegistryRecord(seq: seq, precedent: prev, empreinte: dig, entree: body, signature: sig, appareil: dev)
        }
    }

    /// Rejoue le registre. La création est épinglée la première fois que ce Mac peut la prouver : il l'a signée, ou
    /// l'attestation de celui qui l'a inscrit correspond au code qu'il a tapé. Il n'y a pas d'autre voie : un Mac
    /// inscrit sans code n'a aucun moyen de distinguer le registre de l'équipe d'un registre fabriqué par le serveur.
    /// Ensuite, tout registre doit prolonger le dernier que ce Mac a vérifié.
    public func verifiedState(_ team: String) throws -> TeamState {
        let recs = try records(team)
        guard !recs.isEmpty else { throw EspaceCryptoError.registry("registre vide : l'équipe n'a pas encore de clé") }
        if let a = store.anchor(team: team) {
            let st = try TeamState.replay(recs, team: team, anchor: a)
            if let seen = store.head(team: team), !st.extends(seen) {
                throw EspaceCryptoError.registry("le serveur présente un registre plus ancien que celui déjà vu par ce Mac, ou un autre registre : refusé")
            }
            try remember(st)
            return st
        }
        let st = try TeamState.replay(recs, team: team)
        let me = try me()
        guard let mine = st.devices[deviceID], mine.device == me else {
            throw EspaceCryptoError.registry("ce Mac n'est pas encore inscrit au registre de l'équipe")
        }
        if recs[0].appareil == deviceID {
            try store.setAnchor(st.genesis, team: team)
            try remember(st)
            return st
        }
        guard let pending = store.secret(Self.joinSecretName(team: team)) else {
            throw EspaceCryptoError.registry("ce Mac n'a pas de code pour vérifier le registre de cette équipe : demander un code depuis un Mac déjà inscrit")
        }
        let parts = pending.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, let secret = try? InvitationSecret(code: parts[1]),
              st.checkAttestation(invitation: parts[0], secret: secret, device: me) else {
            throw EspaceCryptoError.registry("l'attestation ne correspond pas au code saisi sur ce Mac : registre refusé")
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
                return ServerDevice(name: (d["nom"] as? String) ?? id, device: RegistryDevice(id: id, compte: acc, cle_accord: a, cle_signature: s))
            }
            return ServerMember(account: acc, email: (m["email"] as? String) ?? "", role: (m["role"] as? String) ?? "membre", devices: devs)
        }
    }

    // MARK: Écriture

    /// Dépose une entrée construite sur l'état le plus récent, avec ses enveloppes dans la même écriture ; si un
    /// autre appareil a écrit entre-temps (409), relit le registre et la reconstruit une fois.
    @discardableResult
    func append(_ team: String, _ build: (TeamState, TeamKeyring) throws -> (SignedEntry, epoch: Int?, envelopes: [String: String])) throws -> TeamState {
        for attempt in 0..<2 {
            let st = try verifiedState(team)
            let ring = try keyring(team, state: st)
            let (entry, epoch, env) = try build(st, ring)
            do {
                try call("POST", "/v1/equipes/\(team)/registre", entry.request(epoch: epoch ?? st.epoch, envelopes: env))
            } catch EspaceError.server(let status, _, _) where status == 409 && attempt == 0 {
                continue
            }
            return try verifiedState(team)
        }
        throw EspaceCryptoError.registry("le registre avance trop vite, réessayer")
    }

    /// Première entrée du registre d'une équipe que ce Mac vient de créer, et clé de l'époque 1.
    public func createRegistry(_ team: String, recovery: Bool = false) throws -> RecoveryKey? {
        let r = recovery ? RecoveryKey.generate() : nil
        let c = try RegistryWriter(team: team, me: try me(), keys: keys).creation(email: email, recovery: r)
        try call("POST", "/v1/equipes/\(team)/registre", c.entry.request(epoch: 1, envelopes: c.envelopes))
        try store.setAnchor(c.entry.digest, team: team)
        try store.setHead(RegistryHead(seq: 1, empreinte: c.entry.digest, epoque: 1), team: team)
        return r
    }

    /// Invite une adresse et rend le code à lui remettre hors du serveur. Ce Mac garde le code et l'adresse : à
    /// l'approbation, c'est cette adresse, et non ce que dit le serveur, qui entre au registre avec le compte.
    /// Inviter sa propre adresse, c'est ajouter un autre de ses Mac (ouvert à tout membre).
    public func invite(_ team: String, email: String) throws -> (id: String, code: String) {
        guard let email = EspaceCode.normalizedEmail(email) else { throw EspaceError.invalid("adresse e-mail invalide") }
        let secret = InvitationSecret.generate()
        let o = try call("POST", "/v1/equipes/\(team)/invitations", ["email": email, "empreinte_secret": secret.serverDigest])
        guard let inv = o["invitation"] as? [String: Any], let id = inv["id"] as? String, EspaceCode.isIdentifier(id) else {
            throw EspaceError.transport("réponse d'invitation incomplète")
        }
        try store.setSecret("\(secret.code) \(email)", name: Self.inviteSecretName(id))
        return (id, secret.code)
    }

    /// Code d'une invitation créée sur ce Mac, et adresse invitée.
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
                                      statut: .attente, mienne: EspaceCode.normalizedEmail(address) == email)
            if let dev = invitedDevice(item) {
                p.appareil = dev.name
                p.empreinte = dev.device.fingerprint
                if let mine = invited(id) {
                    p.statut = mine.secret.checkProof((inv["preuve"] as? String) ?? "", invitation: id, device: dev.device) ? .preuve_ok : .preuve_fausse
                } else {
                    p.statut = .secret_absent
                }
            }
            return p
        }
    }

    func invitedDevice(_ item: [String: Any]) -> ServerDevice? {
        guard let d = item["appareil"] as? [String: Any], let id = d["id"] as? String, let acc = d["compte"] as? String,
              let a = d["cle_accord"] as? String, let s = d["cle_signature"] as? String else { return nil }
        return ServerDevice(name: (d["nom"] as? String) ?? id, device: RegistryDevice(id: id, compte: acc, cle_accord: a, cle_signature: s))
    }

    /// Celui qui a invité vérifie la preuve avec le code, inscrit l'appareil au registre (attestation comprise, et
    /// la clé courante enveloppée pour lui dans le même dépôt), puis le fait membre sur le serveur. Rejouable si une
    /// étape a échoué.
    ///
    /// Le compte de l'appareil que le serveur présente doit être celui de l'adresse invitée : un compte déjà au
    /// registre y figure sous cette adresse, et une adresse déjà au registre n'y entre pas sous un second compte.
    /// Sans cela, un invité de mèche avec le serveur ferait ranger ses clés sous le compte d'un autre.
    public func approve(_ team: String, invitation id: String) throws {
        let o = try call("GET", "/v1/equipes/\(team)/invitations")
        guard let item = (o["invitations"] as? [[String: Any]] ?? []).first(where: { ($0["invitation"] as? [String: Any])?["id"] as? String == id }),
              let inv = item["invitation"] as? [String: Any] else { throw EspaceError.invalid("invitation inconnue ou close") }
        guard let dev = invitedDevice(item) else { throw EspaceError.invalid("l'invité n'a pas encore répondu") }
        guard let mine = invited(id) else {
            throw EspaceError.invalid("le code de cette invitation n'est pas sur ce Mac : l'approuver depuis le Mac qui l'a créée")
        }
        guard dev.device.wellFormed, mine.secret.checkProof((inv["preuve"] as? String) ?? "", invitation: id, device: dev.device) else {
            throw EspaceError.invalid("la preuve de l'invité ne correspond pas au code : invitation à annuler")
        }
        let st = try verifiedState(team)
        if st.devices[dev.device.id] == nil {
            if let known = st.emails[dev.device.compte] {
                guard known == mine.email else {
                    throw EspaceError.invalid("l'appareil présenté est rangé sous le compte de \(known), pas sous \(mine.email) : invitation à annuler")
                }
            } else if st.emails.values.contains(mine.email) {
                throw EspaceError.invalid("\(mine.email) est déjà au registre sous un autre compte : invitation à annuler")
            }
            try append(team) { st, ring in
                let r = try RegistryWriter(team: team, me: try self.me(), keys: self.keys)
                    .add([dev.device], emails: [dev.device.compte: mine.email], state: st, current: try ring.key(st.epoch),
                         invitation: (id, mine.secret))
                return (r.entry, st.epoch, r.envelopes)
            }
        }
        try call("POST", "/v1/equipes/\(team)/invitations/\(id)/approuver")
        store.deleteSecret(Self.inviteSecretName(id))
    }

    /// Annule une invitation encore ouverte (un admin, ou celui qui l'a créée) ; son code, s'il est sur ce Mac, est
    /// oublié.
    public func cancelInvitation(_ team: String, invitation id: String) throws {
        try call("DELETE", "/v1/equipes/\(team)/invitations/\(id)")
        store.deleteSecret(Self.inviteSecretName(id))
    }

    /// Invitations adressées à ce compte, hors celles que ce Mac a lui-même créées pour ajouter un autre Mac.
    public func receivedInvitations() throws -> [ReceivedInvitation] {
        let o = try call("GET", "/v1/invitations")
        return (o["invitations"] as? [[String: Any]] ?? []).compactMap { item in
            guard let inv = item["invitation"] as? [String: Any], let id = inv["id"] as? String, EspaceCode.isIdentifier(id),
                  let t = item["equipe"] as? [String: Any], let team = t["id"] as? String, EspaceCode.isIdentifier(team),
                  store.secret(Self.inviteSecretName(id)) == nil else { return nil }
            return ReceivedInvitation(id: id, equipe: team, nom: (t["nom"] as? String) ?? team, repondu: (inv["appareil"] as? String) != nil)
        }
    }

    /// L'invité saisit le code reçu hors bande : il prouve le connaître et le garde pour vérifier l'attestation.
    public func join(invitation id: String, code: String) throws {
        let secret = try InvitationSecret(code: code)
        guard EspaceCode.isIdentifier(id), let inv = try receivedInvitations().first(where: { $0.id == id }) else {
            throw EspaceError.invalid("invitation inconnue ou expirée")
        }
        try call("POST", "/v1/invitations/\(id)/repondre", ["preuve": secret.proof(invitation: id, device: try me())])
        try store.setSecret("\(id) \(secret.code)", name: Self.joinSecretName(team: inv.equipe))
    }

    /// Ajoute un autre Mac de mon compte : une invitation à ma propre adresse, dont le code se tape sur ce Mac-là.
    /// Le code prouve dans les deux sens : à moi, que les clés présentées par le serveur sont celles du nouveau Mac ;
    /// à lui, que le registre qu'il reçoit est celui que je vois.
    public func inviteOwnDevice(_ team: String) throws -> (id: String, code: String) {
        try invite(team, email: email)
    }

    /// Retire un membre : le serveur coupe ses connexions, puis une nouvelle époque est enveloppée pour les
    /// appareils restants. Se retirer soi-même ne fait que la première partie : un autre membre fera la rotation.
    public func removeMember(_ team: String, account: String) throws {
        try call("DELETE", "/v1/equipes/\(team)/membres/\(account)")
        guard account != accountID else { return }
        try append(team) { st, ring in
            let r = try RegistryWriter(team: team, me: try self.me(), keys: self.keys)
                .remove(accounts: [account], state: st, current: try ring.key(st.epoch))
            return (r.entry, r.key.epoch, r.envelopes)
        }
    }

    /// Nomme ou retire un admin, sur le serveur (droits d'API) et au registre (droits de signature).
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

    /// État vérifié, avec la réconciliation : les appareils encore inscrits mais partis du serveur (compte retiré,
    /// appareil révoqué) sont retirés du registre par un admin, avec une nouvelle époque.
    public func status(_ team: String, reconcile: Bool = true) throws -> TeamStatus {
        var st = try verifiedState(team)
        var members = try members(team)
        let onServer = Set(members.flatMap { $0.devices.map(\.device.id) })
        var removed: [String] = []
        if reconcile {
            // Un invité inscrit au registre juste avant d'être fait membre sur le serveur n'est pas parti.
            let invited: Set<String> = st.isAdmin(device: deviceID)
                ? Set(((try? call("GET", "/v1/equipes/\(team)/invitations"))?["invitations"] as? [[String: Any]] ?? [])
                    .compactMap { invitedDevice($0)?.device.id })
                : []
            let gone = st.isAdmin(device: deviceID)
                ? st.activeDevices.filter { !onServer.contains($0.id) && !invited.contains($0.id) && $0.id != deviceID } : []
            if !gone.isEmpty {
                st = try append(team) { st, ring in
                    let ids = gone.map(\.id).filter { st.devices[$0]?.active == true }
                    guard !ids.isEmpty else { throw EspaceError.invalid("déjà retirés") }
                    let r = try RegistryWriter(team: team, me: try self.me(), keys: self.keys).remove(devices: ids, state: st, current: try ring.key(st.epoch))
                    return (r.entry, r.key.epoch, r.envelopes)
                }
                removed = gone.map(\.id)
                members = try self.members(team)
            }
        }
        let ring = try keyring(team, state: st)
        // L'adresse vient du registre ; le nom du Mac, sans conséquence, du serveur.
        let names = Dictionary(members.flatMap { m in m.devices.map { ($0.device.id, $0.name) } }, uniquingKeysWith: { a, _ in a })
        func row(_ d: RegistryDevice) -> TeamStatus.Device {
            TeamStatus.Device(id: d.id, compte: d.compte, email: st.emails[d.compte], personne: st.names[d.compte], nom: names[d.id],
                              admin: st.admins.contains(d.compte), moi: d.id == deviceID, empreinte: d.fingerprint)
        }
        let pending = members.first { $0.account == accountID }?.devices.filter { st.devices[$0.device.id] == nil }.map { sd in
            TeamStatus.Device(id: sd.device.id, compte: accountID, email: nil, personne: nil, nom: sd.name, admin: false, moi: false, empreinte: sd.device.fingerprint)
        } ?? []
        return TeamStatus(equipe: team, epoque: st.epoch, empreinte_equipe: st.fingerprint, lisibles: ring.epochs,
                          secours: st.recoveryKey != nil, admin: st.isAdmin(device: deviceID),
                          appareils: st.activeDevices.map(row), a_confirmer: pending, cles_refusees: ring.refused, retires: removed)
    }
}
