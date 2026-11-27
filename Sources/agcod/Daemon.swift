import AgtCore
import Foundation
import GRDB

/// État partagé du démon.
final class Daemon: @unchecked Sendable {
    let paths: AgtPaths
    let db: DatabasePool
    let server: SocketServer
    let startedAt = nowMs()
    let signer = CodeSignature.currentSigner()
    /// Lu une fois : un paquet remplacé par une mise à jour ne change pas le binaire qui tourne.
    let app = AgtIdentity.enclosingApp(of: Bundle.main.executableURL)
    var ingestStatus: () -> IngestStatus? = { nil }

    init(paths: AgtPaths, db: DatabasePool) {
        self.paths = paths
        self.db = db
        self.server = SocketServer(path: paths.socket.path)
    }

    func status() throws -> DaemonStatus {
        let ingest = ingestStatus()
        return try db.read { db in
            DaemonStatus(
                schema_version: try AgtDatabase.schemaVersion(db),
                daemon_version: AgtIdentity.version,
                protocol_version: AgtProtocol.version,
                pid: getpid(),
                started_at: startedAt,
                uptime_s: Double(nowMs() - startedAt) / 1000,
                database: paths.database.path,
                profiles: try Int.fetchOne(db, sql: "SELECT count(*) FROM profiles") ?? 0,
                sessions: try Int.fetchOne(db, sql: "SELECT count(*) FROM sessions WHERE deleted_at IS NULL") ?? 0,
                messages: try Int.fetchOne(db, sql: "SELECT count(*) FROM messages") ?? 0,
                ingest: ingest,
                signed_identity: signer,
                daemon_bundle: app?.path,
                daemon_build: app?.build)
        }
    }

    func registerCoreMethods() {
        server.register("daemon.status") { [unowned self] _ in try JSONValue.from(self.status()) }
        server.register("settings.get") { [unowned self] p in
            guard let key = p?["key"]?.stringValue else {
                let rows = try self.db.read { db in try Row.fetchAll(db, sql: "SELECT key, value FROM settings") }
                var o: [String: JSONValue] = [:]
                for r in rows { o[r["key"]] = Self.decodeSetting(r["value"]) }
                return .object(o)
            }
            let v: String? = try self.db.read { db in try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [key]) }
            return Self.decodeSetting(v)
        }
        server.register("settings.set") { [unowned self] p in
            guard let key = p?["key"]?.stringValue, let value = p?["value"] else { throw AgtError.invalid("key et value attendus") }
            let data = try JSONEncoder.agtLine.encode(value)
            try self.db.write { db in
                try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                               arguments: [key, String(decoding: data, as: UTF8.self)])
            }
            self.server.notifyChanged(["settings"])
            return ["ok": true]
        }
    }

    static func decodeSetting(_ s: String?) -> JSONValue {
        guard let s, let d = s.data(using: .utf8), let v = try? JSONDecoder().decode(JSONValue.self, from: d) else { return .null }
        return v
    }

    func setting<T: Decodable>(_ key: String, as: T.Type) -> T? {
        guard let s = try? db.read({ db in try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [key]) }),
              let d = s.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }
}
