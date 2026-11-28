import CryptoKit
import Foundation

// Connexion d'un Mac à un espace d'équipe auto-hébergé (`deploy/`, `server/agco-comptes`).
//
// Le Mac s'identifie par deux clés P-256 : une clé d'accord (recevoir les enveloppes de clés d'équipe, HPKE) et
// une clé de signature (registre, messages). Elles vivent dans le Secure Enclave quand il existe ; le serveur
// n'en voit que la partie publique. Le jeton d'appareil rendu par le serveur va dans le trousseau.

/// Un espace auquel ce Mac est connecté. Rangé dans le réglage `espace.comptes`, sans aucun secret.
public struct EspaceAccount: Codable, Sendable, Equatable {
    public var server: String
    public var email: String
    public var accountID: String
    public var deviceID: String
    public var deviceName: String
    public var natsURL: String
    public var teams: [EspaceTeam]
    public var canCreateTeam: Bool
    public var connectedAt: Int64
    public var refreshedAt: Int64?

    public init(server: String, email: String, accountID: String, deviceID: String, deviceName: String, natsURL: String,
                teams: [EspaceTeam], canCreateTeam: Bool, connectedAt: Int64, refreshedAt: Int64? = nil) {
        self.server = server; self.email = email; self.accountID = accountID; self.deviceID = deviceID
        self.deviceName = deviceName; self.natsURL = natsURL; self.teams = teams; self.canCreateTeam = canCreateTeam
        self.connectedAt = connectedAt; self.refreshedAt = refreshedAt
    }
}

public struct EspaceTeam: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var role: String
    /// Création de l'équipe (ms), pour distinguer deux équipes du même nom. Absente d'un serveur plus ancien.
    public var cree: Int64?
    public init(id: String, name: String, role: String, cree: Int64? = nil) { self.id = id; self.name = name; self.role = role; self.cree = cree }
}

public enum Espace {
    public static let settingKey = "espace.comptes"
    /// `AGT_ESPACE_KEYCHAIN_SERVICE` remplace le service (essais isolés : deux démons sur un même Mac, chacun ses
    /// clés d'appareil et ses secrets de lien).
    public static let keychainService = ProcessInfo.processInfo.environment["AGT_ESPACE_KEYCHAIN_SERVICE"] ?? AgtIdentity.keychainService("espace")

    /// Adresse de serveur normalisée : schéma explicite, sans barre finale. `http://` n'est admis que pour la
    /// machine locale ; ailleurs l'espace se joint en HTTPS (certificat Tailscale sur le tailnet).
    /// Hôte d'une adresse de serveur, pour l'affichage.
    public static func host(_ server: String) -> String { URL(string: server)?.host ?? server }

