import AgtCore
import Foundation

/// Runs the `nats` client and returns its exit code and its output (standard output and error merged).
public enum NatsCLI {
    public static func run(_ nats: String, _ args: [String], env: [String: String] = [:], timeout: TimeInterval = 5) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: nats)
        p.arguments = args
        if let e = NatsConn(args: [], env: env).environment() { p.environment = e }
        let out = Pipe()
        p.standardOutput = out; p.standardError = out
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return (-1, L(format: "nats not found (%@)", nats)) }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        return (p.terminationStatus, String(decoding: d, as: UTF8.self))
    }
}

/// What the team service expects from a card bucket: a team bus's plaintext bucket (`TeamKV`), or the
/// encrypted one of a space team (`SpaceKV`). The keys handled are always the logical keys
/// (`<personne>.<session>`, `_espace`, `_membre.<identité>`).
public protocol TeamCardStore: TeamKVStore, Sendable {
    var bucket: String { get }
    func bucketState() -> (exists: Bool, error: String?)
    func createBucket(ttl: String) throws
    func put(_ key: String, _ value: Data) throws
    func delete(_ key: String) throws
    func purge(_ key: String) throws
    func get(_ key: String) throws -> String?
    /// Every readable entry, reserved ones included.
    func all() throws -> [(key: String, value: String)]
    func info() throws -> (ttlHours: Double?, history: Int?)
    /// Is the `_espace` description only read when signed by a team admin? True for a space team;
    /// false for a plaintext bus, where its rules are only followed once accepted on this Mac (`TeamSpaceAccepted`).
    var spaceSignedByAdmin: Bool { get }
}

extension TeamCardStore {
    public var spaceSignedByAdmin: Bool { false }

    public func createBucket() throws { try createBucket(ttl: "\(TeamCards.bucketTTLHours)h") }

    /// "Check access": writes a probe key `_verif.<identité>`, reads it back, purges it, and reads the bucket
    /// configuration. Touches no other key.
    public func checkAccess(identity: String) -> TeamAccessCheck {
        let key = TeamKeys.check(identity)
        let token = UUID().uuidString.lowercased()
        var r = TeamAccessCheck(write: false, read: false, cleaned: false, latencyMs: nil, error: nil, ttlHours: nil, history: nil)
        let t0 = Date()
        do {
            try put(key, Data(token.utf8))
            r.write = true
            let back = try get(key)
            r.latencyMs = Int(Date().timeIntervalSince(t0) * 1000)
            r.read = back?.trimmingCharacters(in: .whitespacesAndNewlines) == token
            if !r.read { r.error = L("the value read back is not the one written") }
        } catch {
            r.error = (error as? AgtError)?.message ?? "\(error)"
        }
        if r.write {
            do { try purge(key); r.cleaned = true } catch { r.error = r.error ?? (error as? AgtError)?.message ?? "\(error)" }
        }
        if let i = try? info() { r.ttlHours = i.ttlHours; r.history = i.history }
        return r
    }
}

/// JetStream key-value bucket for team cards, through the `nats` client (`nats kv …`).
/// Never creates the bucket on its own: `createBucket` is only called on explicit request (space creation).
public struct TeamKV: TeamCardStore {
    public var nats: String
    /// Connection: `--server <url>`, plus a team account's identity for the space (`Space.natsConn`).
    public var conn: NatsConn
    public var bucket: String

    public init(nats: String, url: String, bucket: String) { self.init(nats: nats, conn: .server(url), bucket: bucket) }
    public init(nats: String, conn: NatsConn, bucket: String) { self.nats = nats; self.conn = conn; self.bucket = bucket }

    func run(_ args: [String], timeout: TimeInterval = 8) -> (Int32, String) {
        NatsCLI.run(nats, conn.args + args + ["--timeout", "5s"], env: conn.env, timeout: timeout)
    }

    static func failure(_ out: String) -> String {
        out.split(separator: "\n").last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? L("nats: failed")
    }

    /// Conditional write refused by the server (`wrong last sequence`, JetStream code 10071).
    static func isConflict(_ out: String) -> Bool {
        out.contains("wrong last sequence") || out.contains("10071") || out.contains("key exists")
    }

    /// Does the bucket exist? Tells "missing" from "unreachable", for the state shown in the app.
    public func bucketState() -> (exists: Bool, error: String?) {
        let (st, out) = run(["kv", "info", bucket])
        if st == 0 { return (true, nil) }
        if out.contains("bucket not found") || out.contains("stream not found") { return (false, nil) }
        return (false, Self.failure(out))
    }

