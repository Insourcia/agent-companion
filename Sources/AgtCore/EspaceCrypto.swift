import CryptoKit
import Foundation

// Chiffrement de bout en bout de l'espace d'équipe.
//
// - Une clé symétrique par époque, enveloppée en HPKE P-256 pour chaque appareil inscrit au registre.
// - Un registre signé et chaîné : chaque app le rejoue et refuse toute clé d'appareil qui n'y figure pas.
//   Le serveur le stocke et vérifie l'enchaînement, mais ne peut pas le falsifier.
// - Sous-clés par usage (HKDF), signature de chaque contenu par l'appareil qui l'écrit.
// - Messages entre personnes et sessions envoyées : une clé de contenu à usage unique, enveloppée pour les
//   appareils du destinataire et de l'expéditeur, jamais la clé d'équipe.
// - Clé de secours facultative : un « appareil papier » qui reçoit l'enveloppe de chaque époque.
//
// Protocole v2 : ce que le serveur pouvait décider seul est passé
// dans les octets signés du registre.
// - Chaque entrée signe son numéro et l'empreinte de la précédente : rien ne se retire ni ne se réordonne.
// - L'entrée qui ouvre une époque engage sa clé : une enveloppe fabriquée par le serveur ne passe plus.
// - L'adresse de chaque compte est dans le registre : les noms courts ne dépendent plus du serveur.
// - Preuve et attestation d'invitation couvrent l'appareil entier, identifiant et compte compris.
// - Chaque contenu signe un identifiant et son heure : un message republié est reconnu.
// Les entrées v1 ne sont plus lues : une équipe d'avant se recrée.

public enum EspaceCryptoError: Error, Equatable, CustomStringConvertible {
    case registry(String)
    case crypto(String)
    case unknownEpoch(Int)
    case format(String)

    public var description: String {
        switch self {
        case .registry(let m): return "registre : \(m)"
        case .crypto(let m): return "chiffrement : \(m)"
        case .unknownEpoch(let e): return "clé de l'époque \(e) inaccessible"
        case .format(let m): return "format : \(m)"
        }
    }
}

enum Domain {
    static let suite = HPKE.Ciphersuite.P256_SHA256_AES_GCM_256
    static func bytes(_ parts: String...) -> Data { Data(parts.joined(separator: "|").utf8) }
}

// MARK: - Clés publiques d'un appareil

/// Clés publiques d'un appareil telles qu'inscrites au registre (x963 non compressé, base64).
public struct RegistryDevice: Codable, Equatable, Sendable {
    public var id: String
    public var compte: String
    public var cle_accord: String
    public var cle_signature: String
    /// Identifiant de pair libp2p du nœud de cet appareil, pour une équipe en pair à pair : c'est lui que les
    /// autres membres admettent. Absent dans un espace (le serveur fait le lien).
    public var pair: String?

    public init(id: String, compte: String, cle_accord: String, cle_signature: String, pair: String? = nil) {
        self.id = id; self.compte = compte; self.cle_accord = cle_accord; self.cle_signature = cle_signature
        self.pair = pair
    }

    public func agreementKey() throws -> P256.KeyAgreement.PublicKey {
        guard let d = Data(base64Encoded: cle_accord), let k = try? P256.KeyAgreement.PublicKey(x963Representation: d) else {
            throw EspaceCryptoError.format("clé d'accord illisible pour \(id)")
        }
        return k
    }

    public func signingKey() throws -> P256.Signing.PublicKey {
        guard let d = Data(base64Encoded: cle_signature), let k = try? P256.Signing.PublicKey(x963Representation: d) else {
            throw EspaceCryptoError.format("clé de signature illisible pour \(id)")
        }
        return k
    }

    /// Empreinte courte d'un appareil, pour le reconnaître à l'œil dans la liste.
    public var fingerprint: String { EspaceCode.fingerprint(agreement: cle_accord, signing: cle_signature) }

    /// Identifiant et compte entrent dans des octets signés séparés par « | » : ils n'en contiennent pas.
    public var wellFormed: Bool {
        EspaceCode.isIdentifier(id) && EspaceCode.isIdentifier(compte) && (pair.map(EspaceCode.isIdentifier) ?? true)
    }
}

public func verifySignature(_ signature: Data, of message: Data, by device: RegistryDevice) -> Bool {
    guard let key = try? device.signingKey(), let sig = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return false }
    return key.isValidSignature(sig, for: message)
}

// MARK: - Codes : invitation, empreinte, secours

public enum EspaceCode {
    static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ") // base32 de Crockford

    static func base32(_ data: Data) -> String {
        var out = "", buffer = 0, bits = 0
        for b in data {
            buffer = (buffer << 8) | Int(b); bits += 8
            while bits >= 5 { bits -= 5; out.append(alphabet[(buffer >> bits) & 31]) }
        }
        if bits > 0 { out.append(alphabet[(buffer << (5 - bits)) & 31]) }
        return out
    }

    static func unbase32(_ text: String) -> Data? {
        var out = Data(), buffer = 0, bits = 0
        for ch in text.uppercased() {
            let c: Character = ch == "O" ? "0" : (ch == "I" || ch == "L") ? "1" : ch
            guard let v = alphabet.firstIndex(of: c) else { return nil }
            buffer = (buffer << 5) | v; bits += 5
            if bits >= 8 { bits -= 8; out.append(UInt8((buffer >> bits) & 0xFF)) }
            buffer &= (1 << bits) - 1
        }
        return out
    }

    static func grouped(_ s: String, by n: Int = 4) -> String {
        stride(from: 0, to: s.count, by: n).map { i -> String in
            let a = s.index(s.startIndex, offsetBy: i), b = s.index(a, offsetBy: min(n, s.count - i))
            return String(s[a..<b])
        }.joined(separator: "-")
    }

    static func clean(_ s: String) -> String { s.filter { !$0.isWhitespace && $0 != "-" } }

    /// Identifiant rendu par le serveur (compte, appareil, invitation, équipe) : lettres, chiffres, « _ », « - »,
    /// « . », 64 au plus. Rien qui puisse décaler un champ dans des octets signés ou couper une ligne.
    public static func isIdentifier(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 64 && s.utf8.allSatisfy { c in
            (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c == 0x2D || c == 0x2E
        }
    }

    /// Identifiant unique d'un contenu : 128 bits au hasard, en hexadécimal.
    public static func randomID() -> String { SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }.hex }

    /// Adresse admise au registre : de 3 à 254 octets ASCII imprimables, sans espace, sans majuscule, sans « | »,
    /// « " » ni « \ », avec un « @ ». La règle se lit en octets pour que l'app et le serveur (Go) refusent
    /// exactement les mêmes entrées ; une adresse hors ASCII n'entre pas au registre.
    public static func isRegistryEmail(_ s: String) -> Bool {
        let b = Array(s.utf8)
        return b.count >= 3 && b.count <= 254 && b.contains(0x40)
            && b.allSatisfy { $0 > 0x20 && $0 < 0x7F && $0 != 0x7C && $0 != 0x22 && $0 != 0x5C && !($0 >= 0x41 && $0 <= 0x5A) }
    }

