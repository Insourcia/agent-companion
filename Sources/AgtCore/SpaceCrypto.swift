import CryptoKit
import Foundation

// End-to-end encryption of the team space.
//
// - One symmetric key per epoch, enveloped with HPKE P-256 for each device registered in the registry.
// - A signed, chained registry: each app replays it and refuses any device key that is not in it.
//   The server stores it and checks the chaining, but cannot forge it.
// - Per-usage subkeys (HKDF), each content signed by the device that writes it.
// - Person-to-person messages and sent sessions: a single-use content key, enveloped for the
//   recipient's and the sender's devices, never the team key.
// - Optional recovery key: a "paper device" that receives each epoch's envelope.
//
// Protocol v2: what the server could decide on its own has moved
// into the registry's signed bytes.
// - Each entry signs its number and the previous entry's hash: nothing can be removed or reordered.
// - The entry opening an epoch commits to its key: an envelope crafted by the server no longer passes.
// - Each account's address is in the registry: short names no longer depend on the server.
// - Invitation proof and attestation cover the whole device, identifier and account included.
// - Each content signs an identifier and its time: a republished message is recognized.
// v1 entries are no longer read: a team from before must be recreated.

public enum SpaceCryptoError: Error, Equatable, CustomStringConvertible {
    case registry(String)
    case crypto(String)
    case unknownEpoch(Int)
    case format(String)

    public var description: String {
        switch self {
        case .registry(let m): return L(format: "registry: %@", m)
        case .crypto(let m): return L(format: "encryption: %@", m)
        case .unknownEpoch(let e): return L(format: "key of epoch %lld unavailable", e)
        case .format(let m): return L(format: "format: %@", m)
        }
    }
}

enum Domain {
    static let suite = HPKE.Ciphersuite.P256_SHA256_AES_GCM_256
    static func bytes(_ parts: String...) -> Data { Data(parts.joined(separator: "|").utf8) }
}

// MARK: - Public keys of a device

/// Public keys of a device as registered in the registry (uncompressed x963, base64).
public struct RegistryDevice: Codable, Equatable, Sendable {
    enum CodingKeys: String, CodingKey { case id, account = "compte", agreement_key = "cle_accord", signing_key = "cle_signature", peer = "pair" }
    public var id: String
    public var account: String
    public var agreement_key: String
    public var signing_key: String
    /// libp2p peer ID of this device's node, for a peer-to-peer team: it is what the
    /// other members admit. Absent in a space (the server makes the link).
    public var peer: String?

    public init(id: String, account: String, agreement_key: String, signing_key: String, peer: String? = nil) {
        self.id = id; self.account = account; self.agreement_key = agreement_key; self.signing_key = signing_key
        self.peer = peer
    }

    public func agreementKey() throws -> P256.KeyAgreement.PublicKey {
        guard let d = Data(base64Encoded: agreement_key), let k = try? P256.KeyAgreement.PublicKey(x963Representation: d) else {
            throw SpaceCryptoError.format(L(format: "agreement key unreadable for %@", id))
        }
        return k
    }

    public func signingKey() throws -> P256.Signing.PublicKey {
        guard let d = Data(base64Encoded: signing_key), let k = try? P256.Signing.PublicKey(x963Representation: d) else {
            throw SpaceCryptoError.format(L(format: "signing key unreadable for %@", id))
        }
        return k
    }

    /// Short fingerprint of a device, to recognize it at a glance in the list.
    public var fingerprint: String { SpaceCode.fingerprint(agreement: agreement_key, signing: signing_key) }

    /// Identifier and account go into signed bytes separated by "|": they do not contain one.
    public var wellFormed: Bool {
        SpaceCode.isIdentifier(id) && SpaceCode.isIdentifier(account) && (peer.map(SpaceCode.isIdentifier) ?? true)
    }
}

public func verifySignature(_ signature: Data, of message: Data, by device: RegistryDevice) -> Bool {
    guard let key = try? device.signingKey(), let sig = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return false }
    return key.isValidSignature(sig, for: message)
}

// MARK: - Codes : invitation, empreinte, secours

public enum SpaceCode {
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

    /// Identifier returned by the server (account, device, invitation, team): letters, digits, "_", "-",
    /// ".", 64 at most. Nothing that could shift a field in signed bytes or break a line.
    public static func isIdentifier(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 64 && s.utf8.allSatisfy { c in
            (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c == 0x2D || c == 0x2E
        }
    }

    /// Unique identifier of a content: 128 random bits, in hexadecimal.
    public static func randomID() -> String { SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }.hex }

    /// Address admitted to the registry: 3 to 254 printable ASCII bytes, no space, no uppercase, no "|",
    /// `"` or "\", with an "@". The rule is read in bytes so that the app and the server (Go) refuse
    /// exactly the same entries; a non-ASCII address does not enter the registry.
    public static func isRegistryEmail(_ s: String) -> Bool {
        let b = Array(s.utf8)
        return b.count >= 3 && b.count <= 254 && b.contains(0x40)
            && b.allSatisfy { $0 > 0x20 && $0 < 0x7F && $0 != 0x7C && $0 != 0x22 && $0 != 0x5C && !($0 >= 0x41 && $0 <= 0x5A) }
    }

    /// Body of a registry entry: printable ASCII without "\", hence JSON without escape sequences.
    /// Everything an entry carries fits in it (identifiers, base64, hexadecimal, addresses), and two JSON readers
    /// can no longer diverge on the same byte sequence.
    public static func isRegistryBody(_ raw: Data) -> Bool {
        !raw.isEmpty && raw.allSatisfy { $0 >= 0x20 && $0 < 0x7F && $0 != 0x5C }
    }

    /// Entered address, put into registry form (trimmed, lowercased); nil if it does not fit.
    public static func normalizedEmail(_ s: String) -> String? {
        let e = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return isRegistryEmail(e) ? e : nil
    }

    /// Display name chosen by the person (peer-to-peer team, no address): spaces collapsed, 1 to 60
    /// characters, no control character. Nil if nothing is left.
    public static func normalizedName(_ s: String) -> String? {
        let n = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !n.isEmpty, n.count <= 60, !n.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return n
    }

