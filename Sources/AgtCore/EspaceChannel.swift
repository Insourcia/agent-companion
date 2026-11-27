import CryptoKit
import Foundation

// Canal d'une équipe de l'espace pour les cartes « même sujet » et les messages (ticket « App : cartes et messages
// par l'espace »). Le serveur ne voit que des noms opaques et du chiffré :
// - une entrée du seau `cartes` a pour clé `TeamSealed.opaqueName(clé logique)` et pour valeur un `TeamSealed`
//   (usage `kv`) qui contient la clé logique, pour que le serveur ne puisse pas déplacer une valeur d'une clé à
//   l'autre ;
// - un message à toute l'équipe est un `TeamSealed` (usage `messages`) sur `msg.equipe` ; un message à une personne
//   est un `DirectSealed` sur `msg.direct`, enveloppé pour ses Mac et pour ceux de l'expéditeur (qui se relit).
//
// Dans les deux cas, le contenu dit qui l'envoie (nom court dans l'enveloppe du bus, propriétaire d'une clé de
// carte) et le canal le confronte au compte de l'appareil qui a signé.

/// Noms courts des membres sur le bus d'une équipe de l'espace (`victor`), tirés de leur adresse. Les adresses
/// sont celles du registre (`TeamState.emails`), signées à l'entrée de chaque compte : le serveur ne peut pas
/// échanger deux noms pour détourner un envoi.
public enum EspaceHandles {
    /// Partie locale de l'adresse, en caractères de clé KV (`prenom.nom@…` → `prenom-nom`).
    public static func base(_ email: String) -> String {
        let local = email.split(separator: "@", maxSplits: 1).first.map(String.init) ?? email
        return TeamCard.keyPart(local.replacingOccurrences(of: ".", with: "-"))
    }

    /// Adresse entière, quand deux membres partagent la même partie locale (`nina-exemple-fr`).
    public static func full(_ email: String) -> String {
        TeamCard.keyPart(email.replacingOccurrences(of: "@", with: "-").replacingOccurrences(of: ".", with: "-"))
    }

    /// Compte → nom court, unique dans l'équipe. Le même calcul sur chaque Mac donne les mêmes noms ; `all`
    /// (diffusion) n'est jamais le nom d'un membre.
    public static func assign(_ members: [(account: String, email: String)]) -> [String: String] {
        var count: [String: Int] = [:]
        for m in members { count[base(m.email), default: 0] += 1 }
        var out: [String: String] = [:]
        var taken: Set<String> = []
        for m in members.sorted(by: { $0.account < $1.account }) {
            let b = base(m.email)
            var h = count[b] == 1 && b != "all" ? b : full(m.email)
            if taken.contains(h) || h == "all" { h = TeamCard.keyPart("\(h)-\(m.account)") }
            taken.insert(h)
            out[m.account] = h
        }
        return out
    }
}

/// Garde contre le rejeu des messages d'une équipe. Chaque message signe un identifiant et son heure ; le flux
/// date ce qu'il reçoit et le numérote. Un message passe s'il est neuf, daté de l'heure où le flux l'a reçu, et
/// si le flux n'a pas reculé. Republié plus tard par un membre ou par le serveur, il est refusé : dans la fenêtre
/// son identifiant est connu sous un autre numéro, au-delà son heure ne colle plus, et un flux antidaté pour la
/// faire coller recule. C'est aussi ce qui borne ce qu'un appareil retiré peut antidater : pas plus loin que la
/// fenêtre avant le dernier message reçu.
public struct EspaceReplayGuard: Codable, Equatable, Sendable {
    /// Écart toléré entre l'horloge de l'auteur et celle du serveur du flux.
    public static let windowMs: Int64 = 10 * 60_000

    public struct Seen: Codable, Equatable, Sendable {
        /// Heure du flux et numéro sous lesquels le message a été reçu.
        public var at: Int64
        public var seq: Int64
    }