    /// Corps d'une entrée du registre : de l'ASCII imprimable sans « \ », donc un JSON sans séquence d'échappement.
    /// Tout ce qu'une entrée porte y tient (identifiants, base64, hexadécimal, adresses), et deux lecteurs JSON ne
    /// peuvent plus diverger sur la même suite d'octets.
    public static func isRegistryBody(_ raw: Data) -> Bool {
        !raw.isEmpty && raw.allSatisfy { $0 >= 0x20 && $0 < 0x7F && $0 != 0x5C }
    }

    /// Adresse saisie, mise à la forme du registre (sans espaces autour, en minuscules) ; nil si elle n'y entre pas.
    public static func normalizedEmail(_ s: String) -> String? {
        let e = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return isRegistryEmail(e) ? e : nil
    }

    /// Nom d'affichage choisi par la personne (équipe en pair à pair, sans adresse) : espaces resserrés, de 1 à 60
    /// caractères, sans caractère de contrôle. Nil s'il n'en reste rien.
    public static func normalizedName(_ s: String) -> String? {
        let n = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !n.isEmpty, n.count <= 60, !n.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return n
    }

    /// Forme d'un nom dans le corps d'une entrée : UTF-8 en base64, car le registre n'admet que de l'ASCII.
    public static func registryName(_ name: String) -> String? {
        normalizedName(name).map { Data($0.utf8).base64EncodedString() }
    }

    /// Nom relu d'une entrée ; nil s'il n'est pas sous sa forme normale.
    public static func name(fromRegistry raw: String) -> String? {
        guard let d = Data(base64Encoded: raw), let s = String(data: d, encoding: .utf8), normalizedName(s) == s else { return nil }
        return s
    }

    public static func fingerprint(agreement: String, signing: String) -> String {
        let h = SHA256.hash(data: Domain.bytes("agco/v1/empreinte", agreement, signing))
        return grouped(base32(Data(h.prefix(10))))
    }
}

/// Secret d'invitation de 128 bits, remis hors bande (oral, message direct). Le serveur n'en reçoit que l'empreinte.
public struct InvitationSecret: Sendable, Equatable {
    public let raw: Data

    public static func generate() -> InvitationSecret {
        InvitationSecret(raw: SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) })
    }

    init(raw: Data) { self.raw = raw }

    public init(code: String) throws {
        guard let d = EspaceCode.unbase32(EspaceCode.clean(code)), d.count >= 16 else {
            throw EspaceCryptoError.format("code d'invitation invalide")
        }
        raw = d.prefix(16)
    }

    /// Forme à transmettre : 26 caractères en groupes de quatre.
    public var code: String { EspaceCode.grouped(EspaceCode.base32(raw)) }

    /// Ce que reçoit le serveur (SHA-256 en hexadécimal).
    public var serverDigest: String { SHA256.hash(data: raw).hex }

    func mac(_ message: Data) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: raw))).hex
    }

    /// Preuve de l'invité : il connaît le secret et lie son appareil entier à l'invitation, identifiant et compte
    /// compris. Sans eux, un serveur de mèche avec l'invité rangeait ses clés sous le compte d'un admin.
    public func proof(invitation: String, device: RegistryDevice) -> String {
        mac(Domain.bytes("agco/v2/preuve", invitation, device.id, device.compte, device.cle_accord, device.cle_signature))
    }

    /// Attestation de l'admin, écrite dans l'entrée d'ajout : elle lie l'état du registre (empreinte de l'entrée
    /// précédente) à l'appareil de l'invité. L'invité, qui connaît le secret, sait ainsi que la chaîne qu'il reçoit
    /// est celle que l'admin a vue, et pas une chaîne fabriquée par le serveur.
    public func attestation(invitation: String, previous: String, device: RegistryDevice) -> String {
        mac(Domain.bytes("agco/v2/attestation", invitation, previous, device.id, device.compte, device.cle_accord, device.cle_signature))
    }

    public func checkProof(_ proof: String, invitation: String, device: RegistryDevice) -> Bool {
        constantTimeEqual(proof.lowercased(), self.proof(invitation: invitation, device: device))
    }
}

func constantTimeEqual(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8), y = Array(b.utf8)
    guard x.count == y.count else { return false }
    var r: UInt8 = 0
    for i in 0..<x.count { r |= x[i] ^ y[i] }
    return r == 0
}

extension Sequence where Element == UInt8 {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

extension SHA256.Digest {
    var hex: String { Array(self).hex }
}

// MARK: - Enveloppes HPKE

/// Destinataire d'une enveloppe : un appareil (Secure Enclave ou logiciel) ou la clé de secours.
public protocol EnvelopeRecipient {
    func openEnvelope(_ blob: String, info: Data) throws -> Data
}

public enum Envelope {
    /// Chiffre `payload` pour une clé d'accord P-256. Forme : base64(enc 65 octets ‖ chiffré).
    public static func seal(_ payload: Data, to key: P256.KeyAgreement.PublicKey, info: Data) throws -> String {
        var sender = try HPKE.Sender(recipientKey: key, ciphersuite: Domain.suite, info: info)
        let ct = try sender.seal(payload)
        return (sender.encapsulatedKey + ct).base64EncodedString()
    }

    static func split(_ blob: String) throws -> (enc: Data, ct: Data) {
        guard let d = Data(base64Encoded: blob), d.count > 65 else { throw EspaceCryptoError.format("enveloppe illisible") }
        return (d.prefix(65), d.dropFirst(65))
    }

    static func open<K: HPKEDiffieHellmanPrivateKey>(_ blob: String, key: K, info: Data) throws -> Data {
        let (enc, ct) = try split(blob)
        do {
            var r = try HPKE.Recipient(privateKey: key, ciphersuite: Domain.suite, info: info, encapsulatedKey: enc)
            return try r.open(ct)
        } catch {
            throw EspaceCryptoError.crypto("enveloppe impossible à ouvrir")
        }
    }

    static func epochInfo(team: String, epoch: Int, recipient: String) -> Data {
        Domain.bytes("agco/v1/enveloppe", team, String(epoch), recipient)
    }

    static func directInfo(team: String, recipient: String) -> Data {
        Domain.bytes("agco/v1/direct", team, recipient)
    }
}

extension DeviceKeys: EnvelopeRecipient {
    public func openEnvelope(_ blob: String, info: Data) throws -> Data {
        switch kind {
        case .secureEnclave:
            return try Envelope.open(blob, key: try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: agreementBlob), info: info)
        case .software:
            return try Envelope.open(blob, key: try P256.KeyAgreement.PrivateKey(rawRepresentation: agreementBlob), info: info)
        }
    }

    /// Ce que l'appareil inscrit au registre.
    public func registryDevice(id: String, account: String) throws -> RegistryDevice {
        let pk = try publicKeys()
        return RegistryDevice(id: id, compte: account, cle_accord: pk.agreement, cle_signature: pk.signing)
    }
}