    /// Form of a name in an entry's body: UTF-8 in base64, since the registry only admits ASCII.
    public static func registryName(_ name: String) -> String? {
        normalizedName(name).map { Data($0.utf8).base64EncodedString() }
    }

    /// Name read back from an entry; nil if it is not in its normal form.
    public static func name(fromRegistry raw: String) -> String? {
        guard let d = Data(base64Encoded: raw), let s = String(data: d, encoding: .utf8), normalizedName(s) == s else { return nil }
        return s
    }

    public static func fingerprint(agreement: String, signing: String) -> String {
        let h = SHA256.hash(data: Domain.bytes("agco/v1/empreinte", agreement, signing))
        return grouped(base32(Data(h.prefix(10))))
    }
}

/// 128-bit invitation secret, handed over out of band (spoken, direct message). The server only receives its hash.
public struct InvitationSecret: Sendable, Equatable {
    public let raw: Data

    public static func generate() -> InvitationSecret {
        InvitationSecret(raw: SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) })
    }

    init(raw: Data) { self.raw = raw }

    public init(code: String) throws {
        guard let d = SpaceCode.unbase32(SpaceCode.clean(code)), d.count >= 16 else {
            throw SpaceCryptoError.format(L("invalid invitation code"))
        }
        raw = d.prefix(16)
    }

    /// Form to pass on: 26 characters in groups of four.
    public var code: String { SpaceCode.grouped(SpaceCode.base32(raw)) }

    /// What the server receives (SHA-256 in hexadecimal).
    public var serverDigest: String { SHA256.hash(data: raw).hex }

    func mac(_ message: Data) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: raw))).hex
    }

    /// The invitee's proof: they know the secret and bind their whole device to the invitation, identifier and account
    /// included. Without them, a server colluding with the invitee could file the invitee's keys under an admin's account.
    public func proof(invitation: String, device: RegistryDevice) -> String {
        mac(Domain.bytes("agco/v2/preuve", invitation, device.id, device.account, device.agreement_key, device.signing_key))
    }

    /// The admin's attestation, written in the add entry: it binds the registry state (hash of the previous
    /// entry) to the invitee's device. The invitee, who knows the secret, thus knows that the chain they receive
    /// is the one the admin saw, and not a chain crafted by the server.
    public func attestation(invitation: String, previous: String, device: RegistryDevice) -> String {
        mac(Domain.bytes("agco/v2/attestation", invitation, previous, device.id, device.account, device.agreement_key, device.signing_key))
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

/// Recipient of an envelope: a device (Secure Enclave or software) or the recovery key.
public protocol EnvelopeRecipient {
    func openEnvelope(_ blob: String, info: Data) throws -> Data
}

public enum Envelope {
    /// Encrypts `payload` for a P-256 key-agreement key. Form: base64(enc 65 bytes ‖ ciphertext).
    public static func seal(_ payload: Data, to key: P256.KeyAgreement.PublicKey, info: Data) throws -> String {
        var sender = try HPKE.Sender(recipientKey: key, ciphersuite: Domain.suite, info: info)
        let ct = try sender.seal(payload)
        return (sender.encapsulatedKey + ct).base64EncodedString()
    }

    static func split(_ blob: String) throws -> (enc: Data, ct: Data) {
        guard let d = Data(base64Encoded: blob), d.count > 65 else { throw SpaceCryptoError.format(L("unreadable envelope")) }
        return (d.prefix(65), d.dropFirst(65))
    }

    static func open<K: HPKEDiffieHellmanPrivateKey>(_ blob: String, key: K, info: Data) throws -> Data {
        let (enc, ct) = try split(blob)
        do {
            var r = try HPKE.Recipient(privateKey: key, ciphersuite: Domain.suite, info: info, encapsulatedKey: enc)
            return try r.open(ct)
        } catch {
            throw SpaceCryptoError.crypto(L("envelope cannot be opened"))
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

    /// What the device registers in the registry.
    public func registryDevice(id: String, account: String) throws -> RegistryDevice {
        let pk = try publicKeys()
        return RegistryDevice(id: id, account: account, agreement_key: pk.agreement, signing_key: pk.signing)
    }
}

/// Recovery key: a paper device that receives each epoch's envelope. Written down once, stored away from
/// the Mac. Used to read the kit again when all devices are lost.
public struct RecoveryKey: EnvelopeRecipient, Sendable {
    public static let recipientID = "secours"
    let key: P256.KeyAgreement.PrivateKey

    public static func generate() -> RecoveryKey { RecoveryKey(key: P256.KeyAgreement.PrivateKey()) }

    public init(text: String) throws {
        let t = SpaceCode.clean(text)
        guard t.uppercased().hasPrefix("SECOURS"), let d = SpaceCode.unbase32(String(t.dropFirst(7))), d.count >= 32,
              let k = try? P256.KeyAgreement.PrivateKey(rawRepresentation: d.prefix(32)) else {
            throw SpaceCryptoError.format(L("invalid recovery key"))
        }
        key = k
    }

    init(key: P256.KeyAgreement.PrivateKey) { self.key = key }

    /// Form to write down: "SECOURS-" followed by 52 characters in groups of four.
    public var text: String { "SECOURS-" + SpaceCode.grouped(SpaceCode.base32(key.rawRepresentation)) }

    public var publicKey: String { key.publicKey.x963Representation.base64EncodedString() }

    public func openEnvelope(_ blob: String, info: Data) throws -> Data { try Envelope.open(blob, key: key, info: info) }
}

// MARK: - Epoch keys

public struct EpochKey: Sendable {
    public let epoch: Int
    let key: SymmetricKey

    public static func generate(epoch: Int) -> EpochKey { EpochKey(epoch: epoch, key: SymmetricKey(size: .bits256)) }

    init(epoch: Int, key: SymmetricKey) { self.epoch = epoch; self.key = key }

    init(epoch: Int, raw: Data) throws {
        guard raw.count == 32 else { throw SpaceCryptoError.crypto(L("epoch key of unexpected size")) }
        self.init(epoch: epoch, key: SymmetricKey(data: raw))
    }

    var raw: Data { key.withUnsafeBytes { Data($0) } }

    /// Per-usage subkey: `cartes`, `kit`, `salle`, `noms`, `chaine`… One usage never reads another's data.
    public func subkey(_ usage: String, team: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: Data(team.utf8), info: Domain.bytes("agco/v1/usage", usage), outputByteCount: 32)
    }

    /// Key commitment, written in the signed entry that opens the epoch. HPKE in base mode does not prove who
    /// made an envelope: this commitment, signed by a member, is what says which key is the right one. A key
    /// obtained from an envelope, the chain or the recovery key is only kept if it reproduces it.
    public func commitment(team: String) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: Domain.bytes("agco/v2/engagement", team, String(epoch)),
                                             using: subkey("engagement", team: team))).hex
    }

    public func envelope(team: String, for device: RegistryDevice) throws -> String {
        try Envelope.seal(raw, to: try device.agreementKey(), info: Envelope.epochInfo(team: team, epoch: epoch, recipient: device.id))
    }

    public func envelope(team: String, forRecovery publicKey: String) throws -> String {
        guard let d = Data(base64Encoded: publicKey), let k = try? P256.KeyAgreement.PublicKey(x963Representation: d) else {
            throw SpaceCryptoError.format(L("unreadable recovery public key"))
        }
        return try Envelope.seal(raw, to: k, info: Envelope.epochInfo(team: team, epoch: epoch, recipient: RecoveryKey.recipientID))
    }

    public static func open(_ blob: String, team: String, epoch: Int, recipientID: String, with r: EnvelopeRecipient) throws -> EpochKey {
        try EpochKey(epoch: epoch, raw: try r.openEnvelope(blob, info: Envelope.epochInfo(team: team, epoch: epoch, recipient: recipientID)))
    }

    /// The previous epoch sealed under this one, written in the entry that opens the new epoch: remaining members
    /// can read the history, the departing one cannot read the future.
    func chain(_ previous: EpochKey, team: String) throws -> String {
        try AES.GCM.seal(previous.raw, using: subkey("chaine", team: team),
                         authenticating: Domain.bytes("agco/v1/chaine", team, String(previous.epoch))).combined!.base64EncodedString()
    }

    func unchain(_ blob: String, team: String) throws -> EpochKey {
        guard let d = Data(base64Encoded: blob), let box = try? AES.GCM.SealedBox(combined: d),
              let raw = try? AES.GCM.open(box, using: subkey("chaine", team: team),
                                          authenticating: Domain.bytes("agco/v1/chaine", team, String(epoch - 1))) else {
            throw SpaceCryptoError.crypto(L(format: "chain of epoch %lld unreadable", epoch - 1))
        }
        return try EpochKey(epoch: epoch - 1, raw: raw)
    }
}

