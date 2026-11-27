import AgtCore
import Foundation

/// Lance le client `nats` et rend son code de sortie et sa sortie (standard et erreur mêlées).
public enum NatsCLI {
    public static func run(_ nats: String, _ args: [String], env: [String: String] = [:], timeout: TimeInterval = 5) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: nats)
        p.arguments = args
        if let e = NatsConn(args: [], env: env).environment() { p.environment = e }
        let out = Pipe()
        p.standardOutput = out; p.standardError = out
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return (-1, "nats introuvable (\(nats))") }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        return (p.terminationStatus, String(decoding: d, as: UTF8.self))
    }
}

/// Ce que le service d'équipe attend d'un seau de cartes : le seau en clair d'un bus d'équipe (`TeamKV`), ou celui,
/// chiffré, d'une équipe de l'espace (`EspaceKV`). Les clés manipulées sont toujours les clés logiques
/// (`<personne>.<session>`, `_espace`, `_membre.<identité>`).
public protocol TeamCardStore: TeamKVStore, Sendable {
    var bucket: String { get }
    func bucketState() -> (exists: Bool, error: String?)
    func createBucket(ttl: String) throws
    func put(_ key: String, _ value: Data) throws
    func delete(_ key: String) throws
    func purge(_ key: String) throws
    func get(_ key: String) throws -> String?
    /// Toutes les entrées lisibles, réservées comprises.
    func all() throws -> [(key: String, value: String)]
    func info() throws -> (ttlHours: Double?, history: Int?)
    /// La description `_espace` n'est-elle lue que signée par un admin de l'équipe ? Vrai pour une équipe de l'espace ;
    /// faux pour un bus en clair, où ses règles ne sont suivies qu'une fois acceptées sur ce Mac (`TeamSpaceAccepted`).
    var spaceSignedByAdmin: Bool { get }
}

extension TeamCardStore {
    public var spaceSignedByAdmin: Bool { false }

    public func createBucket() throws { try createBucket(ttl: "\(TeamCards.bucketTTLHours)h") }

    /// « Vérifier l'accès » : écrit une clé d'essai `_verif.<identité>`, la relit, la purge, et lit la configuration du
    /// seau. Ne touche à aucune autre clé.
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
            if !r.read { r.error = "la valeur relue n'est pas celle écrite" }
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

/// Seau clé-valeur JetStream des cartes d'équipe, par le client `nats` (`nats kv …`).
/// Ne crée jamais le seau de lui-même : `createBucket` n'est appelé que sur demande explicite (création de l'espace).
public struct TeamKV: TeamCardStore {
    public var nats: String
    /// Connexion : `--server <url>`, plus l'identité d'un compte d'équipe pour l'espace (`Espace.natsConn`).
    public var conn: NatsConn
    public var bucket: String

    public init(nats: String, url: String, bucket: String) { self.init(nats: nats, conn: .server(url), bucket: bucket) }
    public init(nats: String, conn: NatsConn, bucket: String) { self.nats = nats; self.conn = conn; self.bucket = bucket }

    func run(_ args: [String], timeout: TimeInterval = 8) -> (Int32, String) {
        NatsCLI.run(nats, conn.args + args + ["--timeout", "5s"], env: conn.env, timeout: timeout)
    }

    static func failure(_ out: String) -> String {
        out.split(separator: "\n").last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? "nats : échec"
    }

    /// Écriture conditionnelle refusée par le serveur (`wrong last sequence`, code JetStream 10071).
    static func isConflict(_ out: String) -> Bool {
        out.contains("wrong last sequence") || out.contains("10071") || out.contains("key exists")
    }

    /// Le seau existe-t-il ? Distingue « absent » d'« injoignable », pour l'état montré dans l'app.
    public func bucketState() -> (exists: Bool, error: String?) {
        let (st, out) = run(["kv", "info", bucket])
        if st == 0 { return (true, nil) }
        if out.contains("bucket not found") || out.contains("stream not found") { return (false, nil) }
        return (false, Self.failure(out))
    }

    /// Crée le seau : une valeur par clé (pas d'historique), TTL de `TeamCards.bucketTTLHours`, cartes de 16 Kio au plus.
    /// `ttl` n'est changé que par les essais (expiration en quelques secondes).
    public func createBucket(ttl: String) throws {
        let (st, out) = run(["kv", "add", bucket, "--history", "1", "--ttl", ttl, "--storage", "file",
                             "--max-value-size", "16384", "--description", "Agent Companion : espace d'équipe (cartes de session)"], timeout: 12)
        guard st == 0 else { throw AgtError.refused("création du seau \(bucket) : \(Self.failure(out))") }
    }

    public func put(_ key: String, _ value: Data) throws {
        let (st, out) = run(["kv", "put", bucket, key, String(decoding: value, as: UTF8.self)])
        guard st == 0 else { throw AgtError.refused("publication de \(key) : \(Self.failure(out))") }
    }

    public func create(_ key: String, _ value: Data) throws {
        let (st, out) = run(["kv", "create", bucket, key, String(decoding: value, as: UTF8.self)])
        if st == 0 { return }
        if Self.isConflict(out) { throw TeamKVError.conflict(key) }
        throw AgtError.refused("création de \(key) : \(Self.failure(out))")
    }

    public func update(_ key: String, _ value: Data, revision: UInt64) throws {
        let (st, out) = run(["kv", "update", bucket, key, String(decoding: value, as: UTF8.self), "\(revision)"])
        if st == 0 { return }
        if Self.isConflict(out) { throw TeamKVError.conflict(key) }
        throw AgtError.refused("mise à jour de \(key) : \(Self.failure(out))")
    }