    public static func normalizedServer(_ raw: String) throws -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/"), !s.hasSuffix("://") { s.removeLast() }
        if !s.contains("://") { s = "https://" + s }
        // Ni espace ni caractère de contrôle : l'adresse nomme des éléments du trousseau et un dossier.
        guard isPlain(s), !s.contains(" "), let u = URL(string: s), let scheme = u.scheme?.lowercased(), let host = u.host, !host.isEmpty,
              u.user == nil, u.password == nil, u.path.isEmpty || u.path == "/", u.query == nil, u.fragment == nil else {
            throw EspaceError.invalid("adresse de serveur invalide : \(printable(raw))")
        }
        guard scheme == "https" || (scheme == "http" && isThisMachine(host)) else {
            throw EspaceError.invalid("adresse en https:// attendue (http:// seulement pour cette machine)")
        }
        return s
    }

    /// Seul endroit où un transport en clair est admis.
    static func isThisMachine(_ host: String) -> Bool { host == "localhost" || host == "127.0.0.1" || host == "::1" }

    /// Adresse NATS annoncée par le serveur, contrôlée avant que le jeton d'appareil n'y parte : le CONNECT le
    /// porte, et c'est aussi le jeton de l'API. Hors de cette machine, seuls `tls://` et `wss://` passent. Avec
    /// `tls://`, le client refuse de continuer si le serveur n'offre pas TLS ; avec `nats://`, il suffirait à
    /// quelqu'un sur le chemin de retirer cette offre pour lire le jeton. Une seule adresse, sans identifiants ni
    /// chemin : rien d'autre ne va sur la ligne de commande de `nats`.
    public static func checkedNatsURL(_ raw: String) throws -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 0x20 && $0.value != 0x7F && $0 != "," }),
              let u = URL(string: s), let scheme = u.scheme?.lowercased(), let host = u.host, !host.isEmpty,
              u.user == nil, u.password == nil, u.path.isEmpty || u.path == "/", u.query == nil, u.fragment == nil else {
            throw EspaceError.invalid("adresse NATS invalide : \(printable(raw))")
        }
        switch scheme {
        case "tls", "wss": return s
        case "nats", "ws":
            guard isThisMachine(host) else {
                throw EspaceError.invalid("ce serveur annonce une adresse NATS en clair (\(s)) : hors de cette machine, l'app n'accepte que tls:// ou wss://. À corriger côté serveur (NATS_URL_PUBLIQUE).")
            }
            return s
        default:
            throw EspaceError.invalid("adresse NATS invalide : \(printable(raw))")
        }
    }

    /// Aucun caractère de contrôle ni séparateur de ligne (U+0085, U+2028, U+2029 compris).
    public static func isPlain(_ s: String) -> Bool {
        s.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
    }

    /// Texte venu d'ailleurs, pour un message d'erreur : une ligne, sans caractère de contrôle, borné.
    static func printable(_ s: String) -> String {
        String(String(String.UnicodeScalarView(s.unicodeScalars.filter { isPlain(String($0)) })).prefix(120))
    }

    /// Dossier propre à un serveur sous `Application Support` (sentinelle NATS).
    public static func directory(for server: String, base: URL) -> URL {
        let host = URL(string: server)?.host ?? "serveur"
        let port = URL(string: server)?.port.map { "-\($0)" } ?? ""
        return base.appendingPathComponent("espace", isDirectory: true).appendingPathComponent(host + port, isDirectory: true)
    }

    /// Connexion du CLI `nats` au compte NATS d'une équipe : la sentinelle (identité sans droits) et le jeton
    /// `<équipe>.<jeton d'appareil>`, que l'auth callout du serveur échange contre une identité d'une heure dans le
    /// compte de l'équipe. Le jeton passe par `NATS_TOKEN`, jamais en argument : `ps` montre les arguments de tout
    /// processus à tout utilisateur du Mac. L'adresse est contrôlée ici, au seul endroit d'où le jeton part.
    public static func natsConn(url: String, sentinel: URL, team: String, token: String) throws -> NatsConn {
        NatsConn(args: ["--server", try checkedNatsURL(url), "--creds", sentinel.path], env: ["NATS_TOKEN": "\(team).\(token)"])
    }
}

/// Connexion du CLI `nats` : arguments, et variables d'environnement pour ce qui ne doit pas paraître dans `ps`.
public struct NatsConn: Sendable, Equatable {
    public var args: [String]
    public var env: [String: String]
    public init(args: [String], env: [String: String] = [:]) { self.args = args; self.env = env }
    public static func server(_ url: String) -> NatsConn { NatsConn(args: ["--server", url]) }

    /// Environnement d'un processus `nats` : celui du démon, plus `env` (rien ajouté si vide).
    public func environment(_ base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String]? {
        env.isEmpty ? nil : base.merging(env) { $1 }
    }
}

public enum EspaceError: Error, CustomStringConvertible, Equatable {
    case invalid(String)
    case server(status: Int, code: String, message: String)
    case transport(String)
    case keys(String)

    public var description: String {
        switch self {
        case .invalid(let m), .transport(let m), .keys(let m): return m
        case .server(let status, let code, let m): return "\(m) (\(code), HTTP \(status))"
        }
    }
}

// MARK: - Clés de l'appareil

/// Clés d'un Mac pour un serveur. Secure Enclave si disponible, sinon clés logicielles rangées dans le trousseau
/// (Mac sans puce de sécurité, essais).
public struct DeviceKeys: Sendable {
    public enum Kind: String, Codable, Sendable { case secureEnclave = "enclave", software = "logiciel" }

    public let kind: Kind
    let agreementBlob: Data
    let signingBlob: Data

    public static func generate(preferEnclave: Bool = true) throws -> DeviceKeys {
        if preferEnclave, SecureEnclave.isAvailable {
            do {
                let a = try SecureEnclave.P256.KeyAgreement.PrivateKey()
                let s = try SecureEnclave.P256.Signing.PrivateKey()
                return DeviceKeys(kind: .secureEnclave, agreementBlob: a.dataRepresentation, signingBlob: s.dataRepresentation)
            } catch {
                // Un binaire signé ad hoc peut se voir refuser l'enclave : on retombe sur des clés logicielles.
            }
        }
        return DeviceKeys(kind: .software, agreementBlob: P256.KeyAgreement.PrivateKey().rawRepresentation,
                          signingBlob: P256.Signing.PrivateKey().rawRepresentation)
    }