// MARK: - Registre

/// Body of a registry entry. The signed bytes are the ones the server stores: no canonicalization to redo.
public struct RegistryBody: Codable, Equatable, Sendable {
    enum CodingKeys: String, CodingKey { case v, team = "equipe", seq, previous = "precedent", type, author = "auteur", date, devices = "appareils", addresses = "adresses", names = "noms", admins, removed = "retires", removed_accounts = "comptes_retires", role, epoch = "epoque", commitment = "engagement", chain = "chaine", recovery_key = "cle_secours", recovery_envelope = "enveloppe_secours", invitation, attestation }
    public static let version = 2

    public enum Kind: String, Codable, Sendable {
        case creation, addition = "ajout", removal = "retrait", role, epoch = "epoque", recovery = "secours"
    }

    public struct Role: Codable, Equatable, Sendable {
        enum CodingKeys: String, CodingKey { case account = "compte", admin }
        public var account: String
        public var admin: Bool
    }

    public var v = RegistryBody.version
    public var team: String
    /// Entry number (1 for creation) and hash of the previous one (empty for creation). Signed: the
    /// server can neither remove nor reorder an entry without breaking a signature.
    public var seq = 0
    public var previous = ""
    public var type: Kind
    public var author: String
    public var date: Int64
    public var devices: [RegistryDevice]?
    /// Account → address, for each account entering the registry (creation, add). Short names derive from it.
    public var addresses: [String: String]?
    /// Account → display name (`SpaceCode.registryName`), instead of the address in a peer-to-peer team.
    public var names: [String: String]?
    public var admins: [String]?
    public var removed: [String]?
    public var removed_accounts: [String]?
    public var role: Role?
    public var epoch: Int?
    /// Commitment to the key of the opened epoch (`EpochKey.commitment`).
    public var commitment: String?
    /// The previous epoch sealed under the new one.
    public var chain: String?
    /// Recovery public key (`secours` entry).
    public var recovery_key: String?
    /// Envelope of the new epoch (or of the current epoch, `secours` entry) for the recovery key.
    public var recovery_envelope: String?
    public var invitation: String?
    public var attestation: String?

    public init(team: String, type: Kind, author: String, date: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        self.team = team; self.type = type; self.author = author; self.date = date
    }

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }
}

/// Entry as returned by the server. `seq`, `precedent` and `empreinte` repeat what the signed body already says:
/// only the body is authoritative.
public struct RegistryRecord: Codable, Equatable, Sendable {
    enum CodingKeys: String, CodingKey { case seq, previous = "precedent", fingerprint = "empreinte", entry = "entree", signature, device = "appareil" }
    public var seq: Int
    public var previous: String
    public var fingerprint: String
    public var entry: String
    public var signature: String
    public var device: String

    public init(seq: Int, previous: String, fingerprint: String, entry: String, signature: String, device: String) {
        self.seq = seq; self.previous = previous; self.fingerprint = fingerprint; self.entry = entry
        self.signature = signature; self.device = device
    }
}

/// Entry ready to submit: `entree` and `signature` of `POST /v1/equipes/{eq}/registre`.
public struct SignedEntry: Sendable {
    public let seq: Int
    public let previous: String
    public let body: Data
    public let signature: Data

    public var digest: String { SHA256.hash(data: body).hex }