    /// Identifiant → réception, pour les messages encore dans la fenêtre.
    public private(set) var seen: [String: Seen] = [:]
    /// Heure de flux la plus récente acceptée.
    public private(set) var streamAt: Int64 = 0

    public init() {}

    /// nil si le message est accepté (et retenu) ; sinon la raison du refus. Le même numéro de flux relu (lecteur
    /// relancé) n'est pas un rejeu.
    public mutating func refusal(id: String, sentAt t: Int64, streamAt ts: Int64, seq: Int64) -> String? {
        if let known = seen[id] { return known.seq == seq ? nil : "déjà reçu sous le numéro \(known.seq)" }
        if ts < streamAt - Self.windowMs { return "le flux le date d'avant des messages déjà reçus" }
        if abs(t - ts) > Self.windowMs { return "signé à une autre heure que celle où le flux l'a reçu" }
        seen[id] = Seen(at: ts, seq: seq)
        streamAt = max(streamAt, ts)
        // Un identifiant sorti de la fenêtre ne passerait plus le contrôle d'heure : inutile de le garder.
        seen = seen.filter { $0.value.at >= streamAt - 2 * Self.windowMs }
        return nil
    }
}

/// Registre vérifié, clés d'époque et noms des membres d'une équipe, gardés en cache pour le démon.
public final class EspaceChannel: @unchecked Sendable {
    public struct Snapshot: Sendable {
        public let state: TeamState
        public let keyring: TeamKeyring
        /// Compte → nom court sur le bus.
        public let handles: [String: String]
        public let loadedAt: Int64

        public func handle(of account: String) -> String? { handles[account] }
        public func account(of handle: String) -> String? { handles.first { $0.value == handle }?.key }
    }

    /// Relecture du registre au plus toutes les 10 minutes, ou dès qu'un contenu cite une époque ou un appareil
    /// inconnus. Après un échec, pas de nouvel essai avant 30 s. Une relecture forcée attend au besoin 2 s depuis
    /// la précédente : un contenu forgé ralentit la lecture sans faire marteler le serveur, et un contenu légitime
    /// d'une époque toute neuve n'est jamais perdu.
    public static let maxAgeMs: Int64 = 10 * 60_000
    public static let retryMs: Int64 = 30_000
    public static let forceGapMs: Int64 = 2_000

    public static let kvUsage = "kv"
    public static let messageUsage = "messages"
    public static let teamSubject = "msg.equipe"
    public static let directSubject = "msg.direct"
    /// Seau des cartes, créé par le serveur pour chaque équipe.
    public static let cardsBucket = "cartes"
    /// Objets du kit d'équipe (kit publié, propositions) : même scellé que les cartes, usage `kit`.
    public static let kitUsage = "kit"
    public static let kitBucket = "kit"

    public let team: String
    public let account: String
    public let device: String
    let keys: DeviceKeys
    let load: @Sendable () throws -> (TeamState, TeamKeyring, [String: String])
    private let lock = NSLock()
    private var cached: Snapshot?
    private var lastLoad: Int64 = 0
    private var lastError: String?
    private var mustReload = false

    /// `load` rend le registre vérifié, les clés d'époque lisibles par ce Mac et les noms courts des membres.
    public init(team: String, account: String, device: String, keys: DeviceKeys,
                load: @escaping @Sendable () throws -> (TeamState, TeamKeyring, [String: String])) {
        self.team = team; self.account = account; self.device = device; self.keys = keys; self.load = load
    }

    /// Canal lu sur le serveur de comptes de l'espace.
    public convenience init(client: EspaceTeamClient, team: String) {
        nonisolated(unsafe) let c = client
        self.init(team: team, account: client.accountID, device: client.deviceID, keys: client.keys) {
            let state = try c.verifiedState(team)
            return (state, try c.keyring(team, state: state), state.handles)
        }
    }

    /// Dernier échec de relecture, s'il n'a pas été suivi d'une relecture réussie.
    public var error: String? { lock.withLock { lastError } }

