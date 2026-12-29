import CryptoKit
import Foundation

// Connection of a Mac to a self-hosted team space (`deploy/`, `server/agco-comptes`).
//
// The Mac identifies itself with two P-256 keys: a key-agreement key (to receive team key envelopes, HPKE) and
// a signing key (registry, messages). They live in the Secure Enclave when there is one; the server
// only sees their public part. The device token returned by the server goes into the keychain.

/// A space this Mac is connected to. Stored in the `space.accounts` setting, without any secret.
public struct SpaceAccount: Codable, Sendable, Equatable {
    public var server: String
    public var email: String
    public var accountID: String
    public var deviceID: String
    public var deviceName: String
    public var natsURL: String
    public var teams: [SpaceTeam]
    public var canCreateTeam: Bool
    public var connectedAt: Int64
    public var refreshedAt: Int64?

    public init(server: String, email: String, accountID: String, deviceID: String, deviceName: String, natsURL: String,
                teams: [SpaceTeam], canCreateTeam: Bool, connectedAt: Int64, refreshedAt: Int64? = nil) {
        self.server = server; self.email = email; self.accountID = accountID; self.deviceID = deviceID
        self.deviceName = deviceName; self.natsURL = natsURL; self.teams = teams; self.canCreateTeam = canCreateTeam
        self.connectedAt = connectedAt; self.refreshedAt = refreshedAt
    }
}

public struct SpaceTeam: Codable, Sendable, Equatable {
    enum CodingKeys: String, CodingKey { case id, name, role, created = "cree" }
    public var id: String
    public var name: String
    public var role: String
    /// Team creation time (ms), to tell apart two teams with the same name. Missing from an older server.
    public var created: Int64?
    public init(id: String, name: String, role: String, created: Int64? = nil) { self.id = id; self.name = name; self.role = role; self.created = created }
}

public enum Space {
    public static let settingKey = "space.accounts"
    /// `AGT_ESPACE_KEYCHAIN_SERVICE` replaces the service (isolated tests: two daemons on the same Mac, each with its
    /// own device keys and link secrets).
    public static let keychainService = ProcessInfo.processInfo.environment["AGT_ESPACE_KEYCHAIN_SERVICE"] ?? AgtIdentity.keychainService("espace")

    /// Normalized server address: explicit scheme, no trailing slash. `http://` is only allowed for the
    /// local machine; elsewhere the space is reached over HTTPS (Tailscale certificate on the tailnet).
    /// Host of a server address, for display.
    public static func host(_ server: String) -> String { URL(string: server)?.host ?? server }