    /// Creates the bucket: one value per key (no history), TTL of `TeamCards.bucketTTLHours`, cards of 16 KiB at most.
    /// `ttl` is only changed by tests (expiry within a few seconds).
    public func createBucket(ttl: String) throws {
        let (st, out) = run(["kv", "add", bucket, "--history", "1", "--ttl", ttl, "--storage", "file",
                             "--max-value-size", "16384", "--description", "Agent Companion : espace d'équipe (cartes de session)"], timeout: 12)
        guard st == 0 else { throw AgtError.refused(L(format: "creating bucket %@: %@", bucket, Self.failure(out))) }
    }

    public func put(_ key: String, _ value: Data) throws {
        let (st, out) = run(["kv", "put", bucket, key, String(decoding: value, as: UTF8.self)])
        guard st == 0 else { throw AgtError.refused(L(format: "publishing %@: %@", key, Self.failure(out))) }
    }

    public func create(_ key: String, _ value: Data) throws {
        let (st, out) = run(["kv", "create", bucket, key, String(decoding: value, as: UTF8.self)])
        if st == 0 { return }
        if Self.isConflict(out) { throw TeamKVError.conflict(key) }
        throw AgtError.refused(L(format: "creating %@: %@", key, Self.failure(out)))
    }

    public func update(_ key: String, _ value: Data, revision: UInt64) throws {
        let (st, out) = run(["kv", "update", bucket, key, String(decoding: value, as: UTF8.self), "\(revision)"])
        if st == 0 { return }
        if Self.isConflict(out) { throw TeamKVError.conflict(key) }
        throw AgtError.refused(L(format: "updating %@: %@", key, Self.failure(out)))
    }

    public func delete(_ key: String) throws {
        let (st, out) = run(["kv", "del", bucket, key, "-f"])
        guard st == 0 || out.contains("key not found") else { throw AgtError.refused(L(format: "removing %@: %@", key, Self.failure(out))) }
    }

    /// Removes a key and its history (the access check's probe key).
    public func purge(_ key: String) throws {
        let (st, out) = run(["kv", "purge", bucket, key, "-f"])
        guard st == 0 || out.contains("key not found") else { throw AgtError.refused(L(format: "purging %@: %@", key, Self.failure(out))) }
    }