    /// Nom court de ce Mac d'après l'état en cache, sans appel au serveur.
    public var cachedHandle: String? { lock.withLock { cached?.handle(of: account) } }

    /// Le registre a changé depuis ce Mac (approbation, retrait, rôle) : relu au prochain usage, sans attendre.
    public func invalidate() { lock.withLock { mustReload = true; lastLoad = 0 } }

    /// État en cache, relu s'il a vieilli ou si `force`. Un échec de relecture garde l'état précédent : le serveur
    /// de comptes peut être injoignable un moment sans couper les cartes ni les messages.
    public func snapshot(force: Bool = false, now: Int64 = nowMs()) throws -> Snapshot {
        try lock.withLock {
            if let c = cached, !force, !mustReload, now - c.loadedAt < Self.maxAgeMs { return c }
            if force, cached != nil, lastError == nil, now - lastLoad < Self.forceGapMs {
                Thread.sleep(forTimeInterval: Double(Self.forceGapMs - (now - lastLoad)) / 1000)
            } else if now - lastLoad < Self.retryMs, !(force && lastError == nil) {
                if let c = cached { return c }
                if let e = lastError { throw EspaceError.transport(e) }
            }
            lastLoad = nowMs()
            do {
                let (state, keyring, handles) = try load()
                let s = Snapshot(state: state, keyring: keyring, handles: handles, loadedAt: lastLoad)
                cached = s
                lastError = nil
                mustReload = false
                return s
            } catch {
                lastError = "\(error)"
                if let c = cached { return c }
                throw error
            }
        }
    }

    /// Nom court de ce Mac dans l'équipe.
    public func myHandle() throws -> String {
        guard let h = try snapshot().handle(of: account) else { throw EspaceCryptoError.registry("ce compte n'est pas membre de l'équipe") }
        return h
    }

    /// Ouvre avec l'état en cache, et une seule fois de plus après relecture forcée si l'auteur ou l'époque sont
    /// inconnus du cache (membre arrivé, rotation depuis la dernière lecture).
    func withSnapshot<T>(epoch: Int, author: String, _ body: (Snapshot) throws -> T) throws -> T {
        var s = try snapshot()
        if epoch > s.state.epoch || s.state.sender(author, epoch: epoch) == nil {
            s = try snapshot(force: true)
        }
        return try body(s)
    }

    func authorAccount(_ s: Snapshot, device: String, epoch: Int) throws -> String {
        guard let d = s.state.sender(device, epoch: epoch) else { throw EspaceCryptoError.crypto("auteur absent du registre à l'époque \(epoch)") }
        return d.compte
    }

    // MARK: Seau des cartes

    struct KVPlain: Codable { var k: String; var v: String }

    /// Nom opaque d'une clé logique, sous la clé de la première époque : stable d'une rotation à l'autre, pour que
    /// la retraite d'un membre ne fasse pas republier tout le seau. Un membre arrivé après une rotation la détient
    /// aussi (chaque clé déroule la chaîne des précédentes). Un ancien membre pourrait calculer ces noms, mais le
    /// serveur ne le laisse plus entrer dans le compte NATS de l'équipe.
    public func opaqueKey(_ key: String) throws -> String {
        let s = try snapshot()
        guard let first = s.keyring.epochs.first else { throw EspaceCryptoError.unknownEpoch(1) }
        return TeamSealed.opaqueName(key, key: try s.keyring.key(first), team: team)
    }

    /// Entrée scellée pour la clé `key` : nom opaque et valeur (texte JSON, comme l'attend `nats kv put`), scellée
    /// sous la clé de l'époque la plus récente. `usage` sépare les cartes (`kv`) des objets du kit (`kit`).
    public func sealEntry(_ value: Data, key: String, usage: String = kvUsage) throws -> (name: String, value: Data) {
        let s = try snapshot()
        guard let k = s.keyring.latest else { throw EspaceCryptoError.unknownEpoch(s.state.epoch) }
        let plain = try JSONEncoder().encode(KVPlain(k: key, v: String(decoding: value, as: UTF8.self)))
        let box = try TeamSealed.seal(plain, usage: usage, key: k, team: team, author: device, keys: keys)
        return (try opaqueKey(key), try JSONEncoder().encode(box))
    }

