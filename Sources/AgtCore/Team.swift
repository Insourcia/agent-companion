import CryptoKit
import Foundation
import GRDB

/// Team, step 1 "observe": one card
/// per live session of the tracked repositories goes into a key-value bucket on the team bus; each Mac matches
/// colleagues' cards against its own sessions and records the matches, without displaying anything.
///
/// The card carries only what the team agreed to share: repository (normalized remote URL), branch, title,
/// two-sentence summary, tags, modified files (relative to the repository), ticket, status. Never any transcript:
/// no prompt, no tool output. Texts go through `Outbound.clean` (private and system blocks removed, secrets masked).
public struct TeamSettings: Codable, Sendable, Equatable {
    /// Disabled by default: nothing goes out until this setting is on.
    public var enabled = false
    /// Name shown to colleagues.
    public var name = ""
    /// Repository rules added on this Mac (`TeamRules`: repository URL or namespace), on top of those of
    /// the space (`TeamSpace.repos`). Before spaces, this was the only list; it remains valid as is.
    public var repos: [String] = []
    /// Bus that carries the bucket (`equipe`, `local`…). Empty: the first enabled team bus.
    public var bus: String?
    /// "Discreet" sessions: their card is not published and they are not matched.
    public var discreet: [String] = []

    public init() {}

    public static let enabledKey = "team.enabled", nameKey = "team.name", reposKey = "team.repos"
    public static let busKey = "team.bus", discreetKey = "team.discreet"

    /// Reads the `team.*` settings (JSON values of the `settings` table, like the other settings).
    public static func load(_ db: Database) throws -> TeamSettings {
        var s = TeamSettings()
        func value<T: Decodable>(_ key: String, _ t: T.Type) throws -> T? {
            guard let raw = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [key]) else { return nil }
            return try? JSONDecoder().decode(T.self, from: Data(raw.utf8))
        }
        s.enabled = try value(enabledKey, Bool.self) ?? false
        s.name = try value(nameKey, String.self) ?? ""
        s.repos = (try value(reposKey, [String].self) ?? []).compactMap(TeamRepo.normalize)
        s.bus = try value(busKey, String.self).flatMap { $0.isEmpty ? nil : $0 }
        s.discreet = try value(discreetKey, [String].self) ?? []
        return s
    }
}

/// Progress of a task list on a team card: counters and the task in progress, not the list.
public struct TeamTasks: Codable, Sendable, Equatable {
    public var done: Int
    public var total: Int
    public var current: String?
    public init(done: Int, total: Int, current: String?) { self.done = done; self.total = total; self.current = current }
}

/// Card of a session, as written to the bucket under the key `<person>.<session>`.
public struct TeamCard: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public var v: Int
    /// Identity on the bus (`BUS_ID`), as a bucket key: it is also what recognizes one's own cards.
    public var person: String
    /// Display name (`team.name` setting).
    public var name: String
    public var session: String
    /// Normalized remote URL (`gitlab.com/acme/app`).
    public var repo: String
    public var branch: String?
    public var title: String?
    public var summary: String?
    public var tags: [String]
    /// Files modified or written, relative to the repository, most recent first.
    public var files: [String]
    /// `cu:<id>` (ClickUp), `mr:<n>`, `issue:<n>` (GitLab, specific to the repository).
    public var tickets: [String]
    /// `vivante`, `inactive`, `endormie`, `arretee`.
    public var state: String
    /// Last activity, rounded to five minutes: the current state, not a timesheet.
    public var lastActivity: Int64?
    public var updatedAt: Int64
    /// Progress of the native task list ("3/7 done, in progress: X"). Optional field: a card from an
    /// app version that does not know it still decodes, and vice versa.
    public var tasks: TeamTasks?

    public init(v: Int = TeamCard.currentVersion, person: String, name: String, session: String, repo: String, branch: String?,
                title: String?, summary: String?, tags: [String], files: [String], tickets: [String], state: String,
                lastActivity: Int64?, updatedAt: Int64, tasks: TeamTasks? = nil) {
        self.v = v; self.person = person; self.name = name; self.session = session; self.repo = repo; self.branch = branch
        self.title = title; self.summary = summary; self.tags = tags; self.files = files; self.tickets = tickets
        self.state = state; self.lastActivity = lastActivity; self.updatedAt = updatedAt; self.tasks = tasks
    }

    public var key: String { Self.key(person: person, session: session) }

    /// Bucket key: `<person>.<session>`, reduced to the characters JetStream KV accepts.
    public static func key(person: String, session: String) -> String {
        "\(keyPart(person)).\(keyPart(session))"
    }

    /// Accents removed (`Élodie` → `elodie`), and never a leading `_`: that prefix is reserved for the space's
    /// keys (`TeamKeys`), a card whose key started with `_` would be ignored by everyone.
    public static func keyPart(_ s: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789_-")
        let folded = s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX")).lowercased()
        let out = String(folded.map { allowed.contains($0) ? $0 : "_" })
        if out.isEmpty { return "m" }
        return out.hasPrefix("_") ? "m" + out : out
    }

    /// Fingerprint of what warrants a new publication: the update date and the last activity
    /// are left out, otherwise an active session would republish every minute for nothing.
    public var contentHash: String {
        var c = self
        c.updatedAt = 0
        c.lastActivity = nil
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        let data = (try? e.encode(c)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }

    /// Card read from the bucket; nil if it is not in a known format (future version, foreign value).
    public static func decode(_ text: String) -> TeamCard? {
        guard let c = try? JSONDecoder().decode(TeamCard.self, from: Data(text.utf8)), c.v == currentVersion, !c.session.isEmpty else { return nil }
        return c
    }
}