    nonisolated(unsafe) static let keyRE = try! NSRegularExpression(pattern: #"^[A-Za-z0-9_=/.-]+$"#)

    public func keys() throws -> [String] {
        let (st, out) = run(["kv", "ls", bucket])
        guard st == 0 else { throw AgtError.refused(L(format: "listing bucket %@: %@", bucket, Self.failure(out))) }
        return out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { k in
            Self.keyRE.firstMatch(in: k, range: NSRange(location: 0, length: (k as NSString).length)) != nil
        }
    }

    /// Value of a key, nil if it disappeared between listing and reading (TTL, removal).
    public func get(_ key: String) throws -> String? {
        let (st, out) = run(["kv", "get", bucket, key, "--raw"])
        if st == 0 { return out }
        if out.contains("key not found") { return nil }
        throw AgtError.refused(L(format: "reading %@: %@", key, Self.failure(out)))
    }

    public func all() throws -> [(key: String, value: String)] {
        try keys().compactMap { k in try get(k).map { (k, $0) } }
    }

    /// Latest entry of a key with its revision and write date. Read from the bucket's stream (`KV_<seau>`):
    /// `nats kv get` only gives the date to the second, in local time and as text; the stream gives it in JSON, with
    /// the exact value (base64). A delete or purge marker counts as missing.
    public func entry(_ key: String) throws -> TeamKVEntry? {
        let (st, out) = run(["stream", "get", "KV_\(bucket)", "--last-for", "$KV.\(bucket).\(key)", "--json"])
        if st != 0 {
            if out.contains("no message found") || out.contains("10037") { return nil }
            throw AgtError.refused(L(format: "reading %@: %@", key, Self.failure(out)))
        }
        return Self.parseEntry(key: key, json: out)
    }

    static func parseEntry(key: String, json: String) -> TeamKVEntry? {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let seq = (o["seq"] as? NSNumber)?.uint64Value else { return nil }
        if let h = o["hdrs"] as? String, let hd = Data(base64Encoded: h) {
            let headers = String(decoding: hd, as: UTF8.self)
            if headers.contains("KV-Operation: DEL") || headers.contains("KV-Operation: PURGE") { return nil }
        }
        let value = (o["data"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
        let at = (o["time"] as? String).flatMap(parseTime) ?? 0
        return TeamKVEntry(key: key, value: value, revision: seq, writtenAt: at)
    }

    /// Server RFC 3339 date (`2026-11-23T18:39:57.199304Z`), in milliseconds. The fractional digits are read separately:
    /// the server writes up to nine, more than `ISO8601DateFormatter` accepts.
    static func parseTime(_ s: String) -> Int64? {
        var base = s, frac = 0.0
        if let dot = s.firstIndex(of: "."), let end = s[dot...].firstIndex(where: { !$0.isNumber && $0 != "." }) {
            frac = Double("0" + s[dot..<end]) ?? 0
            base = String(s[..<dot]) + String(s[end...])
        }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        guard let d = f.date(from: base) else { return nil }
        return Int64((d.timeIntervalSince1970 + frac) * 1000)
    }

    /// Bucket configuration: entry lifetime (hours) and number of values kept per key.
    public func info() throws -> (ttlHours: Double?, history: Int?) {
        let (st, out) = run(["stream", "info", "KV_\(bucket)", "--json"])
        guard st == 0, let o = (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any],
              let config = o["config"] as? [String: Any] else {
            throw AgtError.refused(L(format: "configuration of bucket %@: %@", bucket, Self.failure(out)))
        }
        let age = (config["max_age"] as? NSNumber)?.doubleValue
        return (age.flatMap { $0 > 0 ? $0 / 3.6e12 : nil }, (config["max_msgs_per_subject"] as? NSNumber)?.intValue)
    }
}

/// Repository of a folder: root, normalized remote, branch, linked worktrees. Read without taking a lock
/// (`GIT_OPTIONAL_LOCKS=0`).
public enum TeamGit {
    static func git(_ cwd: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", cwd] + args
        var env = ProcessInfo.processInfo.environment
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_TERMINAL_PROMPT"] = "0"
        p.environment = env
        let out = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: killer)
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        guard p.terminationStatus == 0 else { return nil }
        let s = String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    /// The folder, or if it has disappeared (worktree deleted since), the closest parent that still exists, without
    /// going up to the home folder or the root: a dotfiles repository sitting in `~`
    /// must not pick up a session whose folder has disappeared.
    static func existingDir(_ cwd: String, home: String = NSHomeDirectory()) -> String? {
        let fm = FileManager.default
        var dir = (cwd as NSString).standardizingPath
        if fm.fileExists(atPath: dir) { return dir }
        while true {
            let parent = (dir as NSString).deletingLastPathComponent
            guard parent != dir, parent != "/", parent != home, !parent.isEmpty else { return nil }
            dir = parent
            if fm.fileExists(atPath: dir) { return dir }
        }
    }

    /// nil outside a repository, or for a repository without a remote (a purely local repository is not shared).
    ///
    /// Three layouts: a folder of an ordinary repository (root via `--show-toplevel`, which climbs up from
    /// subfolders); a linked worktree; and the folder containing a bare repository and its worktrees (`.git` pointing
    /// to `.bare`, `core.bare = true`). In the last case the folder is not a working tree and
    /// `--show-toplevel` fails ("this operation must be run in a work tree"): the root is that folder, and
    /// files belong to the worktree that contains them.
    public static func info(cwd: String) -> TeamRepoInfo? {
        guard let dir = existingDir(cwd) else { return nil }
        var remote = git(dir, ["remote", "get-url", "origin"])
        if remote == nil, let first = git(dir, ["remote"])?.split(separator: "\n").first {
            remote = git(dir, ["remote", "get-url", String(first)])
        }
        guard let r = remote.flatMap(TeamRepo.normalize) else { return nil }
        let worktrees = git(dir, ["worktree", "list", "--porcelain"]).map(TeamWorktree.parse) ?? []
        if let root = git(dir, ["rev-parse", "--show-toplevel"]) {
            let branch = git(dir, ["rev-parse", "--abbrev-ref", "HEAD"]).flatMap { $0 == "HEAD" ? nil : $0 }
            return TeamRepoInfo(root: root, remote: r, branch: branch, worktrees: worktrees)
        }
        guard git(dir, ["rev-parse", "--is-bare-repository"]) == "true" else { return nil }
        // The bare repository's branch (its HEAD) does not say what the session is working on: the branch of the
        // worktree holding the modified files replaces it (`TeamCards.build`).
        return TeamRepoInfo(root: bareRoot(gitDir: git(dir, ["rev-parse", "--absolute-git-dir"])) ?? dir, remote: r, branch: nil,
                            worktrees: worktrees)
    }

    /// Root of a bare repository: the folder containing it if that folder has the `.git` pointing to it (`app/.git` → `app/.bare`),
    /// otherwise the bare repository itself.
    static func bareRoot(gitDir: String?) -> String? {
        guard let g = gitDir else { return nil }
        let parent = (g as NSString).deletingLastPathComponent
        return FileManager.default.fileExists(atPath: (parent as NSString).appendingPathComponent(".git")) ? parent : g
    }
}
