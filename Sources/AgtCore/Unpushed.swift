import Foundation
import GRDB

/// Work that sessions left on this Mac only: recent local branches with commits that no remote branch holds, and
/// files edited by closed sessions that are still uncommitted.
///
/// The remote's branches are read with `git ls-remote` (one call per repository), because the local tracking refs
/// can miss a pushed branch (fetch refspec limited to `main`, branch pushed from another clone). A branch without a
/// remote counterpart whose changes are already in the default branch (merged with squash, then deleted) is not listed.
public enum Unpushed {
    public struct Branch: Codable, Sendable, Equatable {
        public enum State: String, Codable, Sendable {
            /// No branch of that name on the remote, and its changes are not in the default branch.
            case neverPushed = "never_pushed"
            /// The remote branch is behind: `commits` are only here.
            case ahead
            /// The remote branch moved and is not fetched here: `commits` are not on any branch fetched so far, some of
            /// them may be on the remote one.
            case diverged
        }
        public var name: String
        public var state: State
        public var commits: Int
        public var subject: String
        public var lastAt: Int64
        /// Sessions that recorded this branch.
        public var sessions: [String]
    }

    public struct Uncommitted: Codable, Sendable, Equatable {
        public var root: String
        public var branch: String?
        /// Relative to `root`, the first `maxListed`.
        public var files: [String]
        public var count: Int
        public var sessions: [String]
    }

    public struct Repo: Codable, Sendable, Equatable, Identifiable {
        public var name: String
        /// Main working tree (the folder holding the shared `.git`).
        public var root: String
        public var remote: String?
        /// The remote answered `ls-remote`; otherwise the local tracking refs were used.
        public var remoteChecked: Bool
        public var branches: [Branch]
        public var uncommitted: [Uncommitted]
        public var id: String { root }
    }

    public struct Report: Codable, Sendable, Equatable {
        public var repos: [Repo]
        public var scannedAt: Int64
        public var days: Int
        public var commits: Int { repos.reduce(0) { $0 + $1.branches.reduce(0) { $0 + $1.commits } } }
        public var files: Int { repos.reduce(0) { $0 + $1.uncommitted.reduce(0) { $0 + $1.count } } }
        public init(repos: [Repo], scannedAt: Int64, days: Int) { self.repos = repos; self.scannedAt = scannedAt; self.days = days }
    }

    /// Branches and edits older than this are left out.
    public static let days = 14
    static let maxListed = 20
    /// Throwaway folders: a session's scratch repository is not work to push.
    static let ignoredPrefixes = ["/tmp/", "/private/tmp/", "/private/var/folders/", "/var/folders/"]

    // MARK: Inputs from the index

    public struct Activity: Sendable {
        /// Folders sessions ran in, and the branch each one recorded.
        public var cwds: [(session: String, cwd: String, branch: String?)]
        /// Files sessions edited or wrote, with the time of the last edit.
        public var edits: [(session: String, path: String)]
    }

    public static func activity(_ db: Database, since: Int64) throws -> Activity {
        let cwds = try Row.fetchAll(db, sql: """
            SELECT id, cwd, git_branch FROM sessions WHERE cwd IS NOT NULL AND deleted_at IS NULL AND last_message_at >= ?
            """, arguments: [since]).map { (session: $0["id"] as String, cwd: $0["cwd"] as String, branch: $0["git_branch"] as String?) }
        let edits = try Row.fetchAll(db, sql: """
            SELECT DISTINCT session_id, path FROM files_touched WHERE op IN ('edit','write') AND last_at >= ?
            """, arguments: [since]).map { (session: $0["session_id"] as String, path: $0["path"] as String) }
        return Activity(cwds: cwds, edits: edits)
    }

    // MARK: Scan