/// Clé de secours : un appareil papier qui reçoit l'enveloppe de chaque époque. Se note une fois, se range hors
/// du Mac. Sert à relire le kit quand tous les appareils sont perdus.
public struct RecoveryKey: EnvelopeRecipient, Sendable {
    public static let recipientID = "secours"
    let key: P256.KeyAgreement.PrivateKey

    public static func generate() -> RecoveryKey { RecoveryKey(key: P256.KeyAgreement.PrivateKey()) }

    public init(text: String) throws {
        let t = EspaceCode.clean(text)
        guard t.uppercased().hasPrefix("SECOURS"), let d = EspaceCode.unbase32(String(t.dropFirst(7))), d.count >= 32,
              let k = try? P256.KeyAgreement.PrivateKey(rawRepresentation: d.prefix(32)) else {
            throw EspaceCryptoError.format("clé de secours invalide")
        }
        key = k
    }

    init(key: P256.KeyAgreement.PrivateKey) { self.key = key }

    /// Forme à noter : « SECOURS- » puis 52 caractères en groupes de quatre.
    public var text: String { "SECOURS-" + EspaceCode.grouped(EspaceCode.base32(key.rawRepresentation)) }

    public var publicKey: String { key.publicKey.x963Representation.base64EncodedString() }

    public func openEnvelope(_ blob: String, info: Data) throws -> Data { try Envelope.open(blob, key: key, info: info) }
}

// MARK: - Clés d'époque

public struct EpochKey: Sendable {
    public let epoch: Int
    let key: SymmetricKey

    public static func generate(epoch: Int) -> EpochKey { EpochKey(epoch: epoch, key: SymmetricKey(size: .bits256)) }

    init(epoch: Int, key: SymmetricKey) { self.epoch = epoch; self.key = key }

    init(epoch: Int, raw: Data) throws {
        guard raw.count == 32 else { throw EspaceCryptoError.crypto("clé d'époque de taille inattendue") }
        self.init(epoch: epoch, key: SymmetricKey(data: raw))
    }

    var raw: Data { key.withUnsafeBytes { Data($0) } }

    /// Sous-clé par usage : `cartes`, `kit`, `salle`, `noms`, `chaine`… Un usage ne lit jamais les données d'un autre.
    public func subkey(_ usage: String, team: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: Data(team.utf8), info: Domain.bytes("agco/v1/usage", usage), outputByteCount: 32)
    }

    /// Engagement de la clé, écrit dans l'entrée signée qui ouvre l'époque. HPKE en mode de base ne prouve pas qui
    /// a fait une enveloppe : c'est cet engagement, signé par un membre, qui dit quelle clé est la bonne. Une clé
    /// obtenue d'une enveloppe, de la chaîne ou de la clé de secours n'est gardée que si elle le reproduit.
    public func commitment(team: String) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: Domain.bytes("agco/v2/engagement", team, String(epoch)),
                                             using: subkey("engagement", team: team))).hex
    }

    public func envelope(team: String, for device: RegistryDevice) throws -> String {
        try Envelope.seal(raw, to: try device.agreementKey(), info: Envelope.epochInfo(team: team, epoch: epoch, recipient: device.id))
    }

    public func envelope(team: String, forRecovery publicKey: String) throws -> String {
        guard let d = Data(base64Encoded: publicKey), let k = try? P256.KeyAgreement.PublicKey(x963Representation: d) else {
            throw EspaceCryptoError.format("clé publique de secours illisible")
        }
        return try Envelope.seal(raw, to: k, info: Envelope.epochInfo(team: team, epoch: epoch, recipient: RecoveryKey.recipientID))
    }

    public static func open(_ blob: String, team: String, epoch: Int, recipientID: String, with r: EnvelopeRecipient) throws -> EpochKey {
        try EpochKey(epoch: epoch, raw: try r.openEnvelope(blob, info: Envelope.epochInfo(team: team, epoch: epoch, recipient: recipientID)))
    }

    /// L'époque précédente scellée sous celle-ci, écrite dans l'entrée qui ouvre la nouvelle époque : les membres
    /// restants relisent l'historique, le partant ne lit pas l'avenir.
    func chain(_ previous: EpochKey, team: String) throws -> String {
        try AES.GCM.seal(previous.raw, using: subkey("chaine", team: team),
                         authenticating: Domain.bytes("agco/v1/chaine", team, String(previous.epoch))).combined!.base64EncodedString()
    }

    func unchain(_ blob: String, team: String) throws -> EpochKey {
        guard let d = Data(base64Encoded: blob), let box = try? AES.GCM.SealedBox(combined: d),
              let raw = try? AES.GCM.open(box, using: subkey("chaine", team: team),
                                          authenticating: Domain.bytes("agco/v1/chaine", team, String(epoch - 1))) else {
            throw EspaceCryptoError.crypto("chaîne de l'époque \(epoch - 1) illisible")
        }
        return try EpochKey(epoch: epoch - 1, raw: raw)
    }
}

// MARK: - Registre

/// Corps d'une entrée du registre. Les octets signés sont ceux que le serveur stocke : pas de canonisation à refaire.
public struct RegistryBody: Codable, Equatable, Sendable {
    public static let version = 2

    public enum Kind: String, Codable, Sendable {
        case creation, ajout, retrait, role, epoque, secours
    }

    public struct Role: Codable, Equatable, Sendable {
        public var compte: String
        public var admin: Bool
    }

    public var v = RegistryBody.version
    public var equipe: String
    /// Numéro de l'entrée (1 pour la création) et empreinte de la précédente (vide pour la création). Signés : le
    /// serveur ne peut ni retirer ni réordonner une entrée sans casser une signature.
    public var seq = 0
    public var precedent = ""
    public var type: Kind
    public var auteur: String
    public var date: Int64
    public var appareils: [RegistryDevice]?
    /// Compte → adresse, pour chaque compte qui entre au registre (création, ajout). Les noms courts en viennent.
    public var adresses: [String: String]?
    /// Compte → nom d'affichage (`EspaceCode.registryName`), à la place de l'adresse dans une équipe en pair à pair.
    public var noms: [String: String]?
    public var admins: [String]?
    public var retires: [String]?
    public var comptes_retires: [String]?
    public var role: Role?
    public var epoque: Int?
    /// Engagement de la clé de l'époque ouverte (`EpochKey.commitment`).
    public var engagement: String?
    /// L'époque précédente scellée sous la nouvelle.
    public var chaine: String?
    /// Clé publique de secours (entrée `secours`).
    public var cle_secours: String?
    /// Enveloppe de la nouvelle époque (ou de l'époque courante, entrée `secours`) pour la clé de secours.
    public var enveloppe_secours: String?
    public var invitation: String?
    public var attestation: String?

    public init(equipe: String, type: Kind, auteur: String, date: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        self.equipe = equipe; self.type = type; self.auteur = auteur; self.date = date
    }

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }
}

/// Entrée telle que la rend le serveur. `seq`, `precedent` et `empreinte` répètent ce que le corps signé dit déjà :
/// seul le corps fait foi.
public struct RegistryRecord: Codable, Equatable, Sendable {
    public var seq: Int
    public var precedent: String
    public var empreinte: String
    public var entree: String
    public var signature: String
    public var appareil: String

