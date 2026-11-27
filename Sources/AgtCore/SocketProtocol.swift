import Foundation

/// Protocole de la socket du démon (spec §6) : JSON, un objet par ligne.
public enum AgtProtocol {
    public static let version = 1
}

public struct AgtRequest: Codable, Sendable {
    public var v: Int
    public var id: Int64
    public var method: String
    public var params: JSONValue?
    public init(id: Int64, method: String, params: JSONValue? = nil) {
        self.v = AgtProtocol.version; self.id = id; self.method = method; self.params = params
    }
}

public struct AgtError: Codable, Sendable, Error, CustomStringConvertible {
    public var code: String
    public var message: String
    public init(_ code: String, _ message: String) { self.code = code; self.message = message }
    public var description: String { "\(code): \(message)" }

    public static func notFound(_ m: String) -> AgtError { AgtError("introuvable", m) }
    public static func invalid(_ m: String) -> AgtError { AgtError("parametres", m) }
    public static func refused(_ m: String) -> AgtError { AgtError("refuse", m) }
    public static func internalError(_ m: String) -> AgtError { AgtError("interne", m) }
    /// Le terminal n'a pas répondu dans le délai : l'action a pu se faire quand même, plus tard.
    public static func timedOut(_ m: String) -> AgtError { AgtError("delai", m) }
    public var isTimeout: Bool { code == "delai" }
}

public struct AgtResponse: Codable, Sendable {
    public var id: Int64
    public var ok: Bool
    public var result: JSONValue?
    public var error: AgtError?
    public init(id: Int64, result: JSONValue) { self.id = id; self.ok = true; self.result = result }
    public init(id: Int64, error: AgtError) { self.id = id; self.ok = false; self.error = error }
}

/// Événement poussé aux abonnés (`events.subscribe`).
public struct AgtEvent: Codable, Sendable {
    public var event: String
    public var tables: [String]?
    public var data: JSONValue?
    public init(event: String, tables: [String]? = nil, data: JSONValue? = nil) {
        self.event = event; self.tables = tables; self.data = data
    }
}

/// Ligne reçue par un client : réponse ou événement.
public enum AgtIncoming: Sendable {
    case response(AgtResponse)
    case event(AgtEvent)

    public static func parse(_ data: Data) -> AgtIncoming? {
        let dec = JSONDecoder()
        if let r = try? dec.decode(AgtResponse.self, from: data) { return .response(r) }
        if let e = try? dec.decode(AgtEvent.self, from: data) { return .event(e) }
        return nil
    }
}

public extension JSONEncoder {
    static let agtLine: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()
}

/// Résultat de `daemon.status`.
public struct DaemonStatus: Codable, Sendable {
    public var schema_version: Int
    public var daemon_version: String
    public var protocol_version: Int
    public var pid: Int32
    public var started_at: Int64
    public var uptime_s: Double
    public var database: String
    public var profiles: Int
    public var sessions: Int
    public var messages: Int
    public var ingest: IngestStatus?
    public var signed_identity: String?
    /// Paquet dont le démon a été lancé et son build (`AgtIdentity.enclosingApp`), lus à son démarrage ; absents
    /// hors d'un paquet et dans un démon antérieur aux mises à jour automatiques (écart 97).
    public var daemon_bundle: String?
    public var daemon_build: String?

    public init(schema_version: Int, daemon_version: String, protocol_version: Int, pid: Int32,
                started_at: Int64, uptime_s: Double, database: String, profiles: Int, sessions: Int,
                messages: Int, ingest: IngestStatus? = nil, signed_identity: String? = nil,
                daemon_bundle: String? = nil, daemon_build: String? = nil) {
        self.schema_version = schema_version; self.daemon_version = daemon_version
        self.protocol_version = protocol_version; self.pid = pid; self.started_at = started_at
        self.uptime_s = uptime_s; self.database = database; self.profiles = profiles
        self.sessions = sessions; self.messages = messages; self.ingest = ingest
        self.signed_identity = signed_identity; self.daemon_bundle = daemon_bundle; self.daemon_build = daemon_build
    }
}

public struct IngestStatus: Codable, Sendable {
    public var running: Bool
    public var files_total: Int
    public var files_done: Int
    public var last_full_scan_ms: Int64?
    public var last_scan_at: Int64?
    public var ingest_errors: Int
    /// Types de ligne inconnus rencontrés (spec §4.2), pour repérer un changement de format.
    public var ignored_types: [String: Int]
    public init(running: Bool = false, files_total: Int = 0, files_done: Int = 0, last_full_scan_ms: Int64? = nil,
                last_scan_at: Int64? = nil, ingest_errors: Int = 0, ignored_types: [String: Int] = [:]) {
        self.running = running; self.files_total = files_total; self.files_done = files_done
        self.last_full_scan_ms = last_full_scan_ms; self.last_scan_at = last_scan_at
        self.ingest_errors = ingest_errors; self.ignored_types = ignored_types
    }
}