    public static func normalizedServer(_ raw: String) throws -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/"), !s.hasSuffix("://") { s.removeLast() }
        if !s.contains("://") { s = "https://" + s }
        // No whitespace or control character: the address names keychain items and a folder.
        guard isPlain(s), !s.contains(" "), let u = URL(string: s), let scheme = u.scheme?.lowercased(), let host = u.host, !host.isEmpty,
              u.user == nil, u.password == nil, u.path.isEmpty || u.path == "/", u.query == nil, u.fragment == nil else {
            throw SpaceError.invalid(L(format: "invalid server address: %@", printable(raw)))
        }
        guard scheme == "https" || (scheme == "http" && isThisMachine(host)) else {
            throw SpaceError.invalid(L("https:// address expected (http:// only for this machine)"))
        }
        return s
    }

    /// The only place where a plaintext transport is allowed.
    static func isThisMachine(_ host: String) -> Bool { host == "localhost" || host == "127.0.0.1" || host == "::1" }

    /// NATS address announced by the server, checked before the device token is sent there: the CONNECT carries
    /// it, and it is also the API token. Off this machine, only `tls://` and `wss://` pass. With
    /// `tls://`, the client refuses to continue if the server does not offer TLS; with `nats://`, someone on the
    /// path would only have to strip that offer to read the token. A single address, without credentials or
    /// path: nothing else goes on the `nats` command line.
    public static func checkedNatsURL(_ raw: String) throws -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 0x20 && $0.value != 0x7F && $0 != "," }),
              let u = URL(string: s), let scheme = u.scheme?.lowercased(), let host = u.host, !host.isEmpty,
              u.user == nil, u.password == nil, u.path.isEmpty || u.path == "/", u.query == nil, u.fragment == nil else {
            throw SpaceError.invalid(L(format: "invalid NATS address: %@", printable(raw)))
        }
        switch scheme {
        case "tls", "wss": return s
        case "nats", "ws":
            guard isThisMachine(host) else {
                throw SpaceError.invalid(L(format: "this server announces an unencrypted NATS address (%@): outside this machine, the app only accepts tls:// or wss://. To be fixed on the server (NATS_URL_PUBLIQUE).", s))
            }
            return s
        default:
            throw SpaceError.invalid(L(format: "invalid NATS address: %@", printable(raw)))
        }
    }

    /// No control character or line separator (U+0085, U+2028, U+2029 included).
    public static func isPlain(_ s: String) -> Bool {
        s.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
    }

    /// Text from elsewhere, for an error message: one line, without control characters, bounded.
    static func printable(_ s: String) -> String {
        String(String(String.UnicodeScalarView(s.unicodeScalars.filter { isPlain(String($0)) })).prefix(120))
    }

    /// Server-specific folder under `Application Support` (NATS sentinel).
    public static func directory(for server: String, base: URL) -> URL {
        let host = URL(string: server)?.host ?? "serveur"
        let port = URL(string: server)?.port.map { "-\($0)" } ?? ""
        return base.appendingPathComponent("espace", isDirectory: true).appendingPathComponent(host + port, isDirectory: true)
    }

    /// Connection of the `nats` CLI to a team's NATS account: the sentinel (identity without permissions) and the
    /// token `<équipe>.<jeton d'appareil>`, which the server's auth callout exchanges for a one-hour identity in the
    /// team's account. The token goes through `NATS_TOKEN`, never as an argument: `ps` shows every
    /// process's arguments to every user of the Mac. The address is checked here, the only place the token leaves from.
    public static func natsConn(url: String, sentinel: URL, team: String, token: String) throws -> NatsConn {
        NatsConn(args: ["--server", try checkedNatsURL(url), "--creds", sentinel.path], env: ["NATS_TOKEN": "\(team).\(token)"])
    }
}

/// Connection of the `nats` CLI: arguments, and environment variables for what must not appear in `ps`.
public struct NatsConn: Sendable, Equatable {
    public var args: [String]
    public var env: [String: String]
    public init(args: [String], env: [String: String] = [:]) { self.args = args; self.env = env }
    public static func server(_ url: String) -> NatsConn { NatsConn(args: ["--server", url]) }

    /// Environment of a `nats` process: the daemon's, plus `env` (nothing added if empty).
    public func environment(_ base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String]? {
        env.isEmpty ? nil : base.merging(env) { $1 }
    }
}

public enum SpaceError: Error, CustomStringConvertible, Equatable {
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

// MARK: - Device keys

/// A Mac's keys for a server. Secure Enclave if available, otherwise software keys stored in the keychain
/// (Mac without a security chip, tests).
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
                // An ad hoc signed binary may be refused the enclave: fall back to software keys.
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

    /// Raw ECDSA signature (r‖s, 64 bytes) over the message's SHA-256: what the server verifies.
    public func sign(_ message: Data) throws -> Data {
        switch kind {
        case .secureEnclave: return try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: signingBlob).signature(for: message).rawRepresentation
        case .software: return try P256.Signing.PrivateKey(rawRepresentation: signingBlob).signature(for: message).rawRepresentation
        }
    }

    /// Form stored in the keychain: type and two blobs. For the enclave, these are references encrypted
    /// by the chip, unusable on another Mac.
    public func serialized() -> String {
        [kind.rawValue, agreementBlob.base64EncodedString(), signingBlob.base64EncodedString()].joined(separator: ":")
    }

    public init(serialized s: String) throws {
        let parts = s.split(separator: ":").map(String.init)
        guard parts.count == 3, let kind = Kind(rawValue: parts[0]), let a = Data(base64Encoded: parts[1]),
              let g = Data(base64Encoded: parts[2]) else { throw SpaceError.keys(L("device keys unreadable in the keychain")) }
        self.init(kind: kind, agreementBlob: a, signingBlob: g)
    }

    init(kind: Kind, agreementBlob: Data, signingBlob: Data) {
        self.kind = kind; self.agreementBlob = agreementBlob; self.signingBlob = signingBlob
    }

    /// Public keys in x963 format (uncompressed, 65 bytes) as base64, as the server expects them.
    public func publicKeys() throws -> (agreement: String, signing: String) {
        (try agreementPublicKey.x963Representation.base64EncodedString(), try signingPublicKey.x963Representation.base64EncodedString())
    }
}