    public init(seq: Int, precedent: String, empreinte: String, entree: String, signature: String, appareil: String) {
        self.seq = seq; self.precedent = precedent; self.empreinte = empreinte; self.entree = entree
        self.signature = signature; self.appareil = appareil
    }
}

/// Entrée prête à déposer : `entree` et `signature` du `POST /v1/equipes/{eq}/registre`.
public struct SignedEntry: Sendable {
    public let seq: Int
    public let previous: String
    public let body: Data
    public let signature: Data

    public var digest: String { SHA256.hash(data: body).hex }

    /// Corps du dépôt. Les enveloppes partent avec l'entrée qui les justifie : celles de l'époque qu'elle ouvre, pour
    /// chaque appareil actif, ou celles de l'époque en cours pour les appareils qu'elle ajoute. Le serveur les range
    /// dans la même écriture et n'en accepte par aucune autre voie.
    public func request(epoch: Int? = nil, envelopes: [String: String] = [:]) -> [String: Any] {
        var r: [String: Any] = ["entree": body.base64EncodedString(), "signature": signature.base64EncodedString()]
        if let epoch, !envelopes.isEmpty { r["epoque"] = epoch; r["enveloppes"] = envelopes }
        return r
    }

    public func record(device: String) -> RegistryRecord {
        RegistryRecord(seq: seq, precedent: previous, empreinte: digest, entree: body.base64EncodedString(),
                       signature: signature.base64EncodedString(), appareil: device)
    }
}

/// Dernière entrée du registre que ce Mac a vérifiée. Il refuse ensuite tout registre qui ne la contient pas : un
/// registre plus court (d'avant un retrait), ou un autre.
public struct RegistryHead: Codable, Equatable, Sendable {
    public var seq: Int
    public var empreinte: String
    public var epoque: Int

    public init(seq: Int, empreinte: String, epoque: Int) { self.seq = seq; self.empreinte = empreinte; self.epoque = epoque }
}

/// État de l'équipe obtenu en rejouant le registre depuis la création. Toute entrée non conforme arrête le rejeu.
public struct TeamState: Sendable {
    public struct Member: Sendable, Equatable {
        public var device: RegistryDevice
        /// Époque à partir de laquelle l'appareil n'écrit plus (son retrait l'a ouverte). `nil` s'il est actif.
        public var removedAt: Int?
        /// Date de l'entrée qui l'a retiré : un contenu signé après cette date n'est pas de lui.
        public var removedOn: Int64?
        public var active: Bool { removedAt == nil }
    }

    public let team: String
    public private(set) var genesis = ""
    public private(set) var head = ""
    public private(set) var seq = 0
    public private(set) var epoch = 0
    public private(set) var devices: [String: Member] = [:]
    public private(set) var admins: Set<String> = []
    /// Compte → adresse, telle qu'un membre l'a signée à l'entrée du compte.
    public private(set) var emails: [String: String] = [:]
    /// Compte → nom d'affichage, pour une équipe en pair à pair (à la place de l'adresse).
    public private(set) var names: [String: String] = [:]
    /// Époque → engagement de sa clé.
    public private(set) var commitments: [Int: String] = [:]
    public private(set) var recoveryKey: String?
    /// Époque n → époque n-1 scellée sous n.
    public private(set) var chains: [Int: String] = [:]
    /// Époque → enveloppe pour la clé de secours.
    public private(set) var recoveryEnvelopes: [Int: String] = [:]
    /// Appareil → appareil qui l'a inscrit.
    public private(set) var addedBy: [String: String] = [:]
    /// Invitation → (appareil inscrit, empreinte de l'entrée précédente, attestation).
    public private(set) var attestations: [String: (device: String, previous: String, attestation: String)] = [:]
    /// Empreinte de chaque entrée, dans l'ordre.
    public private(set) var digests: [String] = []

    public init(team: String) { self.team = team }

    public var activeDevices: [RegistryDevice] { devices.values.filter(\.active).map(\.device).sorted { $0.id < $1.id } }
    public var activeAccounts: Set<String> { Set(activeDevices.map(\.compte)) }
    public func isAdmin(device id: String) -> Bool { devices[id].map { $0.active && admins.contains($0.device.compte) } ?? false }

    /// Tête de ce registre, à retenir sur le Mac qui l'a vérifié.
    public var headMark: RegistryHead { RegistryHead(seq: seq, empreinte: head, epoque: epoch) }

    /// Ce registre prolonge-t-il celui dont ce Mac a retenu la tête ?
    public func extends(_ seen: RegistryHead) -> Bool {
        seen.seq >= 1 && seen.seq <= digests.count && digests[seen.seq - 1] == seen.empreinte
    }

    /// Compte → nom court sur le bus (`victor`), calculé sur les comptes qui ont un appareil actif.
    public var handles: [String: String] {
        EspaceHandles.assign(activeAccounts.compactMap { a in (emails[a] ?? names[a]).map { (a, $0) } })
    }

    /// Nom à montrer pour un compte : son nom d'affichage, sinon son adresse.
    public func label(account: String) -> String? { names[account] ?? emails[account] }

    /// Rejoue une liste d'entrées dans l'ordre. `anchor` : empreinte de la création connue de ce Mac (épinglée
    /// à la création de l'équipe ou à l'arrivée par un code).
    public static func replay(_ records: [RegistryRecord], team: String, anchor: String? = nil) throws -> TeamState {
        var s = TeamState(team: team)
        for r in records { try s.apply(r) }
        if let anchor, s.genesis != anchor { throw EspaceCryptoError.registry("la création ne correspond pas à celle connue de ce Mac") }
        return s
    }

