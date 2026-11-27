import AgtCore
import Foundation

/// Object Store JetStream d'une équipe de l'espace, par le client `nats` (`kit`, `envois`). Les noms sont opaques
/// (32 caractères hexadécimaux) : tout autre nom est ignoré.
public struct NatsObjects: Sendable {
    public let nats: String
    public let conn: NatsConn
    public let bucket: String
    /// Pour les messages d'erreur : « objets du kit », « envois ».
    public let what: String

    public init(nats: String, conn: NatsConn, bucket: String, what: String) {
        self.nats = nats; self.conn = conn; self.bucket = bucket; self.what = what
    }

    func run(_ args: [String], timeout: TimeInterval = 30) -> (Int32, String) {
        NatsCLI.run(nats, conn.args + args + ["--timeout", "10s"], env: conn.env.merging(["LLMFORMAT": "1"]) { a, _ in a }, timeout: timeout)
    }

    func failure(_ action: String, _ st: Int32, _ out: String) -> AgtError {
        AgtError.internalError("\(what) : \(action) : \(out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "nats a échoué (code \(st))" : String(out.suffix(300)))")
    }

    static func temporary() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("agco-objet-\(UUID().uuidString)") }

    /// Temps laissé au client pour `size` octets : 2 min, plus 2 s par Mo.
    static func timeout(_ size: Int) -> TimeInterval { 120 + Double(size >> 20) * 2 }

    public func names() throws -> [String] {
        let (st, out) = run(["object", "ls", bucket])
        guard st == 0 else {
            if out.contains("no objects") || out.contains("bucket is empty") { return [] }
            throw failure("liste", st, out)
        }
        return out.components(separatedBy: "\n").compactMap { line in
            let cells = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            return cells.first.flatMap { EspaceKV.isOpaque($0) ? $0 : nil }
        }
    }

    /// Contenu d'un objet, nil s'il n'existe pas (ou plus).
    public func get(_ name: String, sizeHint: Int = 0) throws -> Data? {
        let tmp = Self.temporary()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let (st, out) = run(["object", "get", bucket, name, "-O", tmp.path, "--no-progress", "-f"], timeout: Self.timeout(sizeHint))
        if st != 0 {
            if out.contains("not found") { return nil }
            throw failure("lecture", st, out)
        }
        return try Data(contentsOf: tmp)
    }

    public func put(_ name: String, _ data: Data) throws {
        let tmp = Self.temporary()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try data.write(to: tmp)
        let (st, out) = run(["object", "put", bucket, tmp.path, "--name", name, "--no-progress", "-f"], timeout: Self.timeout(data.count))
        guard st == 0 else { throw failure("écriture", st, out) }
    }

    public func delete(_ name: String) throws {
        let (st, out) = run(["object", "del", bucket, name, "-f"])
        guard st == 0 || out.contains("not found") else { throw failure("suppression", st, out) }
    }
}