    /// `live`: sessions running now; their edits are work in progress, not left behind.
    public static func scan(_ a: Activity, live: Set<String>, now: Int64 = nowMs()) -> Report {
        var cache: [String: String?] = [:]
        func root(_ dir: String) -> String? {
            guard !ignoredPrefixes.contains(where: { dir.hasPrefix($0) }) else { return nil }
            return checkoutRoot(dir, cache: &cache)
        }
        // Working trees, and who touched them.
        var trees: [String: (branches: [String: Set<String>], edits: [String: Set<String>])] = [:]
        for c in a.cwds {
            guard let r = root(c.cwd) else { continue }
            if let b = c.branch, !b.isEmpty, b != "HEAD" { trees[r, default: ([:], [:])].branches[b, default: []].insert(c.session) }
            else if trees[r] == nil { trees[r] = ([:], [:]) }
        }
        for e in a.edits {
            guard let r = root((e.path as NSString).deletingLastPathComponent) else { continue }
            trees[r, default: ([:], [:])].edits[e.path, default: []].insert(e.session)
        }
        // Repositories: working trees grouped by their shared git folder.
        var repos: [String: [String]] = [:]
        for r in trees.keys {
            guard let common = Git.value(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: r) else { continue }
            repos[common, default: []].append(r)
        }
        // One repository per thread: `ls-remote` waits on the network.
        let found = Collected()
        let list = Array(repos), seen = trees
        DispatchQueue.concurrentPerform(iterations: list.count) { i in
            let (common, roots) = list[i]
            var sessionsByBranch: [String: Set<String>] = [:]
            for r in roots { for (b, s) in seen[r]?.branches ?? [:] { sessionsByBranch[b, default: []].formUnion(s) } }
            let repo = scanRepo(common: common, roots: roots.sorted(), sessionsByBranch: sessionsByBranch,
                                edits: roots.map { ($0, seen[$0]?.edits ?? [:]) }, live: live, since: now - Int64(days) * 86_400_000)
            if let repo, !repo.branches.isEmpty || !repo.uncommitted.isEmpty { found.add(repo) }
        }
        var out = found.repos
        out.sort { ($0.branches.map(\.lastAt).max() ?? 0, $0.name) > ($1.branches.map(\.lastAt).max() ?? 0, $1.name) }
        return Report(repos: out, scannedAt: now, days: days)
    }