    public mutating func apply(_ r: RegistryRecord) throws {
        func fail(_ m: String) -> EspaceCryptoError { .registry("entrée \(r.seq) : \(m)") }
        guard let raw = Data(base64Encoded: r.entree), let sig = Data(base64Encoded: r.signature) else { throw fail("base64 illisible") }
        let digest = SHA256.hash(data: raw).hex
        guard EspaceCode.isRegistryBody(raw) else { throw fail("corps hors du jeu de caractères du registre") }
        let b: RegistryBody
        do { b = try JSONDecoder().decode(RegistryBody.self, from: raw) } catch { throw fail("corps illisible") }
        guard b.v == RegistryBody.version else {
            throw fail(b.v < RegistryBody.version ? "équipe créée avant le protocole v2 : elle se recrée, son registre n'est plus lu" : "version inconnue")
        }
        guard b.equipe == team else { throw fail("autre équipe") }
        // L'ordre est celui que l'auteur a signé, pas celui que le serveur présente.
        guard b.seq == seq + 1, r.seq == b.seq else { throw fail("numéro inattendu") }
        guard b.precedent == head else { throw fail("ne suit pas l'entrée précédente") }
        guard b.auteur == r.appareil else { throw fail("auteur différent de l'appareil déposant") }

        var next = self
        /// Inscrit des appareils avec l'adresse de leur compte : celle déjà connue, sinon celle que l'entrée donne.
        func enroll(_ devs: [RegistryDevice], into next: inout TeamState) throws {
            for d in devs {
                guard d.wellFormed else { throw fail("identifiant d'appareil ou de compte inattendu") }
                guard next.devices[d.id] == nil else { throw fail("appareil déjà inscrit : \(d.id)") }
                _ = try d.agreementKey(); _ = try d.signingKey()
                if next.emails[d.compte] == nil && next.names[d.compte] == nil {
                    if let email = b.adresses?[d.compte] {
                        guard EspaceCode.isRegistryEmail(email) else { throw fail("compte sans adresse : \(d.compte)") }
                        guard !next.emails.values.contains(email) else { throw fail("adresse déjà prise par un autre compte") }
                        next.emails[d.compte] = email
                    } else if let raw = b.noms?[d.compte] {
                        guard let name = EspaceCode.name(fromRegistry: raw) else { throw fail("nom illisible pour \(d.compte)") }
                        next.names[d.compte] = name
                    } else {
                        throw fail("compte sans adresse : \(d.compte)")
                    }
                }
                next.devices[d.id] = Member(device: d)
                next.addedBy[d.id] = b.auteur
            }
            for (account, email) in b.adresses ?? [:] where next.emails[account] != email {
                throw fail("adresse d'un compte déjà inscrit ou absent de l'entrée")
            }
            for (account, raw) in b.noms ?? [:] where next.names[account] == nil || EspaceCode.registryName(next.names[account]!) != raw
                || b.adresses?[account] != nil {
                throw fail("nom d'un compte déjà inscrit ou absent de l'entrée")
            }
        }
        /// Une entrée qui ouvre une époque engage sa clé.
        func open(_ e: Int, in next: inout TeamState) throws {
            guard let c = b.engagement, c.utf8.count == 64 else { throw fail("époque ouverte sans engagement de sa clé") }
            next.epoch = e
            next.commitments[e] = c
            try next.setRecovery(b, epoch: e)
        }

        if seq == 0 {
            guard b.type == .creation, let devs = b.appareils, let author = devs.first(where: { $0.id == b.auteur }) else {
                throw fail("la première entrée doit être une création signée par un de ses appareils")
            }
            guard verifySignature(sig, of: raw, by: author) else { throw fail("signature invalide") }
            guard b.epoque == 1, let admins = b.admins, admins.contains(author.compte) else { throw fail("création sans époque 1 ni admin") }
            try enroll(devs, into: &next)
            next.admins = Set(admins)
            next.genesis = digest
            try open(1, in: &next)
        } else {
            guard let author = devices[b.auteur], author.active else { throw fail("auteur inconnu ou retiré") }
            guard verifySignature(sig, of: raw, by: author.device) else { throw fail("signature invalide") }
            let isAdmin = admins.contains(author.device.compte)
            switch b.type {
            case .creation:
                throw fail("seconde création")
            case .ajout:
                guard let devs = b.appareils, !devs.isEmpty else { throw fail("ajout vide") }
                for d in devs {
                    guard isAdmin || d.compte == author.device.compte else { throw fail("seul un admin ajoute l'appareil d'un autre compte") }
                }
                try enroll(devs, into: &next)
                if let inv = b.invitation, let att = b.attestation, let d = devs.first {
                    next.attestations[inv] = (d.id, b.precedent, att)
                }
            case .retrait:
                // Un retrait ouvre une époque : celui qui l'écrit en choisit la clé et la distribue. C'est réservé
                // aux admins, sans quoi un membre laisserait l'équipe sur une époque dont personne n'a la clé.
                guard isAdmin else { throw fail("retrait réservé aux admins") }
                let ids = b.retires ?? [], accounts = b.comptes_retires ?? []
                guard !ids.isEmpty || !accounts.isEmpty else { throw fail("retrait vide") }
                guard let e = b.epoque, e == epoch + 1 else { throw fail("un retrait ouvre l'époque suivante") }
                guard b.chaine != nil else { throw fail("retrait sans chaîne vers l'époque précédente") }
                for id in ids {
                    guard let m = devices[id], m.active else { throw fail("appareil inconnu ou déjà retiré : \(id)") }
                    next.devices[id]?.removedAt = e
                    next.devices[id]?.removedOn = b.date
                }
                for acc in accounts {
                    for (id, m) in devices where m.device.compte == acc && m.active {
                        next.devices[id]?.removedAt = e
                        next.devices[id]?.removedOn = b.date
                    }
                    next.admins.remove(acc)
                }
                guard !next.admins.intersection(next.activeAccounts).isEmpty else { throw fail("l'équipe n'aurait plus d'admin") }
                next.chains[e] = b.chaine
                try open(e, in: &next)
            case .epoque:
                guard isAdmin else { throw fail("rotation réservée aux admins") }
                guard let e = b.epoque, e == epoch + 1, let c = b.chaine else { throw fail("une rotation ouvre l'époque suivante avec sa chaîne") }
                next.chains[e] = c
                try open(e, in: &next)
            case .role:
                guard isAdmin else { throw fail("changement de rôle réservé aux admins") }
                guard let role = b.role, activeAccounts.contains(role.compte) else { throw fail("rôle d'un compte absent") }
                if role.admin { next.admins.insert(role.compte) } else { next.admins.remove(role.compte) }
                guard !next.admins.intersection(next.activeAccounts).isEmpty else { throw fail("l'équipe n'aurait plus d'admin") }
            case .secours:
                guard isAdmin else { throw fail("clé de secours réservée aux admins") }
                guard let k = b.cle_secours, b.enveloppe_secours != nil else { throw fail("clé de secours sans enveloppe") }
                next.recoveryKey = k
                next.recoveryEnvelopes[epoch] = b.enveloppe_secours
            }
        }
        next.seq = b.seq
        next.head = digest
        next.digests.append(digest)
        self = next
    }

    private mutating func setRecovery(_ b: RegistryBody, epoch e: Int) throws {
        if let k = b.cle_secours { recoveryKey = k }
        if recoveryKey != nil {
            guard let env = b.enveloppe_secours else { throw EspaceCryptoError.registry("nouvelle époque sans enveloppe pour la clé de secours") }
            recoveryEnvelopes[e] = env
        }
    }

    /// Vérifie, côté invité, que l'admin a attesté cette chaîne avec le secret d'invitation.
    public func checkAttestation(invitation: String, secret: InvitationSecret, device: RegistryDevice) -> Bool {
        guard let a = attestations[invitation], a.device == device.id else { return false }
        return constantTimeEqual(a.attestation, secret.attestation(invitation: invitation, previous: a.previous, device: device))
    }

    /// Appareil émetteur valide pour un contenu de l'époque `epoch`, signé à la date `at` : inscrit, pas encore
    /// retiré à cette époque, et pas daté d'après son retrait (un appareil volé puis retiré garde les clés des
    /// époques qu'il a connues).
    public func sender(_ id: String, epoch e: Int, at: Int64? = nil) -> RegistryDevice? {
        guard let m = devices[id] else { return nil }
        if let r = m.removedAt, e >= r { return nil }
        if let on = m.removedOn, let at, at >= on { return nil }
        return m.device
    }