    /// Submission body. Envelopes go with the entry that justifies them: those of the epoch it opens, for
    /// each active device, or those of the current epoch for the devices it adds. The server stores them
    /// in the same write and accepts them through no other path.
    public func request(epoch: Int? = nil, envelopes: [String: String] = [:]) -> [String: Any] {
        var r: [String: Any] = ["entree": body.base64EncodedString(), "signature": signature.base64EncodedString()]
        if let epoch, !envelopes.isEmpty { r["epoque"] = epoch; r["enveloppes"] = envelopes }
        return r
    }

    public func record(device: String) -> RegistryRecord {
        RegistryRecord(seq: seq, previous: previous, fingerprint: digest, entry: body.base64EncodedString(),
                       signature: signature.base64EncodedString(), device: device)
    }
}

/// Last registry entry this Mac verified. It then refuses any registry that does not contain it: a
/// shorter registry (from before a removal), or a different one.
public struct RegistryHead: Codable, Equatable, Sendable {
    enum CodingKeys: String, CodingKey { case seq, fingerprint = "empreinte", epoch = "epoque" }
    public var seq: Int
    public var fingerprint: String
    public var epoch: Int

    public init(seq: Int, fingerprint: String, epoch: Int) { self.seq = seq; self.fingerprint = fingerprint; self.epoch = epoch }
}

/// Team state obtained by replaying the registry from creation. Any non-conforming entry stops the replay.
public struct TeamState: Sendable {
    public struct Member: Sendable, Equatable {
        public var device: RegistryDevice
        /// Epoch from which the device no longer writes (its removal opened it). `nil` if it is active.
        public var removedAt: Int?
        /// Date of the entry that removed it: a content signed after this date is not from it.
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
    /// Account → address, as a member signed it in the account's entry.
    public private(set) var emails: [String: String] = [:]
    /// Account → display name, for a peer-to-peer team (instead of the address).
    public private(set) var names: [String: String] = [:]
    /// Epoch → commitment to its key.
    public private(set) var commitments: [Int: String] = [:]
    public private(set) var recoveryKey: String?
    /// Epoch n → epoch n-1 sealed under n.
    public private(set) var chains: [Int: String] = [:]
    /// Epoch → envelope for the recovery key.
    public private(set) var recoveryEnvelopes: [Int: String] = [:]
    /// Device → device that registered it.
    public private(set) var addedBy: [String: String] = [:]
    /// Invitation → (registered device, hash of the previous entry, attestation).
    public private(set) var attestations: [String: (device: String, previous: String, attestation: String)] = [:]
    /// Hash of each entry, in order.
    public private(set) var digests: [String] = []

    public init(team: String) { self.team = team }

    public var activeDevices: [RegistryDevice] { devices.values.filter(\.active).map(\.device).sorted { $0.id < $1.id } }
    public var activeAccounts: Set<String> { Set(activeDevices.map(\.account)) }
    public func isAdmin(device id: String) -> Bool { devices[id].map { $0.active && admins.contains($0.device.account) } ?? false }

    /// Head of this registry, to remember on the Mac that verified it.
    public var headMark: RegistryHead { RegistryHead(seq: seq, fingerprint: head, epoch: epoch) }

    /// Does this registry extend the one whose head this Mac remembered?
    public func extends(_ seen: RegistryHead) -> Bool {
        seen.seq >= 1 && seen.seq <= digests.count && digests[seen.seq - 1] == seen.fingerprint
    }

    /// Account → short name on the bus (`victor`), computed over accounts that have an active device.
    public var handles: [String: String] {
        SpaceHandles.assign(activeAccounts.compactMap { a in (emails[a] ?? names[a]).map { (a, $0) } })
    }

    /// Name to show for an account: its display name, otherwise its address.
    public func label(account: String) -> String? { names[account] ?? emails[account] }

    /// Replays a list of entries in order. `anchor`: hash of the creation entry known to this Mac (pinned
    /// at team creation or when joining with a code).
    public static func replay(_ records: [RegistryRecord], team: String, anchor: String? = nil) throws -> TeamState {
        var s = TeamState(team: team)
        for r in records { try s.apply(r) }
        if let anchor, s.genesis != anchor { throw SpaceCryptoError.registry(L("the creation does not match the one known to this Mac")) }
        return s
    }

