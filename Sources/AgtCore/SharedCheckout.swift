import Foundation
import GRDB

/// Live sessions that recently edited files in the same git checkout, while at least one of them still has
/// uncommitted edits there. A commit from the other (`git add -A`, `git commit -a`, `git stash`, a checkout)
/// can take those edits into the wrong commit or throw them away.
///
/// Edits come from the index (`files_touched`, Edit and Write tool calls): a file changed through Bash is not seen.
public struct SharedCheckout: Codable, Sendable, Equatable, Identifiable {
    public struct Member: Codable, Sendable, Equatable {
        public var session: String
        public var lastEditAt: Int64
        /// Files this session edited that are still uncommitted, relative to the root (the first `maxListed`).
        public var pending: [String]
        public var pendingCount: Int
        public init(session: String, lastEditAt: Int64, pending: [String], pendingCount: Int) {
            self.session = session; self.lastEditAt = lastEditAt; self.pending = pending; self.pendingCount = pendingCount
        }
    }

    public var root: String
    public var branch: String?
    /// Most recent editor first.
    public var members: [Member]
    public var id: String { root }
    /// Same checkout and same sessions: the notification is not repeated while this stays true.
    public var key: String { root + "|" + members.map(\.session).sorted().joined(separator: ",") }

    public init(root: String, branch: String?, members: [Member]) { self.root = root; self.branch = branch; self.members = members }

    public func member(_ session: String) -> Member? { members.first { $0.session == session } }
    public func others(than session: String) -> [Member] { members.filter { $0.session != session } }

    /// Notification setting (Settings › Notifications), on by default.
    public static let notifyKey = "notify.shared_checkout"

    /// Edits older than this no longer count: two sessions that took turns in a checkout hours apart are not a risk.
    public static let window: Int64 = 2 * 3600 * 1000
    static let maxListed = 20

    // MARK: Checkout root

    /// Root of the checkout containing `path`: the nearest folder holding `.git`, a folder for a clone or a file
    /// for a linked worktree. Reads the file system only, no git process.
    public static func root(of path: String, cache: inout [String: String?]) -> String? {
        var dir = (path as NSString).deletingLastPathComponent
        var visited: [String] = []
        while !dir.isEmpty, dir != "/" {
            if let known = cache[dir] {
                for v in visited { cache[v] = known }
                return known
            }
            visited.append(dir)
            if FileManager.default.fileExists(atPath: (dir as NSString).appendingPathComponent(".git")) {
                for v in visited { cache[v] = dir }
                return dir
            }
            dir = (dir as NSString).deletingLastPathComponent
        }
        for v in visited { cache[v] = .some(nil) }
        return nil
    }

    // MARK: Edits

    public struct Edit: Sendable, Equatable {
        public var session: String
        public var path: String
        public var at: Int64
        public init(session: String, path: String, at: Int64) { self.session = session; self.path = path; self.at = at }
    }

    /// Files the given sessions edited or wrote since `since`.
    public static func edits(_ db: Database, sessions: [String], since: Int64) throws -> [Edit] {
        guard !sessions.isEmpty else { return [] }
        let marks = sessions.map { _ in "?" }.joined(separator: ",")
        return try Row.fetchAll(db, sql: """
            SELECT session_id, path, max(last_at) AS at FROM files_touched
            WHERE op IN ('edit','write') AND last_at >= ? AND session_id IN (\(marks))
            GROUP BY session_id, path
            """, arguments: StatementArguments([since] + sessions)).map { Edit(session: $0["session_id"], path: $0["path"], at: $0["at"]) }
    }

    /// Checkouts edited by at least two sessions: root → session → (last edit, absolute paths).
    public static func overlaps(_ edits: [Edit], rootOf: (String) -> String?) -> [String: [String: (at: Int64, paths: [String])]] {
        var by: [String: [String: (at: Int64, paths: [String])]] = [:]
        for e in edits {
            guard let root = rootOf(e.path) else { continue }
            var cur = by[root, default: [:]][e.session] ?? (0, [])
            cur.at = max(cur.at, e.at)
            cur.paths.append(e.path)
            by[root, default: [:]][e.session] = cur
        }
        return by.filter { $0.value.count >= 2 }
    }

    /// The shared checkout as reported, or nil when nothing is at stake: no session has an uncommitted edit left there.
    /// `dirty`: uncommitted paths relative to the root; nil when git could not say, then every edit counts as pending.
    public static func build(root: String, branch: String?, sessions: [String: (at: Int64, paths: [String])],
                             dirty: Set<String>?) -> SharedCheckout? {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        var members: [Member] = []
        for (sid, v) in sessions {
            let rel = Set(v.paths.compactMap { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil })
            let pending = (dirty.map { rel.intersection($0) } ?? rel).sorted()
            members.append(Member(session: sid, lastEditAt: v.at, pending: Array(pending.prefix(maxListed)), pendingCount: pending.count))
        }
        guard members.count >= 2, members.contains(where: { $0.pendingCount > 0 }) else { return nil }
        members.sort { ($0.lastEditAt, $0.session) > ($1.lastEditAt, $1.session) }
        return SharedCheckout(root: root, branch: branch, members: members)
    }

    // MARK: git status

    /// Branch and uncommitted paths of the checkout (`git status --porcelain -z -b`), relative to its root; nil if git fails.
    public static func status(of root: String) -> (branch: String?, dirty: Set<String>)? {
        let r = Git.run(["status", "--porcelain=v1", "-z", "-b", "--untracked-files=all"], in: root, timeout: 10)
        guard r.status == 0 else { return nil }
        return parseStatus(r.out)
    }

    /// `## main...origin/main [ahead 1]\0 M a.swift\0R  new.swift\0old.swift\0?? b.swift\0`.
    static func parseStatus(_ out: String) -> (branch: String?, dirty: Set<String>) {
        var branch: String?
        var dirty: Set<String> = []
        var parts = out.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)[...]
        while let e = parts.popFirst() {
            if e.hasPrefix("## ") {
                var head = String(e.dropFirst(3))
                if head.hasPrefix("No commits yet on ") { head = String(head.dropFirst("No commits yet on ".count)) }
                let name = head.components(separatedBy: "...")[0].components(separatedBy: " ")[0]
                // "HEAD (no branch)": detached, no branch to show.
                if !name.isEmpty, name != "HEAD" { branch = name }
                continue
            }
            guard e.count > 3 else { continue }
            let code = e.prefix(2)
            dirty.insert(String(e.dropFirst(3)))
            // A rename or copy is followed by its old path.
            if code.contains("R") || code.contains("C") { _ = parts.popFirst() }
        }
        return (branch, dirty)
    }
}