    /// Empreinte courte de l'équipe (sa création), à comparer entre deux Mac.
    public var fingerprint: String { EspaceCode.grouped(EspaceCode.base32(Data(SHA256.hash(data: Data(genesis.utf8)).prefix(10)))) }

    public func devices(ofAccount account: String) -> [RegistryDevice] {
        activeDevices.filter { $0.compte == account }
    }
}

// MARK: - Écriture d'entrées

/// Fabrique les entrées du registre et les enveloppes qui les accompagnent, pour un appareil auteur.
public struct RegistryWriter {
    public let team: String
    public let me: RegistryDevice
    public let keys: DeviceKeys

    public init(team: String, me: RegistryDevice, keys: DeviceKeys) { self.team = team; self.me = me; self.keys = keys }

    /// Signe le corps après lui avoir donné sa place : numéro suivant et empreinte de la tête.
    func sign(_ body: RegistryBody, after state: TeamState?) throws -> SignedEntry {
        var b = body
        b.seq = (state?.seq ?? 0) + 1
        b.precedent = state?.head ?? ""
        let raw = try b.encoded()
        guard EspaceCode.isRegistryBody(raw) else { throw EspaceCryptoError.format("l'entrée porte un caractère que le registre n'admet pas") }
        return SignedEntry(seq: b.seq, previous: b.precedent, body: raw, signature: try keys.sign(raw))
    }

    /// Création : ce Mac est le premier appareil et le premier admin, sous l'adresse `email` de son compte. Rend
    /// l'entrée, la clé de l'époque 1 et ses enveloppes.
    public func creation(email: String, recovery: RecoveryKey? = nil) throws -> (entry: SignedEntry, key: EpochKey, envelopes: [String: String]) {
        guard let email = EspaceCode.normalizedEmail(email) else { throw EspaceCryptoError.format("adresse du compte invalide") }
        let k = EpochKey.generate(epoch: 1)
        var b = RegistryBody(equipe: team, type: .creation, auteur: me.id)
        b.appareils = [me]
        b.adresses = [me.compte: email]
        b.admins = [me.compte]
        b.epoque = 1
        b.engagement = k.commitment(team: team)
        if let recovery {
            b.cle_secours = recovery.publicKey
            b.enveloppe_secours = try k.envelope(team: team, forRecovery: recovery.publicKey)
        }
        return (try sign(b, after: nil), k, [me.id: try k.envelope(team: team, for: me)])
    }

    /// Création d'une équipe en pair à pair : comme `creation(email:)`, sous le nom d'affichage de la personne.
    public func creation(name: String, recovery: RecoveryKey? = nil) throws -> (entry: SignedEntry, key: EpochKey, envelopes: [String: String]) {
        guard let n = EspaceCode.registryName(name) else { throw EspaceCryptoError.format("nom d'affichage invalide") }
        let k = EpochKey.generate(epoch: 1)
        var b = RegistryBody(equipe: team, type: .creation, auteur: me.id)
        b.appareils = [me]
        b.noms = [me.compte: n]
        b.admins = [me.compte]
        b.epoque = 1
        b.engagement = k.commitment(team: team)
        if let recovery {
            b.cle_secours = recovery.publicKey
            b.enveloppe_secours = try k.envelope(team: team, forRecovery: recovery.publicKey)
        }
        return (try sign(b, after: nil), k, [me.id: try k.envelope(team: team, for: me)])
    }

    /// Ajout d'appareils (un invité, ou un autre Mac du même compte), avec leurs enveloppes de l'époque courante.
    /// `emails` : adresse de chaque compte qui entre au registre avec eux.
    /// `names` : nom d'affichage de chaque compte qui entre, dans une équipe en pair à pair.
    public func add(_ devices: [RegistryDevice], emails: [String: String] = [:], names: [String: String] = [:], state: TeamState,
                    current: EpochKey, invitation: (id: String, secret: InvitationSecret)? = nil) throws -> (entry: SignedEntry, envelopes: [String: String]) {
        var b = RegistryBody(equipe: team, type: .ajout, auteur: me.id)
        b.appareils = devices
        var fresh: [String: String] = [:], freshNames: [String: String] = [:]
        for d in devices where state.emails[d.compte] == nil && state.names[d.compte] == nil && fresh[d.compte] == nil && freshNames[d.compte] == nil {
            if let n = names[d.compte] {
                guard let r = EspaceCode.registryName(n) else { throw EspaceCryptoError.format("nom du compte \(d.compte) invalide") }
                freshNames[d.compte] = r
                continue
            }
            guard let e = emails[d.compte].flatMap(EspaceCode.normalizedEmail) else { throw EspaceCryptoError.format("adresse du compte \(d.compte) absente") }
            fresh[d.compte] = e
        }
        if !fresh.isEmpty { b.adresses = fresh }
        if !freshNames.isEmpty { b.noms = freshNames }
        if let invitation, let d = devices.first {
            b.invitation = invitation.id
            b.attestation = invitation.secret.attestation(invitation: invitation.id, previous: state.head, device: d)
        }
        var env: [String: String] = [:]
        for d in devices { env[d.id] = try current.envelope(team: team, for: d) }
        return (try sign(b, after: state), env)
    }

    /// Retrait d'appareils ou de comptes : nouvelle époque, enveloppée pour chaque appareil restant.
    public func remove(devices ids: [String] = [], accounts: [String] = [], state: TeamState,
                       current: EpochKey) throws -> (entry: SignedEntry, key: EpochKey, envelopes: [String: String]) {
        var b = RegistryBody(equipe: team, type: .retrait, auteur: me.id)
        if !ids.isEmpty { b.retires = ids }
        if !accounts.isEmpty { b.comptes_retires = accounts }
        let remaining = state.activeDevices.filter { !ids.contains($0.id) && !accounts.contains($0.compte) }
        return try rotate(b, remaining: remaining, state: state, current: current)
    }

    /// Rotation simple (périodique, ou après un doute sur un appareil).
    public func rotation(state: TeamState, current: EpochKey) throws -> (entry: SignedEntry, key: EpochKey, envelopes: [String: String]) {
        try rotate(RegistryBody(equipe: team, type: .epoque, auteur: me.id), remaining: state.activeDevices, state: state, current: current)
    }

    func rotate(_ body: RegistryBody, remaining: [RegistryDevice], state: TeamState,
                current: EpochKey) throws -> (entry: SignedEntry, key: EpochKey, envelopes: [String: String]) {
        guard current.epoch == state.epoch else { throw EspaceCryptoError.crypto("clé courante d'une autre époque") }
        var b = body
        let k = EpochKey.generate(epoch: state.epoch + 1)
        b.epoque = k.epoch
        b.engagement = k.commitment(team: team)
        b.chaine = try k.chain(current, team: team)
        if let r = state.recoveryKey { b.enveloppe_secours = try k.envelope(team: team, forRecovery: r) }
        var env: [String: String] = [:]
        for d in remaining { env[d.id] = try k.envelope(team: team, for: d) }
        return (try sign(b, after: state), k, env)
    }