    public mutating func apply(_ r: RegistryRecord) throws {
        func fail(_ m: String) -> SpaceCryptoError { .registry(L(format: "entry %lld: %@", r.seq, m)) }
        guard let raw = Data(base64Encoded: r.entry), let sig = Data(base64Encoded: r.signature) else { throw fail(L("unreadable base64")) }
        let digest = SHA256.hash(data: raw).hex
        guard SpaceCode.isRegistryBody(raw) else { throw fail(L("body outside the registry character set")) }
        let b: RegistryBody
        do { b = try JSONDecoder().decode(RegistryBody.self, from: raw) } catch { throw fail(L("unreadable body")) }
        guard b.v == RegistryBody.version else {
            throw fail(b.v < RegistryBody.version ? L("team created before protocol v2: it must be recreated, its registry is no longer read") : L("unknown version"))
        }
        guard b.team == team else { throw fail(L("another team")) }
        // The order is the one the author signed, not the one the server presents.
        guard b.seq == seq + 1, r.seq == b.seq else { throw fail(L("unexpected number")) }
        guard b.previous == head else { throw fail(L("does not follow the previous entry")) }
        guard b.author == r.device else { throw fail(L("author differs from the submitting device")) }

        var next = self
        /// Registers devices with their account's address: the one already known, otherwise the one the entry gives.
        func enroll(_ devs: [RegistryDevice], into next: inout TeamState) throws {
            for d in devs {
                guard d.wellFormed else { throw fail(L("unexpected device or account identifier")) }
                guard next.devices[d.id] == nil else { throw fail(L(format: "device already registered: %@", d.id)) }
                _ = try d.agreementKey(); _ = try d.signingKey()
                if next.emails[d.account] == nil && next.names[d.account] == nil {
                    if let email = b.addresses?[d.account] {
                        guard SpaceCode.isRegistryEmail(email) else { throw fail(L(format: "account without an address: %@", d.account)) }
                        guard !next.emails.values.contains(email) else { throw fail(L("address already taken by another account")) }
                        next.emails[d.account] = email
                    } else if let raw = b.names?[d.account] {
                        guard let name = SpaceCode.name(fromRegistry: raw) else { throw fail(L(format: "unreadable name for %@", d.account)) }
                        next.names[d.account] = name
                    } else {
                        throw fail(L(format: "account without an address: %@", d.account))
                    }
                }
                next.devices[d.id] = Member(device: d)
                next.addedBy[d.id] = b.author
            }
            for (account, email) in b.addresses ?? [:] where next.emails[account] != email {
                throw fail(L("address of an account already registered or missing from the entry"))
            }
            for (account, raw) in b.names ?? [:] where next.names[account] == nil || SpaceCode.registryName(next.names[account]!) != raw
                || b.addresses?[account] != nil {
                throw fail(L("name of an account already registered or missing from the entry"))
            }
        }
        /// An entry that opens an epoch commits to its key.
        func open(_ e: Int, in next: inout TeamState) throws {
            guard let c = b.commitment, c.utf8.count == 64 else { throw fail(L("epoch opened without a commitment to its key")) }
            next.epoch = e
            next.commitments[e] = c
            try next.setRecovery(b, epoch: e)
        }

        if seq == 0 {
            guard b.type == .creation, let devs = b.devices, let author = devs.first(where: { $0.id == b.author }) else {
                throw fail(L("the first entry must be a creation signed by one of its devices"))
            }
            guard verifySignature(sig, of: raw, by: author) else { throw fail(L("invalid signature")) }
            guard b.epoch == 1, let admins = b.admins, admins.contains(author.account) else { throw fail(L("creation without epoch 1 or admin")) }
            try enroll(devs, into: &next)
            next.admins = Set(admins)
            next.genesis = digest
            try open(1, in: &next)
        } else {
            guard let author = devices[b.author], author.active else { throw fail(L("unknown or removed author")) }
            guard verifySignature(sig, of: raw, by: author.device) else { throw fail(L("invalid signature")) }
            let isAdmin = admins.contains(author.device.account)
            switch b.type {
            case .creation:
                throw fail(L("second creation"))
            case .addition:
                guard let devs = b.devices, !devs.isEmpty else { throw fail(L("empty addition")) }
                for d in devs {
                    guard isAdmin || d.account == author.device.account else { throw fail(L("only an admin can add another account's device")) }
                }
                try enroll(devs, into: &next)
                if let inv = b.invitation, let att = b.attestation, let d = devs.first {
                    next.attestations[inv] = (d.id, b.previous, att)
                }
            case .removal:
                // A removal opens an epoch: whoever writes it chooses the key and distributes it. This is reserved
                // to admins, otherwise a member could leave the team on an epoch nobody has the key to.
                guard isAdmin else { throw fail(L("removal is reserved to admins")) }
                let ids = b.removed ?? [], accounts = b.removed_accounts ?? []
                guard !ids.isEmpty || !accounts.isEmpty else { throw fail(L("empty removal")) }
                guard let e = b.epoch, e == epoch + 1 else { throw fail(L("a removal opens the next epoch")) }
                guard b.chain != nil else { throw fail(L("removal without a chain to the previous epoch")) }
                for id in ids {
                    guard let m = devices[id], m.active else { throw fail(L(format: "unknown or already removed device: %@", id)) }
                    next.devices[id]?.removedAt = e
                    next.devices[id]?.removedOn = b.date
                }
                for acc in accounts {
                    for (id, m) in devices where m.device.account == acc && m.active {
                        next.devices[id]?.removedAt = e
                        next.devices[id]?.removedOn = b.date
                    }
                    next.admins.remove(acc)
                }
                guard !next.admins.intersection(next.activeAccounts).isEmpty else { throw fail(L("the team would have no admin left")) }
                next.chains[e] = b.chain
                try open(e, in: &next)
            case .epoch:
                guard isAdmin else { throw fail(L("rotation is reserved to admins")) }
                guard let e = b.epoch, e == epoch + 1, let c = b.chain else { throw fail(L("a rotation opens the next epoch with its chain")) }
                next.chains[e] = c
                try open(e, in: &next)
            case .role:
                guard isAdmin else { throw fail(L("role change is reserved to admins")) }
                guard let role = b.role, activeAccounts.contains(role.account) else { throw fail(L("role of a missing account")) }
                if role.admin { next.admins.insert(role.account) } else { next.admins.remove(role.account) }
                guard !next.admins.intersection(next.activeAccounts).isEmpty else { throw fail(L("the team would have no admin left")) }
            case .recovery:
                guard isAdmin else { throw fail(L("recovery key is reserved to admins")) }
                guard let k = b.recovery_key, b.recovery_envelope != nil else { throw fail(L("recovery key without an envelope")) }
                next.recoveryKey = k
                next.recoveryEnvelopes[epoch] = b.recovery_envelope
            }
        }
        next.seq = b.seq
        next.head = digest
        next.digests.append(digest)
        self = next
    }

    private mutating func setRecovery(_ b: RegistryBody, epoch e: Int) throws {
        if let k = b.recovery_key { recoveryKey = k }
        if recoveryKey != nil {
            guard let env = b.recovery_envelope else { throw SpaceCryptoError.registry(L("new epoch without an envelope for the recovery key")) }
            recoveryEnvelopes[e] = env
        }
    }

    /// Checks, on the invitee's side, that the admin attested this chain with the invitation secret.
    public func checkAttestation(invitation: String, secret: InvitationSecret, device: RegistryDevice) -> Bool {
        guard let a = attestations[invitation], a.device == device.id else { return false }
        return constantTimeEqual(a.attestation, secret.attestation(invitation: invitation, previous: a.previous, device: device))
    }

    /// Valid sending device for a content of epoch `epoch`, signed at date `at`: registered, not yet
    /// removed at that epoch, and not dated after its removal (a stolen then removed device keeps the keys of the
    /// epochs it knew).
    public func sender(_ id: String, epoch e: Int, at: Int64? = nil) -> RegistryDevice? {
        guard let m = devices[id] else { return nil }
        if let r = m.removedAt, e >= r { return nil }
        if let on = m.removedOn, let at, at >= on { return nil }
        return m.device
    }