    final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [Repo] = []
        func add(_ r: Repo) { lock.withLock { list.append(r) } }
        var repos: [Repo] { lock.withLock { list } }
    }

    static func scanRepo(common: String, roots: [String], sessionsByBranch: [String: Set<String>],
                         edits: [(String, [String: Set<String>])], live: Set<String>, since: Int64) -> Repo? {
        // `repo/.git`, or a bare layout with linked worktrees (`repo/.bare`): the repository is the folder holding it.
        let last = (common as NSString).lastPathComponent
        let main = last == ".git" || last.hasPrefix(".") ? (common as NSString).deletingLastPathComponent : common
        let anyRoot = roots.first { FileManager.default.fileExists(atPath: $0) } ?? main
        let remotes = (Git.value(["remote"], in: anyRoot) ?? "").split(separator: "\n").map(String.init)
        let remote = remotes.contains("origin") ? "origin" : remotes.first
        var heads: [String: String] = [:]
        var checked = false
        if let remote {
            let r = Git.run(["ls-remote", "--heads", remote], in: anyRoot, timeout: 15)
            if r.status == 0 { heads = parseHeads(r.out); checked = true }
            else { heads = localHeads(remote, in: anyRoot) }
        }
        let tips = Set(heads.values)
        var branches: [Branch] = []
        for line in (Git.value(["for-each-ref", "--format=%(refname:short)%09%(objectname)%09%(committerdate:unix)%09%(subject)", "refs/heads"],
                               in: anyRoot) ?? "").split(separator: "\n") {
            let f = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard f.count == 4, let at = Int64(f[2]).map({ $0 * 1000 }), at >= since else { continue }
            let (name, tip) = (f[0], f[1])
            // Every commit is on a branch last fetched from a remote (a local `main` behind its remote, for one), or the
            // tip is on the remote under any name.
            let localOnly = Int(Git.value(["rev-list", "--count", tip, "--not", "--remotes"], in: anyRoot) ?? "") ?? 0
            guard localOnly > 0, !tips.contains(tip) else { continue }
            let sessions = (sessionsByBranch[name] ?? []).sorted()
            if let r = heads[name] {
                // The remote branch moved and was not fetched here: its commits cannot be compared.
                if Git.run(["cat-file", "-e", "\(r)^{commit}"], in: anyRoot).status != 0 {
                    branches.append(Branch(name: name, state: .diverged, commits: localOnly, subject: f[3], lastAt: at, sessions: sessions))
                    continue
                }
                if Git.run(["merge-base", "--is-ancestor", tip, r], in: anyRoot).status == 0 { continue }
                let n = Int(Git.value(["rev-list", "--count", "\(r)..\(tip)"], in: anyRoot) ?? "") ?? 0
                if n > 0 { branches.append(Branch(name: name, state: .ahead, commits: n, subject: f[3], lastAt: at, sessions: sessions)) }
                continue
            }
            guard !mergedWithSquash(tip, at: at, remote: remote, in: anyRoot) else { continue }
            branches.append(Branch(name: name, state: .neverPushed, commits: localOnly, subject: f[3], lastAt: at, sessions: sessions))
        }
        branches.sort { $0.lastAt > $1.lastAt }

        var uncommitted: [Uncommitted] = []
        for (root, byPath) in edits where FileManager.default.fileExists(atPath: root) {
            // Edits of a running session are work in progress.
            let left = byPath.filter { $0.value.isDisjoint(with: live) }
            guard !left.isEmpty else { continue }
            let r = Git.run(["status", "--porcelain=v1", "-z", "-b", "--untracked-files=all"], in: root, timeout: 10)
            guard r.status == 0 else { continue }
            let st = parseStatus(r.out)
            let prefix = root.hasSuffix("/") ? root : root + "/"
            var files: [String] = [], sessions: Set<String> = []
            for (path, s) in left where path.hasPrefix(prefix) {
                let rel = String(path.dropFirst(prefix.count))
                if st.dirty.contains(rel) { files.append(rel); sessions.formUnion(s) }
            }
            guard !files.isEmpty else { continue }
            files.sort()
            uncommitted.append(Uncommitted(root: root, branch: st.branch, files: Array(files.prefix(maxListed)), count: files.count,
                                           sessions: sessions.sorted()))
        }
        uncommitted.sort { $0.root < $1.root }
        return Repo(name: (main as NSString).lastPathComponent, root: main, remote: remote, remoteChecked: checked,
                    branches: branches, uncommitted: uncommitted)
    }

    // MARK: Merged with squash

    /// The branch's whole change, as one patch, matches a commit of the remote's default branch made after the
    /// branch's last commit (`git patch-id`): it was merged with squash.
    static func mergedWithSquash(_ tip: String, at: Int64, remote: String?, in dir: String) -> Bool {
        guard let remote, let base = defaultBranch(remote, in: dir), let mb = Git.value(["merge-base", tip, base], in: dir) else { return false }
        guard let diff = gitData(["diff", mb, tip], in: dir), !diff.isEmpty, diff.count < 20 << 20,
              let mine = gitData(["patch-id", "--stable"], in: dir, input: diff).flatMap({ String(decoding: $0, as: UTF8.self).split(separator: " ").first })
        else { return false }
        // Only the files the branch changed: a squash commit touches nothing else, and the default branch can carry large
        // data commits (67 MB of diff over a few days in one repository).
        let paths = (Git.value(["diff", "--name-only", mb, tip], in: dir) ?? "").split(separator: "\n").map(String.init)
        var args = ["log", "-p", "--no-merges", "--format=commit %H", "--since=\(at / 1000 - 86_400)", "\(mb)..\(base)"]
        if !paths.isEmpty, paths.count <= 500 { args += ["--"] + paths }
        guard let log = gitData(args, in: dir), !log.isEmpty, log.count < 50 << 20,
              let ids = gitData(["patch-id", "--stable"], in: dir, input: log) else { return false }
        return String(decoding: ids, as: UTF8.self).split(separator: "\n").contains { $0.hasPrefix(mine + " ") }
    }

    /// `origin/HEAD`, otherwise `origin/main` or `origin/master` when present.
    static func defaultBranch(_ remote: String, in dir: String) -> String? {
        if let h = Git.value(["symbolic-ref", "--quiet", "--short", "refs/remotes/\(remote)/HEAD"], in: dir) { return h }
        return ["main", "master"].map { "\(remote)/\($0)" }.first { Git.run(["rev-parse", "--verify", "--quiet", "refs/remotes/\($0)"], in: dir).status == 0 }
    }

    // MARK: Parsing

    /// `<sha>\trefs/heads/<name>` lines.
    static func parseHeads(_ out: String) -> [String: String] {
        var h: [String: String] = [:]
        for line in out.split(separator: "\n") {
            let f = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard f.count == 2, f[1].hasPrefix("refs/heads/"), f[0].count >= 40 else { continue }
            h[String(f[1].dropFirst("refs/heads/".count))] = f[0]
        }
        return h
    }

    static func localHeads(_ remote: String, in dir: String) -> [String: String] {
        var h: [String: String] = [:]
        let prefix = remote + "/"
        for line in (Git.value(["for-each-ref", "--format=%(refname:short)%09%(objectname)", "refs/remotes/\(remote)"], in: dir) ?? "").split(separator: "\n") {
            let f = line.split(separator: "\t").map(String.init)
            guard f.count == 2, f[0].hasPrefix(prefix), !f[0].hasSuffix("/HEAD") else { continue }
            h[String(f[0].dropFirst(prefix.count))] = f[1]
        }
        return h
    }

    /// `git status --porcelain=v1 -z -b`: branch and uncommitted paths, relative to the root.
    static func parseStatus(_ out: String) -> (branch: String?, dirty: Set<String>) {
        var branch: String?
        var dirty: Set<String> = []
        var parts = out.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)[...]
        while let e = parts.popFirst() {
            if e.hasPrefix("## ") {
                var head = String(e.dropFirst(3))
                if head.hasPrefix("No commits yet on ") { head = String(head.dropFirst("No commits yet on ".count)) }
                let name = head.components(separatedBy: "...")[0].components(separatedBy: " ")[0]
                if !name.isEmpty, name != "HEAD" { branch = name }
                continue
            }
            guard e.count > 3 else { continue }
            let code = e.prefix(2)
            dirty.insert(String(e.dropFirst(3)))
            if code.contains("R") || code.contains("C") { _ = parts.popFirst() }
        }
        return (branch, dirty)
    }

    /// Nearest folder at or above `dir` holding `.git` (a folder, or a file for a linked worktree).
    static func checkoutRoot(_ dir: String, cache: inout [String: String?]) -> String? {
        var cur = dir
        var visited: [String] = []
        while !cur.isEmpty, cur != "/" {
            if let known = cache[cur] {
                for v in visited { cache[v] = known }
                return known
            }
            visited.append(cur)
            if FileManager.default.fileExists(atPath: (cur as NSString).appendingPathComponent(".git")) {
                for v in visited { cache[v] = cur }
                return cur
            }
            cur = (cur as NSString).deletingLastPathComponent
        }
        for v in visited { cache[v] = .some(nil) }
        return nil
    }

    /// Runs git and returns its raw standard output (`input` on its standard input); nil when git fails.
    static func gitData(_ args: [String], in dir: String, input: Data? = nil, timeout: TimeInterval = 30) -> Data? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Git.path)
        p.arguments = ["-C", dir] + args
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = "C"
        p.environment = env
        let out = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = input == nil ? FileHandle.nullDevice : inp
        do { try p.run() } catch { return nil }
        if let input {
            DispatchQueue.global().async {
                try? inp.fileHandleForWriting.write(contentsOf: input)
                try? inp.fileHandleForWriting.close()
            }
        }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        return p.terminationStatus == 0 ? data : nil
    }
}