    public func setRole(account: String, admin: Bool, state: TeamState) throws -> SignedEntry {
        var b = RegistryBody(equipe: team, type: .role, auteur: me.id)
        b.role = .init(compte: account, admin: admin)
        return try sign(b, after: state)
    }

    public func setRecovery(_ recovery: RecoveryKey, state: TeamState, current: EpochKey) throws -> SignedEntry {
        var b = RegistryBody(equipe: team, type: .secours, auteur: me.id)
        b.cle_secours = recovery.publicKey
        b.enveloppe_secours = try current.envelope(team: team, forRecovery: recovery.publicKey)
        return try sign(b, after: state)
    }
}

// MARK: - Trousseau d'époques

/// Clés d'époque accessibles à un appareil : ses enveloppes, plus la chaîne du registre pour remonter le temps.
/// Aucune clé n'y entre sans reproduire l'engagement que le registre porte pour son époque.
public struct TeamKeyring: Sendable {
    public let team: String
    var keys: [Int: EpochKey] = [:]
    /// Époques dont l'enveloppe s'ouvre sur une clé que le registre n'a pas engagée : le serveur, ou un membre, a
    /// remplacé l'enveloppe. À dire à l'utilisateur.
    public private(set) var refused: [Int] = []

    public init(team: String) { self.team = team }

    public init(state: TeamState, envelopes: [Int: String], recipientID: String, recipient: EnvelopeRecipient) throws {
        team = state.team
        for (e, blob) in envelopes.sorted(by: { $0.key < $1.key }) where e <= state.epoch {
            guard let k = try? EpochKey.open(blob, team: team, epoch: e, recipientID: recipientID, with: recipient) else { continue }
            if Self.committed(k, in: state) { keys[e] = k } else { refused.append(e) }
        }
        fill(from: state)
    }

    /// Ouverture par la clé de secours : les enveloppes sont dans le registre.
    public init(state: TeamState, recovery: RecoveryKey) throws {
        team = state.team
        for (e, blob) in state.recoveryEnvelopes {
            if let k = try? EpochKey.open(blob, team: team, epoch: e, recipientID: RecoveryKey.recipientID, with: recovery),
               Self.committed(k, in: state) { keys[e] = k }
        }
        guard !keys.isEmpty else { throw EspaceCryptoError.crypto("aucune enveloppe ne s'ouvre avec cette clé de secours") }
        fill(from: state)
    }

    static func committed(_ k: EpochKey, in state: TeamState) -> Bool {
        guard let c = state.commitments[k.epoch] else { return false }
        return constantTimeEqual(c, k.commitment(team: state.team))
    }

    public mutating func insert(_ k: EpochKey) { keys[k.epoch] = k }

    /// Complète les époques antérieures en déroulant les chaînes. Une chaîne illisible, ou qui mène à une clé que le
    /// registre n'a pas engagée, arrête la remontée : l'époque est notée refusée, les suivantes restent lisibles.
    mutating func fill(from state: TeamState) {
        var e = keys.keys.max() ?? 0
        while e > 1 {
            if keys[e - 1] == nil, let k = keys[e], let c = state.chains[e] {
                if let previous = try? k.unchain(c, team: team), Self.committed(previous, in: state) {
                    keys[e - 1] = previous
                } else if !refused.contains(e - 1) {
                    refused.append(e - 1)
                }
            }
            e -= 1
        }
        refused.sort()
    }

    public func key(_ epoch: Int) throws -> EpochKey {
        guard let k = keys[epoch] else { throw EspaceCryptoError.unknownEpoch(epoch) }
        return k
    }

    public var latest: EpochKey? { keys.values.max { $0.epoch < $1.epoch } }
    public var epochs: [Int] { keys.keys.sorted() }
}

// MARK: - Contenu d'équipe (cartes, kit, salles)

/// Contenu lisible par toute l'équipe à une époque, signé par l'appareil qui l'écrit.
public struct TeamSealed: Codable, Equatable, Sendable {
    public static let version = 2

    public var v = TeamSealed.version
    public var ep: Int
    public var dev: String
    public var u: String
    /// Identifiant unique et heure d'écriture (ms), dans les octets signés : un contenu republié se reconnaît.
    public var id: String
    public var t: Int64
    public var c: String
    public var s: String

    static func header(team: String, usage: String, epoch: Int, device: String, id: String, t: Int64) -> Data {
        Domain.bytes("agco/v2/scelle", team, usage, String(epoch), device, id, String(t))
    }

    public static func seal(_ plaintext: Data, usage: String, key: EpochKey, team: String, author: String, keys: DeviceKeys,
                            now: Int64 = nowMs()) throws -> TeamSealed {
        let id = EspaceCode.randomID()
        let h = header(team: team, usage: usage, epoch: key.epoch, device: author, id: id, t: now)
        let box = try AES.GCM.seal(plaintext, using: key.subkey(usage, team: team), authenticating: h)
        let combined = box.combined!
        return TeamSealed(ep: key.epoch, dev: author, u: usage, id: id, t: now, c: combined.base64EncodedString(),
                          s: try keys.sign(h + combined).base64EncodedString())
    }

    /// Vérifie la signature contre le registre, puis déchiffre. `usage` attendu par l'appelant : un contenu
    /// d'un autre usage est refusé. Après ouverture, `id` et `t` sont ceux que l'auteur a signés.
    public func open(usage: String, state: TeamState, keyring: TeamKeyring) throws -> Data {
        guard v == Self.version, u == usage, EspaceCode.isIdentifier(id) else { throw EspaceCryptoError.format("version ou usage inattendus") }
        guard let author = state.sender(dev, epoch: ep, at: t) else { throw EspaceCryptoError.crypto("auteur absent du registre à l'époque \(ep)") }
        guard let combined = Data(base64Encoded: c), let sig = Data(base64Encoded: s) else { throw EspaceCryptoError.format("scellé illisible") }
        let h = Self.header(team: state.team, usage: u, epoch: ep, device: dev, id: id, t: t)
        guard verifySignature(sig, of: h + combined, by: author) else { throw EspaceCryptoError.crypto("signature invalide") }
        guard let box = try? AES.GCM.SealedBox(combined: combined),
              let pt = try? AES.GCM.open(box, using: try keyring.key(ep).subkey(u, team: state.team), authenticating: h) else {
            throw EspaceCryptoError.crypto("déchiffrement impossible")
        }
        return pt
    }

    /// Nom opaque pour une clé KV ou un sujet : HMAC sous la sous-clé `noms`, sans rien dire du contenu.
    public static func opaqueName(_ name: String, key: EpochKey, team: String) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: Data(name.utf8), using: key.subkey("noms", team: team)).prefix(16)).hex
    }
}

// MARK: - Contenu pour des destinataires (messages directs, sessions envoyées)

/// Contenu chiffré par une clé à usage unique, enveloppée pour les seuls appareils destinataires.
public struct DirectSealed: Codable, Equatable, Sendable {
    public static let version = 2