    /// Valeur ouverte : clé logique, contenu, nom court, compte et appareil de l'auteur.
    public struct OpenedValue: Sendable {
        public let key: String
        public let value: Data
        public let author: String
        public let authorAccount: String
        public let authorDevice: String
    }

    /// Ouvre une valeur rangée sous le nom opaque `stored`. Refuse une valeur déplacée (clé logique dont le nom
    /// opaque n'est pas `stored`) ou d'un autre usage.
    public func openValue(_ sealed: Data, stored: String, usage: String = kvUsage) throws -> OpenedValue {
        let box = try decode(TeamSealed.self, sealed)
        return try withSnapshot(epoch: box.ep, author: box.dev) { s in
            let plain = try decode(KVPlain.self, try box.open(usage: usage, state: s.state, keyring: s.keyring))
            guard try opaqueKey(plain.k) == stored else { throw EspaceCryptoError.crypto("valeur déplacée d'une autre clé") }
            let acc = try authorAccount(s, device: box.dev, epoch: box.ep)
            guard let h = s.handle(of: acc) else { throw EspaceCryptoError.registry("auteur qui n'est plus membre") }
            return OpenedValue(key: plain.k, value: Data(plain.v.utf8), author: h, authorAccount: acc, authorDevice: box.dev)
        }
    }

    /// L'appareil est-il aujourd'hui celui d'un admin de l'équipe ? (Ce Mac par défaut.)
    public func isAdmin(device id: String? = nil) throws -> Bool { try snapshot().state.isAdmin(device: id ?? device) }

    // MARK: Messages

    /// Mac destinataires d'un contenu pour `to` (nom court) : les siens et ceux de l'expéditeur, qui se relit.
    /// `all` : tous les Mac actifs de l'équipe.
    func recipients(_ to: String) throws -> (Snapshot, [RegistryDevice]) {
        var s = try snapshot()
        // Destinataire inconnu du cache, ou sans Mac inscrit : peut-être vient-il d'arriver.
        if to != "all", s.account(of: to).map({ s.state.devices(ofAccount: $0).isEmpty }) ?? true { s = try snapshot(force: true) }
        if to == "all" { return (s, s.state.activeDevices) }
        guard let acc = s.account(of: to) else {
            let known = s.handles.values.filter { $0 != s.handle(of: account) }.sorted()
            throw EspaceError.invalid("« \(to) » n'est pas membre de l'équipe (membres : \(known.isEmpty ? "aucun autre" : known.joined(separator: ", ")))")
        }
        let theirs = s.state.devices(ofAccount: acc)
        guard !theirs.isEmpty else { throw EspaceError.invalid("« \(to) » n'a encore aucun Mac inscrit au registre de l'équipe") }
        var seen: Set<String> = []
        return (s, (theirs + s.state.devices(ofAccount: account)).filter { seen.insert($0.id).inserted })
    }

    /// Message du bus (texte au format des scripts) pour `to` (nom court, ou `all`). Rend le sujet et le contenu.
    public func sealMessage(_ text: String, to: String) throws -> (subject: String, payload: Data) {
        if to == "all" {
            let s = try snapshot()
            guard let k = s.keyring.latest else { throw EspaceCryptoError.unknownEpoch(s.state.epoch) }
            let box = try TeamSealed.seal(Data(text.utf8), usage: Self.messageUsage, key: k, team: team, author: device, keys: keys)
            return (Self.teamSubject, try JSONEncoder().encode(box))
        }
        let (s, recipients) = try recipients(to)
        let box = try DirectSealed.seal(Data(text.utf8), team: team, epoch: s.state.epoch, author: device, keys: keys, recipients: recipients)
        return (Self.directSubject, try JSONEncoder().encode(box))
    }