// MARK: - Trousseau

/// Space secrets in the session keychain, through `/usr/bin/security` like `KeyStore`: the item keeps
/// the tool in its access list, so an ad hoc rebuild does not ask for authorization again.
public struct SpaceSecrets: Sendable {
    public let service: String
    public init(service: String = Space.keychainService) { self.service = service }

    public func get(_ account: String) -> String? {
        let r = Self.security(["find-generic-password", "-s", service, "-a", account, "-w"], stdin: nil)
        guard r.status == 0 else { return nil }
        let v = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }

    /// The value goes through the standard input of `security -i`, one command per line: a newline in the
    /// value or in the account name (which carries an identifier returned by the server) would make it read a second
    /// command. Nothing like that is written.
    public func set(_ value: String, for account: String) throws {
        guard !value.isEmpty, !account.isEmpty, Space.isPlain(value), Space.isPlain(account), Space.isPlain(service) else {
            throw SpaceError.keys(L("invalid keychain value or name"))
        }
        func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        let line = "add-generic-password -U -s \(q(service)) -a \(q(account)) -l \(q("Agent Companion — espace")) -w \(q(value))\n"
        let r = Self.security(["-i"], stdin: line)
        guard r.status == 0, get(account) == value else { throw SpaceError.keys(L(format: "keychain write refused (code %lld)", Int64(r.status))) }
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

/// Calls to `agco-comptes`. Synchronous: the daemon makes them off the main thread, one request at a time.
public struct SpaceClient: Sendable {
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
        public var teams: [SpaceTeam]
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
            throw SpaceError.transport(L("incomplete sign-in response"))
        }
        return Verified(accountID: accID, email: (acc["email"] as? String) ?? email, deviceID: devID, token: token, natsURL: url, sentinel: sentinel)
    }

    /// Identifier returned by the server (`e_…`, `c_…`, `a_…`): it is used as a folder name and NATS subject, so nothing
    /// but these characters. A compromised server must not be able to slip `../` into it.
    public static func validID(_ id: String) -> Bool {
        id.range(of: #"^[a-z]_[A-Za-z0-9_-]{1,64}$"#, options: .regularExpression) != nil
    }

    public func me(token: String) throws -> Me {
        let o = try call("GET", "/v1/moi", token: token)
        let teams = (o["equipes"] as? [[String: Any]] ?? []).compactMap { t -> SpaceTeam? in
            guard let id = t["id"] as? String, Self.validID(id), let name = t["nom"] as? String, let role = t["role"] as? String else { return nil }
            return SpaceTeam(id: id, name: name, role: role, created: (t["cree"] as? NSNumber)?.int64Value)
        }
        let nats = o["nats"] as? [String: Any] ?? [:]
        return Me(teams: teams, canCreateTeam: (o["peut_creer_equipe"] as? Bool) ?? false,
                  natsURL: (nats["url"] as? String) ?? "", sentinel: (nats["sentinelle"] as? String) ?? "")
    }

    public func createTeam(name: String, token: String) throws -> SpaceTeam {
        let o = try call("POST", "/v1/equipes", body: ["nom": name], token: token)
        guard let t = o["equipe"] as? [String: Any], let id = t["id"] as? String, Self.validID(id) else { throw SpaceError.transport(L("incomplete creation response")) }
        return SpaceTeam(id: id, name: (t["nom"] as? String) ?? name, role: (o["role"] as? String) ?? "admin")
    }

    public func revokeDevice(_ id: String, token: String) throws {
        _ = try call("DELETE", "/v1/appareils/\(id)", token: token)
    }

    @discardableResult
    public func call(_ method: String, _ path: String, body: [String: Any]? = nil, token: String? = nil) throws -> [String: Any] {
        guard let url = URL(string: server + path) else { throw SpaceError.invalid(L("invalid address")) }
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
        if let e = result.2 { throw SpaceError.transport(L(format: "server unreachable: %@", e.localizedDescription)) }
        guard let http = result.1 as? HTTPURLResponse else { throw SpaceError.transport(L("empty response")) }
        let obj = result.0.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        guard (200..<300).contains(http.statusCode) else {
            let e = obj["erreur"] as? [String: Any]
            throw SpaceError.server(status: http.statusCode, code: (e?["code"] as? String) ?? "?",
                                     message: (e?["message"] as? String) ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
        }
        return obj
    }
}