    public var v = DirectSealed.version
    /// Époque du registre à l'envoi : l'auteur devait y être inscrit.
    public var ep: Int
    public var dev: String
    /// Identifiant unique et heure d'écriture (ms), dans les octets signés : un contenu republié se reconnaît.
    public var id: String
    public var t: Int64
    /// Appareil destinataire → enveloppe de la clé de contenu.
    public var dest: [String: String]
    /// Contenu (petit message), ou vide pour un envoi découpé.
    public var c: String
    /// Envoi découpé : nombre de morceaux et SHA-256 de leur concaténation.
    public var morceaux: Int?
    public var condensat: String?
    public var s: String

    func signedBytes(team: String) -> Data {
        var d = Domain.bytes("agco/v2/direct", team, String(ep), dev, id, String(t))
        for k in dest.keys.sorted() { d += Domain.bytes("|", k, dest[k]!) }
        d += Domain.bytes("|", c, morceaux.map(String.init) ?? "", condensat ?? "")
        return d
    }

    static func contentAAD(team: String, author: String, id: String) -> Data {
        Domain.bytes("agco/v2/direct-contenu", team, author, id)
    }

    static func make(team: String, epoch: Int, author: String, recipients: [RegistryDevice],
                     content: SymmetricKey, now: Int64 = nowMs()) throws -> DirectSealed {
        guard !recipients.isEmpty else { throw EspaceCryptoError.crypto("aucun destinataire") }
        let raw = content.withUnsafeBytes { Data($0) }
        var dest: [String: String] = [:]
        for d in recipients {
            dest[d.id] = try Envelope.seal(raw, to: try d.agreementKey(), info: Envelope.directInfo(team: team, recipient: d.id))
        }
        return DirectSealed(ep: epoch, dev: author, id: EspaceCode.randomID(), t: now, dest: dest, c: "", s: "")
    }

    mutating func sign(team: String, keys: DeviceKeys) throws {
        s = try keys.sign(signedBytes(team: team)).base64EncodedString()
    }

    /// Message court pour des appareils précis. Mettre aussi les appareils de l'expéditeur pour qu'il se relise.
    public static func seal(_ plaintext: Data, team: String, epoch: Int, author: String, keys: DeviceKeys,
                            recipients: [RegistryDevice]) throws -> DirectSealed {
        let ck = SymmetricKey(size: .bits256)
        var m = try make(team: team, epoch: epoch, author: author, recipients: recipients, content: ck)
        m.c = try AES.GCM.seal(plaintext, using: ck, authenticating: contentAAD(team: team, author: author, id: m.id)).combined!.base64EncodedString()
        try m.sign(team: team, keys: keys)
        return m
    }

    /// Vérifie la signature contre le registre et rend la clé de contenu, si ce Mac est destinataire.
    func contentKey(state: TeamState, me: String, recipient: EnvelopeRecipient) throws -> SymmetricKey {
        guard v == Self.version, ep <= state.epoch, EspaceCode.isIdentifier(id) else { throw EspaceCryptoError.format("version ou époque inconnue") }
        guard let author = state.sender(dev, epoch: ep, at: t) else { throw EspaceCryptoError.crypto("auteur absent du registre") }
        guard let sig = Data(base64Encoded: s), verifySignature(sig, of: signedBytes(team: state.team), by: author) else {
            throw EspaceCryptoError.crypto("signature invalide")
        }
        guard let blob = dest[me] else { throw EspaceCryptoError.crypto("ce Mac n'est pas destinataire") }
        return SymmetricKey(data: try recipient.openEnvelope(blob, info: Envelope.directInfo(team: state.team, recipient: me)))
    }

    public func open(state: TeamState, me: String, recipient: EnvelopeRecipient) throws -> Data {
        let ck = try contentKey(state: state, me: me, recipient: recipient)
        guard let d = Data(base64Encoded: c), let box = try? AES.GCM.SealedBox(combined: d),
              let pt = try? AES.GCM.open(box, using: ck, authenticating: Self.contentAAD(team: state.team, author: dev, id: id)) else {
            throw EspaceCryptoError.crypto("déchiffrement impossible")
        }
        return pt
    }

    // MARK: Envoi découpé

    static func chunkAAD(team: String, author: String, id: String, index: Int, final: Bool) -> Data {
        Domain.bytes("agco/v2/envoi", team, author, id, String(index), final ? "fin" : "suite")
    }

    static func nonce(_ index: Int) -> AES.GCM.Nonce {
        var b = Data(count: 4)
        withUnsafeBytes(of: UInt64(index).bigEndian) { b.append(contentsOf: $0) }
        return try! AES.GCM.Nonce(data: b)
    }

    /// Session envoyée : un manifeste signé, et des morceaux chiffrés chacun sous la même clé à usage unique, le
    /// numéro et la marque de fin dans les données authentifiées (ni réordonnables, ni tronquables).
    public static func sealChunks(_ data: Data, chunkSize: Int = 512 << 10, team: String, epoch: Int, author: String,
                                  keys: DeviceKeys, recipients: [RegistryDevice]) throws -> (manifest: DirectSealed, chunks: [Data]) {
        let ck = SymmetricKey(size: .bits256)
        var m = try make(team: team, epoch: epoch, author: author, recipients: recipients, content: ck)
        let n = max(1, (data.count + chunkSize - 1) / chunkSize)
        var chunks: [Data] = []
        var hasher = SHA256()
        for i in 0..<n {
            let part = data.subdata(in: (i * chunkSize)..<min(data.count, (i + 1) * chunkSize))
            let box = try AES.GCM.seal(part, using: ck, nonce: nonce(i), authenticating: chunkAAD(team: team, author: author, id: m.id, index: i, final: i == n - 1))
            let blob = box.ciphertext + box.tag
            hasher.update(data: blob)
            chunks.append(blob)
        }
        m.morceaux = n
        m.condensat = hasher.finalize().hex
        try m.sign(team: team, keys: keys)
        return (m, chunks)
    }

    public func openChunks(_ chunks: [Data], state: TeamState, me: String, recipient: EnvelopeRecipient) throws -> Data {
        guard let n = morceaux, let digest = condensat, chunks.count == n else { throw EspaceCryptoError.format("envoi incomplet") }
        var hasher = SHA256()
        chunks.forEach { hasher.update(data: $0) }
        guard hasher.finalize().hex == digest else { throw EspaceCryptoError.crypto("morceaux altérés ou réordonnés") }
        let ck = try contentKey(state: state, me: me, recipient: recipient)
        var out = Data()
        for (i, blob) in chunks.enumerated() {
            guard blob.count >= 16, let box = try? AES.GCM.SealedBox(nonce: Self.nonce(i), ciphertext: blob.dropLast(16), tag: blob.suffix(16)),
                  let pt = try? AES.GCM.open(box, using: ck, authenticating: Self.chunkAAD(team: state.team, author: dev, id: id, index: i, final: i == n - 1)) else {
                throw EspaceCryptoError.crypto("morceau \(i) illisible")
            }
            out += pt
        }
        return out
    }
}