    public func delete(_ key: String) throws {
        let (st, out) = run(["kv", "del", bucket, key, "-f"])
        guard st == 0 || out.contains("key not found") else { throw AgtError.refused("retrait de \(key) : \(Self.failure(out))") }
    }

    /// Retire une clé et son historique (clé d'essai de la vérification d'accès).
    public func purge(_ key: String) throws {
        let (st, out) = run(["kv", "purge", bucket, key, "-f"])
        guard st == 0 || out.contains("key not found") else { throw AgtError.refused("purge de \(key) : \(Self.failure(out))") }
    }

    nonisolated(unsafe) static let keyRE = try! NSRegularExpression(pattern: #"^[A-Za-z0-9_=/.-]+$"#)

    public func keys() throws -> [String] {
        let (st, out) = run(["kv", "ls", bucket])
        guard st == 0 else { throw AgtError.refused("liste du seau \(bucket) : \(Self.failure(out))") }
        return out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { k in
            Self.keyRE.firstMatch(in: k, range: NSRange(location: 0, length: (k as NSString).length)) != nil
        }
    }

    /// Valeur d'une clé, nil si elle a disparu entre la liste et la lecture (TTL, retrait).
    public func get(_ key: String) throws -> String? {
        let (st, out) = run(["kv", "get", bucket, key, "--raw"])
        if st == 0 { return out }
        if out.contains("key not found") { return nil }
        throw AgtError.refused("lecture de \(key) : \(Self.failure(out))")
    }

    public func all() throws -> [(key: String, value: String)] {
        try keys().compactMap { k in try get(k).map { (k, $0) } }
    }

    /// Dernière entrée d'une clé avec sa révision et sa date d'écriture. Lue dans le flux du seau (`KV_<seau>`) :
    /// `nats kv get` ne donne la date qu'à la seconde, en heure locale et en texte ; le flux la donne en JSON, avec
    /// la valeur exacte (base64). Un marqueur de suppression ou de purge compte comme absent.
    public func entry(_ key: String) throws -> TeamKVEntry? {
        let (st, out) = run(["stream", "get", "KV_\(bucket)", "--last-for", "$KV.\(bucket).\(key)", "--json"])
        if st != 0 {
            if out.contains("no message found") || out.contains("10037") { return nil }
            throw AgtError.refused("lecture de \(key) : \(Self.failure(out))")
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

    /// Date RFC 3339 du serveur (`2026-11-23T18:39:57.199304Z`), en millisecondes. Les décimales sont lues à part :
    /// le serveur en écrit jusqu'à neuf, plus que n'en accepte `ISO8601DateFormatter`.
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

    /// Configuration du seau : durée de vie des entrées (heures) et nombre de valeurs gardées par clé.
    public func info() throws -> (ttlHours: Double?, history: Int?) {
        let (st, out) = run(["stream", "info", "KV_\(bucket)", "--json"])
        guard st == 0, let o = (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any],
              let config = o["config"] as? [String: Any] else {
            throw AgtError.refused("configuration du seau \(bucket) : \(Self.failure(out))")
        }
        let age = (config["max_age"] as? NSNumber)?.doubleValue
        return (age.flatMap { $0 > 0 ? $0 / 3.6e12 : nil }, (config["max_msgs_per_subject"] as? NSNumber)?.intValue)
    }
}

/// Dépôt d'un dossier : racine, remote normalisé, branche, worktrees liés. Lu sans prendre de verrou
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

    /// Le dossier, ou s'il a disparu (worktree supprimé depuis), le plus proche parent qui existe encore, sans
    /// remonter jusqu'au dossier personnel ni à la racine : un dépôt de fichiers de configuration posé dans `~`
    /// ne doit pas ramasser une session dont le dossier a disparu.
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

    /// nil hors d'un dépôt, ou pour un dépôt sans remote (un dépôt purement local ne se partage pas).
    ///
    /// Trois dispositions : un dossier d'un dépôt ordinaire (racine par `--show-toplevel`, qui remonte des
    /// sous-dossiers) ; un worktree lié ; et le dossier qui contient un dépôt nu et ses worktrees (`.git` qui pointe
    /// vers `.bare`, `core.bare = true`). Dans ce dernier cas le dossier n'est pas un arbre de travail et
    /// `--show-toplevel` échoue (« this operation must be run in a work tree ») : la racine est ce dossier, et les
    /// fichiers se rapportent au worktree qui les contient.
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
        // La branche du dépôt nu (son HEAD) ne dit pas sur quoi la session travaille : celle du worktree des fichiers
        // modifiés la remplace (`TeamCards.build`).
        return TeamRepoInfo(root: bareRoot(gitDir: git(dir, ["rev-parse", "--absolute-git-dir"])) ?? dir, remote: r, branch: nil,
                            worktrees: worktrees)
    }

    /// Racine d'un dépôt nu : le dossier qui le contient s'il porte le `.git` qui y renvoie (`app/.git` → `app/.bare`),
    /// sinon le dépôt nu lui-même.
    static func bareRoot(gitDir: String?) -> String? {
        guard let g = gitDir else { return nil }
        let parent = (g as NSString).deletingLastPathComponent
        return FileManager.default.fileExists(atPath: (parent as NSString).appendingPathComponent(".git")) ? parent : g
    }
}