    /// Short fingerprint of the team (its creation), to compare between two Macs.
    public var fingerprint: String { SpaceCode.grouped(SpaceCode.base32(Data(SHA256.hash(data: Data(genesis.utf8)).prefix(10)))) }

    public func devices(ofAccount account: String) -> [RegistryDevice] {
        activeDevices.filter { $0.account == account }
    }
}

// MARK: - Writing entries

/// Builds registry entries and the envelopes that come with them, for an authoring device.
public struct RegistryWriter {
    public let team: String
    public let me: RegistryDevice
    public let keys: DeviceKeys

    public init(team: String, me: RegistryDevice, keys: DeviceKeys) { self.team = team; self.me = me; self.keys = keys }

    /// Signs the body after giving it its place: next number and hash of the head.
    func sign(_ body: RegistryBody, after state: TeamState?) throws -> SignedEntry {
        var b = body
        b.seq = (state?.seq ?? 0) + 1
        b.previous = state?.head ?? ""
        let raw = try b.encoded()
        guard SpaceCode.isRegistryBody(raw) else { throw SpaceCryptoError.format(L("the entry contains a character the registry does not allow")) }
        return SignedEntry(seq: b.seq, previous: b.previous, body: raw, signature: try keys.sign(raw))
    }

    /// Creation: this Mac is the first device and the first admin, under its account's `email` address. Returns
    /// the entry, the epoch 1 key and its envelopes.
    public func creation(email: String, recovery: RecoveryKey? = nil) throws -> (entry: SignedEntry, key: EpochKey, envelopes: [String: String]) {
        guard let email = SpaceCode.normalizedEmail(email) else { throw SpaceCryptoError.format(L("invalid account address")) }
        let k = EpochKey.generate(epoch: 1)
        var b = RegistryBody(team: team, type: .creation, author: me.id)
        b.devices = [me]
        b.addresses = [me.account: email]
        b.admins = [me.account]
        b.epoch = 1
        b.commitment = k.commitment(team: team)
        if let recovery {
            b.recovery_key = recovery.publicKey
            b.recovery_envelope = try k.envelope(team: team, forRecovery: recovery.publicKey)
        }
        return (try sign(b, after: nil), k, [me.id: try k.envelope(team: team, for: me)])
    }

    /// Creation of a peer-to-peer team: like `creation(email:)`, under the person's display name.
    public func creation(name: String, recovery: RecoveryKey? = nil) throws -> (entry: SignedEntry, key: EpochKey, envelopes: [String: String]) {
        guard let n = SpaceCode.registryName(name) else { throw SpaceCryptoError.format(L("invalid display name")) }
        let k = EpochKey.generate(epoch: 1)
        var b = RegistryBody(team: team, type: .creation, author: me.id)
        b.devices = [me]
        b.names = [me.account: n]
        b.admins = [me.account]
        b.epoch = 1
        b.commitment = k.commitment(team: team)
        if let recovery {
            b.recovery_key = recovery.publicKey
            b.recovery_envelope = try k.envelope(team: team, forRecovery: recovery.publicKey)
        }
        return (try sign(b, after: nil), k, [me.id: try k.envelope(team: team, for: me)])
    }

    /// Adding devices (an invitee, or another Mac of the same account), with their current-epoch envelopes.
    /// `emails`: address of each account entering the registry with them.
    /// `names`: display name of each entering account, in a peer-to-peer team.
    public func add(_ devices: [RegistryDevice], emails: [String: String] = [:], names: [String: String] = [:], state: TeamState,
                    current: EpochKey, invitation: (id: String, secret: InvitationSecret)? = nil) throws -> (entry: SignedEntry, envelopes: [String: String]) {
        var b = RegistryBody(team: team, type: .addition, author: me.id)
        b.devices = devices
        var fresh: [String: String] = [:], freshNames: [String: String] = [:]
        for d in devices where state.emails[d.account] == nil && state.names[d.account] == nil && fresh[d.account] == nil && freshNames[d.account] == nil {
            if let n = names[d.account] {
                guard let r = SpaceCode.registryName(n) else { throw SpaceCryptoError.format(L(format: "invalid name for account %@", d.account)) }
                freshNames[d.account] = r
                continue
            }
            guard let e = emails[d.account].flatMap(SpaceCode.normalizedEmail) else { throw SpaceCryptoError.format(L(format: "address of account %@ missing", d.account)) }
            fresh[d.account] = e
        }
        if !fresh.isEmpty { b.addresses = fresh }
        if !freshNames.isEmpty { b.names = freshNames }
        if let invitation, let d = devices.first {
            b.invitation = invitation.id
            b.attestation = invitation.secret.attestation(invitation: invitation.id, previous: state.head, device: d)
        }
        var env: [String: String] = [:]
        for d in devices { env[d.id] = try current.envelope(team: team, for: d) }
        return (try sign(b, after: state), env)
    }

    /// Removing devices or accounts: new epoch, enveloped for each remaining device.
    public func remove(devices ids: [String] = [], accounts: [String] = [], state: TeamState,
                       current: EpochKey) throws -> (entry: SignedEntry, key: EpochKey, envelopes: [String: String]) {
        var b = RegistryBody(team: team, type: .removal, author: me.id)
        if !ids.isEmpty { b.removed = ids }
        if !accounts.isEmpty { b.removed_accounts = accounts }
        let remaining = state.activeDevices.filter { !ids.contains($0.id) && !accounts.contains($0.account) }
        return try rotate(b, remaining: remaining, state: state, current: current)
    }

    /// Simple rotation (periodic, or after a doubt about a device).
    public func rotation(state: TeamState, current: EpochKey) throws -> (entry: SignedEntry, key: EpochKey, envelopes: [String: String]) {
        try rotate(RegistryBody(team: team, type: .epoch, author: me.id), remaining: state.activeDevices, state: state, current: current)
    }