    public var agreementPublicKey: P256.KeyAgreement.PublicKey {
        get throws {
            switch kind {
            case .secureEnclave: return try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: agreementBlob).publicKey
            case .software: return try P256.KeyAgreement.PrivateKey(rawRepresentation: agreementBlob).publicKey
            }
        }
    }

    public var signingPublicKey: P256.Signing.PublicKey {
        get throws {
            switch kind {
            case .secureEnclave: return try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: signingBlob).publicKey
            case .software: return try P256.Signing.PrivateKey(rawRepresentation: signingBlob).publicKey
            }
        }
    }

    /// Signature ECDSA brute (r‖s, 64 octets) sur le SHA-256 du message : ce que vérifie le serveur.
    public func sign(_ message: Data) throws -> Data {
        switch kind {
        case .secureEnclave: return try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: signingBlob).signature(for: message).rawRepresentation
        case .software: return try P256.Signing.PrivateKey(rawRepresentation: signingBlob).signature(for: message).rawRepresentation
        }
    }

    /// Forme rangée dans le trousseau : type et deux blocs. Pour l'enclave, ce sont des références chiffrées
    /// par la puce, inutilisables sur un autre Mac.
    public func serialized() -> String {
        [kind.rawValue, agreementBlob.base64EncodedString(), signingBlob.base64EncodedString()].joined(separator: ":")
    }

    public init(serialized s: String) throws {
        let parts = s.split(separator: ":").map(String.init)
        guard parts.count == 3, let kind = Kind(rawValue: parts[0]), let a = Data(base64Encoded: parts[1]),
              let g = Data(base64Encoded: parts[2]) else { throw EspaceError.keys("clés d'appareil illisibles dans le trousseau") }
        self.init(kind: kind, agreementBlob: a, signingBlob: g)
    }

    init(kind: Kind, agreementBlob: Data, signingBlob: Data) {
        self.kind = kind; self.agreementBlob = agreementBlob; self.signingBlob = signingBlob
    }

    /// Clés publiques au format x963 (non compressé, 65 octets) en base64, comme les attend le serveur.
    public func publicKeys() throws -> (agreement: String, signing: String) {
        (try agreementPublicKey.x963Representation.base64EncodedString(), try signingPublicKey.x963Representation.base64EncodedString())
    }
}

// MARK: - Trousseau

/// Secrets de l'espace dans le trousseau de session, par `/usr/bin/security` comme `KeyStore` : l'élément garde
/// l'outil dans sa liste d'accès, si bien qu'une recompilation ad hoc ne redemande pas l'autorisation.
public struct EspaceSecrets: Sendable {
    public let service: String
    public init(service: String = Espace.keychainService) { self.service = service }

    public func get(_ account: String) -> String? {
        let r = Self.security(["find-generic-password", "-s", service, "-a", account, "-w"], stdin: nil)
        guard r.status == 0 else { return nil }
        let v = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }

    /// La valeur passe par l'entrée standard de `security -i`, une commande par ligne : un saut de ligne dans la
    /// valeur ou dans le nom de compte (qui porte un identifiant rendu par le serveur) y ferait lire une seconde
    /// commande. Rien de tel n'est écrit.
    public func set(_ value: String, for account: String) throws {
        guard !value.isEmpty, !account.isEmpty, Espace.isPlain(value), Espace.isPlain(account), Espace.isPlain(service) else {
            throw EspaceError.keys("valeur ou nom de trousseau invalide")
        }
        func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        let line = "add-generic-password -U -s \(q(service)) -a \(q(account)) -l \(q("Agent Companion — espace")) -w \(q(value))\n"
        let r = Self.security(["-i"], stdin: line)
        guard r.status == 0, get(account) == value else { throw EspaceError.keys("écriture dans le trousseau refusée (code \(r.status))") }
    }

    public func delete(_ account: String) {
        _ = Self.security(["delete-generic-password", "-s", service, "-a", account], stdin: nil)
    }

    public static func tokenAccount(_ server: String) -> String { "jeton " + server }
    public static func keysAccount(_ server: String) -> String { "cles " + server }

    static func security(_ args: [String], stdin: String?) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = args
        let out = Pipe(), err = Pipe(), input = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = input
        do { try p.run() } catch { return (-1, "") }
        if let stdin { input.fileHandleForWriting.write(Data(stdin.utf8)) }
        try? input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        _ = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

// MARK: - Client de l'API

/// Appels à `agco-comptes`. Synchrones : le démon les fait hors du fil principal, une requête à la fois.
public struct EspaceClient: Sendable {
    public let server: String
    public var timeout: TimeInterval = 15