/// Repository of a session: local root (to make paths relative), normalized remote, current branch,
/// and the repository's linked worktrees (a session started in one folder often modifies files of another worktree).
public struct TeamRepoInfo: Sendable, Equatable {
    public var root: String
    public var remote: String
    public var branch: String?
    public var worktrees: [TeamWorktree]
    public init(root: String, remote: String, branch: String?, worktrees: [TeamWorktree] = []) {
        self.root = root; self.remote = remote; self.branch = branch; self.worktrees = worktrees
    }

    /// Linked worktree that contains this file (the deepest one), or nil.
    public func worktree(of path: String) -> TeamWorktree? {
        worktrees.filter { path.hasPrefix(Self.slash($0.path)) }.max { $0.path.count < $1.path.count }
    }

    /// Path relative to the file's worktree if it has one, otherwise to the root; nil outside the repository.
    public func relative(_ path: String) -> String? {
        if let w = worktree(of: path), w.path != root, let rel = TeamRepo.relative(path, root: w.path) { return rel }
        return TeamRepo.relative(path, root: root)
    }

    static func slash(_ p: String) -> String { p.hasSuffix("/") ? p : p + "/" }
}

/// Worktree of a repository (`worktree list --porcelain`): its folder and its branch (nil if detached).
public struct TeamWorktree: Sendable, Equatable {
    public var path: String
    public var branch: String?
    public init(path: String, branch: String?) { self.path = path; self.branch = branch }

    /// Reads the output of `worktree list --porcelain`. The entry for the bare repository itself (`bare`) is not a worktree.
    public static func parse(_ porcelain: String) -> [TeamWorktree] {
        var out: [TeamWorktree] = []
        for block in porcelain.components(separatedBy: "\n\n") {
            var path: String?, branch: String?, bare = false
            for line in block.split(separator: "\n") {
                if line.hasPrefix("worktree ") {
                    path = String(line.dropFirst(9))
                } else if line.hasPrefix("branch ") {
                    let ref = String(line.dropFirst(7))
                    branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst(11)) : ref
                } else if line == "bare" {
                    bare = true
                }
            }
            if let path, !bare { out.append(TeamWorktree(path: path, branch: branch)) }
        }
        return out
    }
}

public enum TeamRepo {
    /// Remote URL reduced to `host/path`, without scheme, credentials, port, `.git` or case on the host:
    /// `git@gitlab.com:acme/app.git` and `https://jeton@gitlab.com/acme/app` both give `gitlab.com/acme/app`.
    public static func normalize(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        var host = "", path = ""
        if let r = s.range(of: "://") {
            s = String(s[r.upperBound...])
            let slash = s.firstIndex(of: "/") ?? s.endIndex
            host = String(s[..<slash])
            path = String(s[slash...])
        } else if let colon = s.firstIndex(of: ":"), !s[..<colon].contains("/") {
            // scp form: `git@host:path`.
            host = String(s[..<colon])
            path = String(s[s.index(after: colon)...])
        } else {
            // Already normalized (`host/path`), or a local path: kept as is if it has a host.
            let parts = s.split(separator: "/", maxSplits: 1)
            guard parts.count == 2, parts[0].contains(".") else { return nil }
            host = String(parts[0]); path = "/" + parts[1]
        }
        if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
        if let colon = host.firstIndex(of: ":") { host = String(host[..<colon]) }
        host = host.lowercased()
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix(".git") { path.removeLast(4) }
        while path.hasPrefix("/") { path.removeFirst() }
        guard !host.isEmpty, !path.isEmpty else { return nil }
        return "\(host)/\(path)"
    }