    func rotate(_ body: RegistryBody, remaining: [RegistryDevice], state: TeamState,
                current: EpochKey) throws -> (entry: SignedEntry, key: EpochKey, envelopes: [String: String]) {
        guard current.epoch == state.epoch else { throw SpaceCryptoError.crypto(L("current key from another epoch")) }
        var b = body
        let k = EpochKey.generate(epoch: state.epoch + 1)
        b.epoch = k.epoch
        b.commitment = k.commitment(team: team)
        b.chain = try k.chain(current, team: team)
        if let r = state.recoveryKey { b.recovery_envelope = try k.envelope(team: team, forRecovery: r) }
        var env: [String: String] = [:]
        for d in remaining { env[d.id] = try k.envelope(team: team, for: d) }
        return (try sign(b, after: state), k, env)
    }

    public func setRole(account: String, admin: Bool, state: TeamState) throws -> SignedEntry {
        var b = RegistryBody(team: team, type: .role, author: me.id)
        b.role = .init(account: account, admin: admin)
        return try sign(b, after: state)
    }

    public func setRecovery(_ recovery: RecoveryKey, state: TeamState, current: EpochKey) throws -> SignedEntry {
        var b = RegistryBody(team: team, type: .recovery, author: me.id)
        b.recovery_key = recovery.publicKey
        b.recovery_envelope = try current.envelope(team: team, forRecovery: recovery.publicKey)
        return try sign(b, after: state)
    }
}

// MARK: - Epoch keyring

/// Epoch keys available to a device: its envelopes, plus the registry chain to go back in time.
/// No key gets in without reproducing the commitment the registry carries for its epoch.
public struct TeamKeyring: Sendable {
    public let team: String
    var keys: [Int: EpochKey] = [:]
    /// Epochs whose envelope opens to a key the registry did not commit to: the server, or a member,
    /// replaced the envelope. To be reported to the user.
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

    /// Opening with the recovery key: the envelopes are in the registry.
    public init(state: TeamState, recovery: RecoveryKey) throws {
        team = state.team
        for (e, blob) in state.recoveryEnvelopes {
            if let k = try? EpochKey.open(blob, team: team, epoch: e, recipientID: RecoveryKey.recipientID, with: recovery),
               Self.committed(k, in: state) { keys[e] = k }
        }
        guard !keys.isEmpty else { throw SpaceCryptoError.crypto(L("no envelope opens with this recovery key")) }
        fill(from: state)
    }

    static func committed(_ k: EpochKey, in state: TeamState) -> Bool {
        guard let c = state.commitments[k.epoch] else { return false }
        return constantTimeEqual(c, k.commitment(team: state.team))
    }

    public mutating func insert(_ k: EpochKey) { keys[k.epoch] = k }

    /// Fills in earlier epochs by unrolling the chains. An unreadable chain, or one leading to a key the
    /// registry did not commit to, stops the walk back: the epoch is marked refused, later ones stay readable.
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
        guard let k = keys[epoch] else { throw SpaceCryptoError.unknownEpoch(epoch) }
        return k
    }

    public var latest: EpochKey? { keys.values.max { $0.epoch < $1.epoch } }
    public var epochs: [Int] { keys.keys.sorted() }
}

// MARK: - Team content (cards, kit, rooms)

/// Content readable by the whole team at an epoch, signed by the device that writes it.
public struct TeamSealed: Codable, Equatable, Sendable {
    public static let version = 2

    public var v = TeamSealed.version
    public var ep: Int
    public var dev: String
    public var u: String
    /// Unique identifier and write time (ms), in the signed bytes: a republished content is recognized.
    public var id: String
    public var t: Int64
    public var c: String
    public var s: String

    static func header(team: String, usage: String, epoch: Int, device: String, id: String, t: Int64) -> Data {
        Domain.bytes("agco/v2/scelle", team, usage, String(epoch), device, id, String(t))
    }

    public static func seal(_ plaintext: Data, usage: String, key: EpochKey, team: String, author: String, keys: DeviceKeys,
                            now: Int64 = nowMs()) throws -> TeamSealed {
        let id = SpaceCode.randomID()
        let h = header(team: team, usage: usage, epoch: key.epoch, device: author, id: id, t: now)
        let box = try AES.GCM.seal(plaintext, using: key.subkey(usage, team: team), authenticating: h)
        let combined = box.combined!
        return TeamSealed(ep: key.epoch, dev: author, u: usage, id: id, t: now, c: combined.base64EncodedString(),
                          s: try keys.sign(h + combined).base64EncodedString())
    }

    /// Verifies the signature against the registry, then decrypts. `usage` expected by the caller: a content
    /// of another usage is refused. After opening, `id` and `t` are the ones the author signed.
    public func open(usage: String, state: TeamState, keyring: TeamKeyring) throws -> Data {
        guard v == Self.version, u == usage, SpaceCode.isIdentifier(id) else { throw SpaceCryptoError.format(L("unexpected version or usage")) }
        guard let author = state.sender(dev, epoch: ep, at: t) else { throw SpaceCryptoError.crypto(L(format: "author missing from the registry at epoch %lld", ep)) }
        guard let combined = Data(base64Encoded: c), let sig = Data(base64Encoded: s) else { throw SpaceCryptoError.format(L("unreadable seal")) }
        let h = Self.header(team: state.team, usage: u, epoch: ep, device: dev, id: id, t: t)
        guard verifySignature(sig, of: h + combined, by: author) else { throw SpaceCryptoError.crypto(L("invalid signature")) }
        guard let box = try? AES.GCM.SealedBox(combined: combined),
              let pt = try? AES.GCM.open(box, using: try keyring.key(ep).subkey(u, team: state.team), authenticating: h) else {
            throw SpaceCryptoError.crypto(L("decryption failed"))
        }
        return pt
    }

    /// Opaque name for a KV key or a subject: HMAC under the `noms` subkey, revealing nothing about the content.
    public static func opaqueName(_ name: String, key: EpochKey, team: String) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: Data(name.utf8), using: key.subkey("noms", team: team)).prefix(16)).hex
    }
}

// MARK: - Content for recipients (direct messages, sent sessions)