    public init(server: String) { self.server = server }

    public struct Verified: Sendable {
        public var accountID: String
        public var email: String
        public var deviceID: String
        public var token: String
        public var natsURL: String
        public var sentinel: String
    }

    public struct Me: Sendable {
        public var teams: [EspaceTeam]
        public var canCreateTeam: Bool
        public var natsURL: String
        public var sentinel: String
    }

    public func askCode(email: String) throws {
        _ = try call("POST", "/v1/connexion/demande", body: ["email": email])
    }

    public func verify(email: String, code: String, deviceName: String, keys: DeviceKeys) throws -> Verified {
        let pk = try keys.publicKeys()
        let o = try call("POST", "/v1/connexion/verifier", body: [
            "email": email, "code": code,
            "appareil": ["nom": deviceName, "cle_accord": pk.agreement, "cle_signature": pk.signing],
        ])
        guard let token = o["jeton"] as? String, let acc = o["compte"] as? [String: Any], let dev = o["appareil"] as? [String: Any],
              let nats = o["nats"] as? [String: Any], let accID = acc["id"] as? String, let devID = dev["id"] as? String,
              let url = nats["url"] as? String, let sentinel = nats["sentinelle"] as? String,
              Self.validID(accID), Self.validID(devID) else {
            throw EspaceError.transport("réponse de connexion incomplète")
        }
        return Verified(accountID: accID, email: (acc["email"] as? String) ?? email, deviceID: devID, token: token, natsURL: url, sentinel: sentinel)
    }

    /// Identifiant rendu par le serveur (`e_…`, `c_…`, `a_…`) : il sert de nom de dossier et de sujet NATS, donc rien
    /// d'autre que ces caractères. Un serveur compromis ne doit pas pouvoir y glisser `../`.
    public static func validID(_ id: String) -> Bool {
        id.range(of: #"^[a-z]_[A-Za-z0-9_-]{1,64}$"#, options: .regularExpression) != nil
    }

    public func me(token: String) throws -> Me {
        let o = try call("GET", "/v1/moi", token: token)
        let teams = (o["equipes"] as? [[String: Any]] ?? []).compactMap { t -> EspaceTeam? in
            guard let id = t["id"] as? String, Self.validID(id), let name = t["nom"] as? String, let role = t["role"] as? String else { return nil }
            return EspaceTeam(id: id, name: name, role: role, cree: (t["cree"] as? NSNumber)?.int64Value)
        }
        let nats = o["nats"] as? [String: Any] ?? [:]
        return Me(teams: teams, canCreateTeam: (o["peut_creer_equipe"] as? Bool) ?? false,
                  natsURL: (nats["url"] as? String) ?? "", sentinel: (nats["sentinelle"] as? String) ?? "")
    }

    public func createTeam(name: String, token: String) throws -> EspaceTeam {
        let o = try call("POST", "/v1/equipes", body: ["nom": name], token: token)
        guard let t = o["equipe"] as? [String: Any], let id = t["id"] as? String, Self.validID(id) else { throw EspaceError.transport("réponse de création incomplète") }
        return EspaceTeam(id: id, name: (t["nom"] as? String) ?? name, role: (o["role"] as? String) ?? "admin")
    }

    public func revokeDevice(_ id: String, token: String) throws {
        _ = try call("DELETE", "/v1/appareils/\(id)", token: token)
    }

    @discardableResult
    public func call(_ method: String, _ path: String, body: [String: Any]? = nil, token: String? = nil) throws -> [String: Any] {
        guard let url = URL(string: server + path) else { throw EspaceError.invalid("adresse invalide") }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: (Data?, URLResponse?, Error?)
        let task = URLSession.shared.dataTask(with: req) { d, r, e in result = (d, r, e); sem.signal() }
        task.resume()
        sem.wait()
        if let e = result.2 { throw EspaceError.transport("serveur injoignable : \(e.localizedDescription)") }
        guard let http = result.1 as? HTTPURLResponse else { throw EspaceError.transport("réponse vide") }
        let obj = result.0.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        guard (200..<300).contains(http.statusCode) else {
            let e = obj["erreur"] as? [String: Any]
            throw EspaceError.server(status: http.statusCode, code: (e?["code"] as? String) ?? "?",
                                     message: (e?["message"] as? String) ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
        }
        return obj
    }
}
