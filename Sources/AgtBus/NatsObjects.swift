import AgtCore
import Foundation

/// JetStream Object Store of a space team, through the `nats` client (`kit`, `envois`). Names are opaque
/// (32 hexadecimal characters): any other name is ignored.
public struct NatsObjects: Sendable {
    public let nats: String
    public let conn: NatsConn
    public let bucket: String
    /// For error messages: "kit objects", "transfers" (English keys, translated when shown).
    public let what: String

    public init(nats: String, conn: NatsConn, bucket: String, what: String) {
        self.nats = nats; self.conn = conn; self.bucket = bucket; self.what = what
    }

    func run(_ args: [String], timeout: TimeInterval = 30) -> (Int32, String) {
        NatsCLI.run(nats, conn.args + args + ["--timeout", "10s"], env: conn.env.merging(["LLMFORMAT": "1"]) { a, _ in a }, timeout: timeout)
    }

    func failure(_ action: String, _ st: Int32, _ out: String) -> AgtError {
        let detail = out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? L(format: "nats failed (code %lld)", Int64(st)) : String(out.suffix(300))
        return AgtError.internalError(L(format: "%@: %@: %@", L(what), L(action), detail))
    }

    static func temporary() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("agco-objet-\(UUID().uuidString)") }

    /// Time given to the client for `size` bytes: 2 min, plus 2 s per MB.
    static func timeout(_ size: Int) -> TimeInterval { 120 + Double(size >> 20) * 2 }

    public func names() throws -> [String] {
        let (st, out) = run(["object", "ls", bucket])
        guard st == 0 else {
            if out.contains("no objects") || out.contains("bucket is empty") { return [] }
            throw failure("listing", st, out)
        }
        return out.components(separatedBy: "\n").compactMap { line in
            let cells = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            return cells.first.flatMap { SpaceKV.isOpaque($0) ? $0 : nil }
        }
    }

    /// Content of an object, nil if it does not exist (or no longer does).
    public func get(_ name: String, sizeHint: Int = 0) throws -> Data? {
        let tmp = Self.temporary()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let (st, out) = run(["object", "get", bucket, name, "-O", tmp.path, "--no-progress", "-f"], timeout: Self.timeout(sizeHint))
        if st != 0 {
            if out.contains("not found") { return nil }
            throw failure("reading", st, out)
        }
        return try Data(contentsOf: tmp)
    }

    public func put(_ name: String, _ data: Data) throws {
        let tmp = Self.temporary()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try data.write(to: tmp)
        let (st, out) = run(["object", "put", bucket, tmp.path, "--name", name, "--no-progress", "-f"], timeout: Self.timeout(data.count))
        guard st == 0 else { throw failure("writing", st, out) }
    }

    public func delete(_ name: String) throws {
        let (st, out) = run(["object", "del", bucket, name, "-f"])
        guard st == 0 || out.contains("not found") else { throw failure("deletion", st, out) }
    }
}