/// Content encrypted with a single-use key, enveloped for the recipient devices only.
public struct DirectSealed: Codable, Equatable, Sendable {
    enum CodingKeys: String, CodingKey { case v, ep, dev, id, t, dest, c, chunks = "morceaux", digest = "condensat", s }
    public static let version = 2

    public var v = DirectSealed.version
    /// Registry epoch at send time: the author had to be registered in it.
    public var ep: Int
    public var dev: String
    /// Unique identifier and write time (ms), in the signed bytes: a republished content is recognized.
    public var id: String
    public var t: Int64
    /// Recipient device → envelope of the content key.
    public var dest: [String: String]
    /// Content (short message), or empty for a chunked send.
    public var c: String
    /// Chunked send: number of chunks and SHA-256 of their concatenation.
    public var chunks: Int?
    public var digest: String?
    public var s: String

    func signedBytes(team: String) -> Data {
        var d = Domain.bytes("agco/v2/direct", team, String(ep), dev, id, String(t))
        for k in dest.keys.sorted() { d += Domain.bytes("|", k, dest[k]!) }
        d += Domain.bytes("|", c, chunks.map(String.init) ?? "", digest ?? "")
        return d
    }

    static func contentAAD(team: String, author: String, id: String) -> Data {
        Domain.bytes("agco/v2/direct-contenu", team, author, id)
    }

    static func make(team: String, epoch: Int, author: String, recipients: [RegistryDevice],
                     content: SymmetricKey, now: Int64 = nowMs()) throws -> DirectSealed {
        guard !recipients.isEmpty else { throw SpaceCryptoError.crypto(L("no recipient")) }
        let raw = content.withUnsafeBytes { Data($0) }
        var dest: [String: String] = [:]
        for d in recipients {
            dest[d.id] = try Envelope.seal(raw, to: try d.agreementKey(), info: Envelope.directInfo(team: team, recipient: d.id))
        }
        return DirectSealed(ep: epoch, dev: author, id: SpaceCode.randomID(), t: now, dest: dest, c: "", s: "")
    }

    mutating func sign(team: String, keys: DeviceKeys) throws {
        s = try keys.sign(signedBytes(team: team)).base64EncodedString()
    }

    /// Short message for specific devices. Include the sender's devices too so they can read it back.
    public static func seal(_ plaintext: Data, team: String, epoch: Int, author: String, keys: DeviceKeys,
                            recipients: [RegistryDevice]) throws -> DirectSealed {
        let ck = SymmetricKey(size: .bits256)
        var m = try make(team: team, epoch: epoch, author: author, recipients: recipients, content: ck)
        m.c = try AES.GCM.seal(plaintext, using: ck, authenticating: contentAAD(team: team, author: author, id: m.id)).combined!.base64EncodedString()
        try m.sign(team: team, keys: keys)
        return m
    }

    /// Verifies the signature against the registry and returns the content key, if this Mac is a recipient.
    func contentKey(state: TeamState, me: String, recipient: EnvelopeRecipient) throws -> SymmetricKey {
        guard v == Self.version, ep <= state.epoch, SpaceCode.isIdentifier(id) else { throw SpaceCryptoError.format(L("unknown version or epoch")) }
        guard let author = state.sender(dev, epoch: ep, at: t) else { throw SpaceCryptoError.crypto(L("author missing from the registry")) }
        guard let sig = Data(base64Encoded: s), verifySignature(sig, of: signedBytes(team: state.team), by: author) else {
            throw SpaceCryptoError.crypto(L("invalid signature"))
        }
        guard let blob = dest[me] else { throw SpaceCryptoError.crypto(L("this Mac is not a recipient")) }
        return SymmetricKey(data: try recipient.openEnvelope(blob, info: Envelope.directInfo(team: state.team, recipient: me)))
    }

    public func open(state: TeamState, me: String, recipient: EnvelopeRecipient) throws -> Data {
        let ck = try contentKey(state: state, me: me, recipient: recipient)
        guard let d = Data(base64Encoded: c), let box = try? AES.GCM.SealedBox(combined: d),
              let pt = try? AES.GCM.open(box, using: ck, authenticating: Self.contentAAD(team: state.team, author: dev, id: id)) else {
            throw SpaceCryptoError.crypto(L("decryption failed"))
        }
        return pt
    }

    // MARK: Chunked send

    static func chunkAAD(team: String, author: String, id: String, index: Int, final: Bool) -> Data {
        Domain.bytes("agco/v2/envoi", team, author, id, String(index), final ? "fin" : "suite")
    }

    static func nonce(_ index: Int) -> AES.GCM.Nonce {
        var b = Data(count: 4)
        withUnsafeBytes(of: UInt64(index).bigEndian) { b.append(contentsOf: $0) }
        return try! AES.GCM.Nonce(data: b)
    }

    /// Sent session: a signed manifest, and chunks each encrypted under the same single-use key, with the
    /// number and the end mark in the authenticated data (neither reorderable nor truncatable).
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
        m.chunks = n
        m.digest = hasher.finalize().hex
        try m.sign(team: team, keys: keys)
        return (m, chunks)
    }

    public func openChunks(_ chunks: [Data], state: TeamState, me: String, recipient: EnvelopeRecipient) throws -> Data {
        guard let n = self.chunks, let digest = self.digest, chunks.count == n else { throw SpaceCryptoError.format(L("incomplete send")) }
        var hasher = SHA256()
        chunks.forEach { hasher.update(data: $0) }
        guard hasher.finalize().hex == digest else { throw SpaceCryptoError.crypto(L("chunks altered or reordered")) }
        let ck = try contentKey(state: state, me: me, recipient: recipient)
        var out = Data()
        for (i, blob) in chunks.enumerated() {
            guard blob.count >= 16, let box = try? AES.GCM.SealedBox(nonce: Self.nonce(i), ciphertext: blob.dropLast(16), tag: blob.suffix(16)),
                  let pt = try? AES.GCM.open(box, using: ck, authenticating: Self.chunkAAD(team: state.team, author: dev, id: id, index: i, final: i == n - 1)) else {
                throw SpaceCryptoError.crypto(L(format: "chunk %lld unreadable", i))
            }
            out += pt
        }
        return out
    }
}