    // MARK: Envois

    /// Objets des envois (sessions, fichiers), créés par le serveur pour chaque équipe, effacés après 7 jours.
    public static let sendsBucket = "envois"

    /// Envoi pour `to` (nom court, ou `all`) : une clé à usage unique enveloppée pour chaque Mac destinataire, jamais
    /// la clé d'équipe ; un membre qui quitte l'équipe ne lira pas un envoi qui ne lui était pas destiné.
    public func sealSend(_ data: Data, to: String, chunkSize: Int = 512 << 10) throws -> Data {
        let (s, recipients) = try recipients(to)
        let (m, chunks) = try DirectSealed.sealChunks(data, chunkSize: chunkSize, team: team, epoch: s.state.epoch, author: device,
                                                      keys: keys, recipients: recipients)
        return try EnvoiPacket.encode(manifest: m, chunkSize: chunkSize, chunks: chunks)
    }

    public struct OpenedSend: Sendable {
        public let data: Data
        /// Nom court et compte de l'expéditeur.
        public let author: String
        public let authorAccount: String
    }

    /// Ouvre un envoi destiné à ce Mac, signé par un membre de l'équipe.
    public func openSend(_ packet: Data) throws -> OpenedSend {
        let (m, chunks) = try EnvoiPacket.decode(packet)
        guard m.dest[device] != nil else { throw EspaceCryptoError.crypto("cet envoi n'est pas destiné à ce Mac") }
        return try withSnapshot(epoch: m.ep, author: m.dev) { s in
            let data = try m.openChunks(chunks, state: s.state, me: device, recipient: keys)
            let acc = try authorAccount(s, device: m.dev, epoch: m.ep)
            guard let h = s.handle(of: acc) else { throw EspaceCryptoError.registry("auteur qui n'est plus membre") }
            return OpenedSend(data: data, author: h, authorAccount: acc)
        }
    }

    /// Message ouvert : texte, nom court de l'auteur, identifiant et heure qu'il a signés (`EspaceReplayGuard`).
    public struct OpenedMessage: Sendable, Equatable {
        public let text: String
        public let author: String
        public let id: String
        public let sentAt: Int64
    }

    /// Ouvre un message du flux. nil s'il ne concerne pas ce Mac (message direct entre deux autres membres).
    public func openMessage(_ payload: Data, subject: String) throws -> OpenedMessage? {
        switch subject {
        case Self.teamSubject:
            let box = try decode(TeamSealed.self, payload)
            return try withSnapshot(epoch: box.ep, author: box.dev) { s in
                let text = String(decoding: try box.open(usage: Self.messageUsage, state: s.state, keyring: s.keyring), as: UTF8.self)
                return OpenedMessage(text: text, author: try handle(s, device: box.dev, epoch: box.ep), id: box.id, sentAt: box.t)
            }
        case Self.directSubject:
            let box = try decode(DirectSealed.self, payload)
            guard box.dest[device] != nil else { return nil }
            return try withSnapshot(epoch: box.ep, author: box.dev) { s in
                let text = String(decoding: try box.open(state: s.state, me: device, recipient: keys), as: UTF8.self)
                return OpenedMessage(text: text, author: try handle(s, device: box.dev, epoch: box.ep), id: box.id, sentAt: box.t)
            }
        default:
            throw EspaceCryptoError.format("sujet inattendu \(subject)")
        }
    }

    func handle(_ s: Snapshot, device: String, epoch: Int) throws -> String {
        let acc = try authorAccount(s, device: device, epoch: epoch)
        guard let h = s.handle(of: acc) else { throw EspaceCryptoError.registry("auteur qui n'est plus membre") }
        return h
    }

    func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw EspaceCryptoError.format("contenu illisible") }
    }
}