    /// Path relative to the repository, or nil outside it (a file outside the repository never leaves the Mac).
    /// A file in a Claude Code worktree (`.claude/worktrees/<name>/…`) is mapped back to its path in the repository.
    public static func relative(_ path: String, root: String) -> String? {
        let r = root.hasSuffix("/") ? String(root.dropLast()) : root
        guard !r.isEmpty, path.hasPrefix(r + "/") else { return nil }
        var rel = String(path.dropFirst(r.count + 1))
        if let m = rel.range(of: #"^\.claude/worktrees/[^/]+/"#, options: .regularExpression) { rel.removeSubrange(m) }
        return rel.isEmpty ? nil : rel
    }
}

public enum TeamTickets {
    nonisolated(unsafe) private static let patterns: [(NSRegularExpression, String)] = [
        (try! NSRegularExpression(pattern: #"app\.clickup\.com/t/(?:\d+/)?([a-z0-9]{6,})"#, options: [.caseInsensitive]), "cu"),
        (try! NSRegularExpression(pattern: #"\bCU-([a-z0-9]{6,})\b"#, options: [.caseInsensitive]), "cu"),
        (try! NSRegularExpression(pattern: #"/-/merge_requests/(\d+)"#), "mr"),
        (try! NSRegularExpression(pattern: #"/-/issues/(\d+)"#), "issue"),
    ]
    /// Branch created from a GitLab issue: `123-title` or `feat/123-title`.
    nonisolated(unsafe) private static let issueBranch = try! NSRegularExpression(pattern: #"(?:^|/)(\d{1,6})-[a-z]"#, options: [.caseInsensitive])

    /// Tickets found in the branch and the first prompt. The prompt is read only for this: it is not sent.
    public static func extract(branch: String?, prompt: String?) -> [String] {
        var out: [String] = []
        func add(_ t: String) { if !out.contains(t) { out.append(t) } }
        for text in [branch, prompt].compactMap({ $0 }) {
            let ns = text as NSString
            for (re, kind) in patterns {
                for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                    add("\(kind):\(ns.substring(with: m.range(at: 1)).lowercased())")
                }
            }
        }
        if let b = branch {
            let ns = b as NSString
            if let m = issueBranch.firstMatch(in: b, range: NSRange(location: 0, length: ns.length)) { add("issue:\(ns.substring(with: m.range(at: 1)))") }
        }
        return Array(out.prefix(5))
    }
}

/// What is needed from a session to build its card, taken from the database.
public struct TeamCardInput: Sendable, Equatable {
    public var session: String
    public var title: String?
    public var titleOrigin: TextOrigin
    public var state: SessionState
    public var lastMessageAt: Int64?
    public var sleptAt: Int64?
    public var deleted: Bool
    /// Put aside by the user: no longer worth a card.
    public var archived = false
    public var gitBranch: String?
    public var firstPrompt: String?
    public var summary: String?
    public var tags: String?
    /// Files modified or written (absolute paths), most recent first.
    public var files: [String]
    /// Native task list of the session.
    public var tasks: TaskListSummary? = nil
    /// Folder of the live process first, otherwise the session's, otherwise the project's.
    public var cwd: String?
    /// The session's other known folders, tried if `cwd` is not in a repository.
    public var fallbackCwds: [String]

    public init(session: String, title: String?, titleOrigin: TextOrigin, state: SessionState, lastMessageAt: Int64?, sleptAt: Int64?,
                deleted: Bool = false, gitBranch: String?, firstPrompt: String?, summary: String?, tags: String?, files: [String], cwd: String?,
                fallbackCwds: [String] = []) {
        self.session = session; self.title = title; self.titleOrigin = titleOrigin; self.state = state; self.lastMessageAt = lastMessageAt
        self.sleptAt = sleptAt; self.deleted = deleted; self.gitBranch = gitBranch; self.firstPrompt = firstPrompt; self.summary = summary
        self.tags = tags; self.files = files; self.cwd = cwd; self.fallbackCwds = fallbackCwds
    }

    /// Folders to try to find the repository, in order, without duplicates.
    public var cwds: [String] {
        var out: [String] = []
        for c in [cwd].compactMap({ $0 }) + fallbackCwds where !c.isEmpty && !out.contains(c) { out.append(c) }
        return out
    }
}

public enum TeamCards {
    /// A stopped or sleeping session keeps its card as long as its last activity (or falling asleep)
    /// is less than 12 h old: that is the "recently". Beyond that, the card is removed from the bucket.
    public static let recentMs: Int64 = 12 * 3_600_000
    /// Bucket TTL: a card nobody refreshes any more (daemon stopped, Mac off) disappears on its own.
    public static let bucketTTLHours = 72
    /// Republication of an unchanged card, so it stays well clear of the TTL and the status stays accurate.
    public static let refreshMs: Int64 = 6 * 3_600_000
    /// At most one publication per minute per session.
    public static let minIntervalMs: Int64 = 60_000
    /// A colleague's card is ignored if it has not been republished for 12 h (their daemon is no longer running).
    public static let staleMs: Int64 = 12 * 3_600_000
    static let maxFiles = 40, maxTags = 6, maxSummary = 320, maxTitle = 160

    /// Should this session's card be in the bucket?
    public static func eligible(_ i: TeamCardInput, now: Int64) -> Bool {
        if i.deleted || i.archived || i.state == .readOnly { return false }
        if i.state.isLive { return true }
        let last = max(i.lastMessageAt ?? 0, i.sleptAt ?? 0)
        return last >= now - recentMs
    }

    /// The first two sentences, cut at `maxSummary` characters.
    public static func twoSentences(_ text: String) -> String {
        let t = oneLine(text, max: 2_000)
        var out = "", count = 0
        var i = t.startIndex
        while i < t.endIndex {
            let c = t[i]
            out.append(c)
            let next = t.index(after: i)
            if ".!?".contains(c), next == t.endIndex || t[next] == " " {
                count += 1
                if count == 2 { break }
            }
            i = next
        }
        out = out.trimmingCharacters(in: .whitespaces)
        if out.count > maxSummary { out = String(out.prefix(maxSummary - 1)) + "…" }
        return out
    }

    /// Builds the card. The title derived from the first prompt is not used (it is transcript), only a title
    /// given by the user, by Claude Code or by the app.
    public static func build(_ i: TeamCardInput, repo: TeamRepoInfo, person: String, name: String, now: Int64,
                             home: String = NSHomeDirectory()) -> TeamCard {
        func clean(_ s: String?, max: Int) -> String? {
            guard let s else { return nil }
            let r = oneLine(Outbound.clean(s, home: home), max: max)
            return r.isEmpty ? nil : r
        }
        let title = [.user, .claude, .generated].contains(i.titleOrigin) ? clean(i.title, max: maxTitle) : nil
        let summary = i.summary.map { twoSentences(Outbound.clean($0, home: home)) }.flatMap { $0.isEmpty ? nil : $0 }
        let tags = (i.tags ?? "").split(separator: ",").map { Outbound.clean($0.trimmingCharacters(in: .whitespaces).lowercased(), home: home) }
            .filter { !$0.isEmpty }
        var files: [String] = []
        for f in i.files {
            guard let rel = repo.relative(f) else { continue }
            let r = Outbound.clean(rel, home: home)
            if r.count <= 200, !files.contains(r) { files.append(r) }
            if files.count == maxFiles { break }
        }
        // Branch: that of the linked worktree where the session last modified a file (a session started at the
        // root of a bare repository works in one of its worktrees), otherwise the one Claude Code recorded, otherwise
        // the folder's.
        let worktreeBranch = i.files.lazy.compactMap { repo.worktree(of: $0) }.first.flatMap { $0.path == repo.root ? nil : $0.branch }
        let noted = i.gitBranch?.isEmpty == false ? i.gitBranch : nil
        let branch = (worktreeBranch ?? noted ?? repo.branch).map { Outbound.clean($0, home: home) }
        let tickets = TeamTickets.extract(branch: branch, prompt: i.firstPrompt.map(Outbound.stripTags))
        let last = i.lastMessageAt.map { $0 - $0 % 300_000 }
        return TeamCard(person: TeamCard.keyPart(person), name: oneLine(name.isEmpty ? person : name, max: 60), session: i.session,
                        repo: repo.remote, branch: branch, title: title, summary: summary, tags: Array(tags.prefix(maxTags)),
                        files: files, tickets: tickets, state: i.state.rawValue, lastActivity: last, updatedAt: now,
                        tasks: i.tasks.map { TeamTasks(done: $0.done, total: $0.total, current: clean($0.current, max: maxTitle)) })
    }

    /// Sessions that have or could have a card: live, or active within the last `recentMs`,
    /// plus those already published (to remove their card when they stop being eligible).
    public static func inputs(_ db: Database, now: Int64, alsoSessions: [String] = []) throws -> [TeamCardInput] {
        var ids = try String.fetchAll(db, sql: """
            SELECT s.id FROM sessions s
            LEFT JOIN sleep_states ss ON ss.session_id=s.id
            WHERE s.deleted_at IS NULL AND (
              EXISTS(SELECT 1 FROM live_processes l WHERE l.session_id=s.id)
              OR s.last_message_at >= ? OR ss.slept_at >= ?)
            """, arguments: [now - recentMs, now - recentMs])
        for id in alsoSessions where !ids.contains(id) { ids.append(id) }
        var out: [TeamCardInput] = []
        for id in ids {
            guard let s = try Queries.summary(db, id: id) else {
                out.append(TeamCardInput(session: id, title: nil, titleOrigin: .missing, state: .readOnly, lastMessageAt: nil, sleptAt: nil,
                                         deleted: true, gitBranch: nil, firstPrompt: nil, summary: nil, tags: nil, files: [], cwd: nil))
                continue
            }
            let row = try Row.fetchOne(db, sql: """
                SELECT s.deleted_at, s.first_prompt, p.cwd AS project_cwd,
                  (SELECT cwd FROM live_processes WHERE session_id=s.id LIMIT 1) AS live_cwd
                FROM sessions s LEFT JOIN projects p ON p.id=s.project_id WHERE s.id=?
                """, arguments: [id])
            let files = try String.fetchAll(db, sql: """
                SELECT path FROM files_touched WHERE session_id=? AND op IN ('edit','write')
                GROUP BY path ORDER BY max(last_at) DESC LIMIT 80
                """, arguments: [id])
            let summary = try String.fetchOne(db, sql: "SELECT COALESCE(user_value, generated_value) FROM text_fields WHERE session_id=? AND field='summary'", arguments: [id])
            let tags = try String.fetchOne(db, sql: "SELECT COALESCE(user_value, generated_value) FROM text_fields WHERE session_id=? AND field='tags'", arguments: [id])
            // The live process's folder first: the one recorded for the session may be a worktree deleted since.
            let cwds = [row?["live_cwd"] as String?, s.cwd, row?["project_cwd"] as String?].compactMap { $0 }
            var input = TeamCardInput(session: id, title: s.title, titleOrigin: s.titleOrigin, state: s.state, lastMessageAt: s.lastMessageAt,
                                      sleptAt: s.sleptAt, deleted: (row?["deleted_at"] as Int64?) != nil, gitBranch: s.gitBranch,
                                      firstPrompt: row?["first_prompt"], summary: summary, tags: tags, files: files, cwd: cwds.first,
                                      fallbackCwds: Array(cwds.dropFirst()))
            input.archived = s.isArchived
            input.tasks = try Queries.tasks(db, session: id)
            out.append(input)
        }
        return out
    }
}

/// Publication decision for a card, based on what has already been published (`team_published`).
public enum TeamPublish: Equatable, Sendable {
    case put, keep, delete

    public static func decide(card: TeamCard?, publishedHash: String?, publishedAt: Int64?, now: Int64) -> TeamPublish {
        guard let card else { return publishedHash == nil ? .keep : .delete }
        guard let h = publishedHash, let at = publishedAt else { return .put }
        if now - at >= TeamCards.refreshMs { return .put }
        if h != card.contentHash && now - at >= TeamCards.minIntervalMs { return .put }
        return .keep
    }
}
