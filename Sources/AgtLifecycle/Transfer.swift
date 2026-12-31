import AgtCore
import AgtLive
import Foundation
import GRDB

/// Actions on Claude Code's files: move (ported from `ccmove`), delete, move-project (ported from the
/// `move-project` skill). All of them refuse a live session.
public final class Transfer: @unchecked Sendable {
    public let lifecycle: Lifecycle
    public let supportDir: URL
    /// Requests an ingestion pass after a write in the profiles.
    public var rescan: () -> Void = {}
    let fm = FileManager.default

    public init(lifecycle: Lifecycle, supportDir: URL) {
        self.lifecycle = lifecycle
        self.supportDir = supportDir
        lifecycle.bringCopy = { [weak self] id, dir in
            guard let self else { return }
            _ = try self.bring(id, to: try self.profile(dir))
        }
    }

    /// Copies or updates the session in `dest` unless its copy there is up to date; returns what was done.
    @discardableResult
    public func bring(_ id: String, to dest: ProfileRow) throws -> String? {
        let state = try lifecycle.db.read { db in
            try String.fetchOne(db, sql: """
                SELECT state FROM session_copies WHERE session_id=? AND profile_id=? AND is_subagent=0 AND state IS NOT 'gone'
                ORDER BY uuid_count DESC LIMIT 1
                """, arguments: [id, dest.id])
        }
        return state == "identical" ? nil : try move(id, to: dest.configDir).action
    }

    /// Claude Code project folder name: every character outside [A-Za-z0-9] becomes "-".
    public static func slug(_ cwd: String) -> String {
        String(cwd.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) && $0.isASCII ? Character($0) : "-" })
    }

    func refuseIfLive(_ id: String) throws {
        if let l = lifecycle.live.refreshNow().first(where: { $0.entry.sessionId == id }) {
            throw AgtError.refused(L(format: "live session (pid %@): put it to sleep or close it first", "\(l.entry.pid)"))
        }
    }

    public func profile(_ ref: String) throws -> ProfileRow {
        let all = try lifecycle.db.read { db in try ProfileRow.fetchAll(db) }
        let expanded = normalizeCwd((ref as NSString).expandingTildeInPath)
        if let p = all.first(where: { "\($0.id)" == ref || $0.configDir == expanded || $0.label == ref || $0.displayLabel == ref
            || ($0.configDir as NSString).lastPathComponent == ref || ($0.configDir as NSString).lastPathComponent == "." + ref }) {
            return p
        }
        throw AgtError.notFound(L(format: "unknown profile %@ (%@)", ref, all.map(\.displayLabel).joined(separator: ", ")))
    }

    // MARK: move

    public struct MoveResult: Codable, Sendable {
        public var action: String        // copie, fusion, identique, rattrapage
        public var to: String
        public var transcript: String
        public var copied: [String]
        public var resume_command: String
        public var backup: String?
        /// What the user should know about a merge, if anything.
        public var note: String?
    }

    /// Copies the session to profile `to`. The original stays in place (like `ccmove`).
    public func move(_ id: String, to ref: String) throws -> MoveResult {
        try refuseIfLive(id)
        let dest = try profile(ref)
        let copies = try lifecycle.db.read { db in
            try Row.fetchAll(db, sql: """
                SELECT c.transcript_path, c.profile_id, p.config_dir FROM session_copies c JOIN profiles p ON p.id=c.profile_id
                WHERE c.session_id=? AND c.is_subagent=0
                """, arguments: [id])
        }.filter { fm.fileExists(atPath: $0["transcript_path"]) }
        guard !copies.isEmpty else { throw AgtError.notFound(L(format: "no transcript of session %@ on disk", id)) }
        let others = copies.filter { ($0["profile_id"] as Int64) != dest.id }
        guard let src = others.max(by: { size($0["transcript_path"]) < size($1["transcript_path"]) }) else {
            throw AgtError.refused(L(format: "the session only exists in %@", dest.displayLabel))
        }
        let srcPath: String = src["transcript_path"]
        let srcDir: String = src["config_dir"]
        let cwd = try lifecycle.target(id).cwd
        let resume = Queries.resumeCommand(sessionID: id, configDir: dest.configDir, cwd: cwd)
        defer { rescan() }

        if let existing = copies.first(where: { ($0["profile_id"] as Int64) == dest.id }) {
            let dstPath: String = existing["transcript_path"]
            let r = try merge(id: id, a: srcPath, b: dstPath)
            return MoveResult(action: r.action, to: dest.displayLabel, transcript: dstPath, copied: [], resume_command: resume, backup: r.backup, note: r.note)
        }
        // Copy: same project folder name as the source, then the attachments.
        let slugDir = (srcPath as NSString).deletingLastPathComponent
        let slugName = (slugDir as NSString).lastPathComponent
        let dstProject = (dest.configDir as NSString).appendingPathComponent("projects/\(slugName)")
        try fm.createDirectory(atPath: dstProject, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dstPath = (dstProject as NSString).appendingPathComponent("\(id).jsonl")
        try fm.copyItem(atPath: srcPath, toPath: dstPath)
        chmod(dstPath, 0o600)
        var copied = [dstPath]
        var annexes: [(String, String)] = [
            ((slugDir as NSString).appendingPathComponent(id), (dstProject as NSString).appendingPathComponent(id)),  // sous-agents, tool-results
            ((srcDir as NSString).appendingPathComponent("session-env/\(id)"), (dest.configDir as NSString).appendingPathComponent("session-env/\(id)")),
            ((srcDir as NSString).appendingPathComponent("file-history/\(id)"), (dest.configDir as NSString).appendingPathComponent("file-history/\(id)")),
        ]
        let todos = (srcDir as NSString).appendingPathComponent("todos")
        for f in (try? fm.contentsOfDirectory(atPath: todos)) ?? [] where f.hasPrefix(id) && f.hasSuffix(".json") {
            annexes.append(((todos as NSString).appendingPathComponent(f), (dest.configDir as NSString).appendingPathComponent("todos/\(f)")))
        }
        for (a, b) in annexes where fm.fileExists(atPath: a) && !fm.fileExists(atPath: b) {
            try fm.createDirectory(atPath: (b as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try fm.copyItem(atPath: a, toPath: b)
            copied.append(b)
        }
        AgtLog.shared.info("move \(id.prefix(8)) → \(dest.displayLabel) : \(copied.count) éléments copiés")
        return MoveResult(action: "copie", to: dest.displayLabel, transcript: dstPath, copied: copied, resume_command: resume, backup: nil)
    }

    func size(_ p: String) -> Int64 { ((try? fm.attributesOfItem(atPath: p))?[.size] as? NSNumber)?.int64Value ?? 0 }

    /// Session present on both sides: identical → nothing; one extends the other → the longer one on both sides;
    /// otherwise the two parts joined into one conversation (`CopyJoin`), on both sides too.
    func merge(id: String, a: String, b: String) throws -> (action: String, backup: String?, note: String?) {
        let la = try lines(a), lb = try lines(b)
        var common = 0
        while common < min(la.count, lb.count), la[common] == lb[common] { common += 1 }
        if common == la.count && common == lb.count { return ("identique", nil, nil) }
        let merged: [Data], action: String
        var note: String?
        if common == la.count || common == lb.count {
            merged = la.count > lb.count ? la : lb
            action = "rattrapage"
        } else {
            let j = try CopyJoin.join(la, lb, common: common)
            merged = j.lines
            action = "fusion"
            if j.unseen > 0 {
                note = L(format: "%lld messages of the other copy are in the transcript, but the agent will not see them when it resumes.", j.unseen)
            }
            AgtLog.shared.info("merge \(id.prefix(8)) : \(common) common lines, \(la.count - common) and \(lb.count - common) own ones, \(j.unseen) messages unseen by the agent")
        }
        // Two merges in the same second never share their backup folder.
        let stamp = Int(Date().timeIntervalSince1970)
        var backup = supportDir.appendingPathComponent("backups/move-\(id)-\(stamp)")
        var n = 2
        while fm.fileExists(atPath: backup.path) {
            backup = supportDir.appendingPathComponent("backups/move-\(id)-\(stamp)-\(n)")
            n += 1
        }
        try fm.createDirectory(at: backup, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.copyItem(atPath: a, toPath: backup.appendingPathComponent("a.jsonl").path)
        try fm.copyItem(atPath: b, toPath: backup.appendingPathComponent("b.jsonl").path)
        try write(merged, to: [a, b])
        if action == "fusion" {
            // Lines moved inside the files: both are reread from the start, not from where the last reading stopped.
            try lifecycle.db.write { db in
                try db.execute(sql: "UPDATE session_copies SET byte_cursor=0, head_hash=NULL WHERE transcript_path IN (?, ?)", arguments: [a, b])
            }
        }
        MoveBackups.prune(supportDir: supportDir)
        return (action, backup.path, note)
    }

    /// Lines of a transcript, without copying the file into memory (some weigh hundreds of MB). A last line cut off
    /// by a killed process is left out.
    func lines(_ p: String) throws -> [Data] {
        let data = try Data(contentsOf: URL(fileURLWithPath: p), options: .mappedIfSafe)
        var out = data.split(separator: 0x0A, omittingEmptySubsequences: true)
        if data.last != 0x0A, let last = out.last, CopyJoin.object(last) == nil { out.removeLast() }
        return out
    }

    /// Written once next to the first file, cloned next to the others (APFS shares the blocks), then put in place.
    func write(_ lines: [Data], to paths: [String]) throws {
        let temps = paths.map { $0 + ".agco-tmp-\(getpid())" }
        defer { for t in temps { try? fm.removeItem(atPath: t) } }
        guard fm.createFile(atPath: temps[0], contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temps[0]])
        }
        let h = try FileHandle(forWritingTo: URL(fileURLWithPath: temps[0]))
        defer { try? h.close() }
        let chunk = 4 << 20
        var buffer = Data(capacity: chunk)
        for l in lines {
            buffer.append(l)
            buffer.append(0x0A)
            if buffer.count >= chunk { try h.write(contentsOf: buffer); buffer.removeAll(keepingCapacity: true) }
        }
        try h.write(contentsOf: buffer)
        try h.synchronize()
        for t in temps.dropFirst() { try fm.copyItem(atPath: temps[0], toPath: t) }
        for (t, p) in zip(temps, paths) {
            guard rename(t, p) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    // MARK: delete

    public struct DeleteResult: Codable, Sendable {
        public var trashed: [String]
        public var messages_purged: Int
    }

    /// Moves the transcripts (all copies, subagents included) to the trash, sets `deleted_at` and purges
    /// messages and index. Never a permanent deletion.
    public func delete(_ id: String) throws -> DeleteResult {
        try refuseIfLive(id)
        let paths = try lifecycle.db.read { db in
            try String.fetchAll(db, sql: "SELECT transcript_path FROM session_copies WHERE session_id=?", arguments: [id])
        }
        guard try lifecycle.db.read({ db in try Bool.fetchOne(db, sql: "SELECT 1 FROM sessions WHERE id=? AND deleted_at IS NULL", arguments: [id]) }) == true else {
            throw AgtError.notFound(L(format: "unknown session %@", id))
        }
        var targets = Set<String>()
        for p in paths where !p.contains("/subagents/") {
            targets.insert(p)
            let sibling = ((p as NSString).deletingLastPathComponent as NSString).appendingPathComponent(id)
            if fm.fileExists(atPath: sibling) { targets.insert(sibling) }
        }
        for p in paths where p.contains("/subagents/") && !targets.contains(where: { p.hasPrefix($0 + "/") }) { targets.insert(p) }
        var trashed: [String] = []
        for t in targets.sorted() where fm.fileExists(atPath: t) {
            try fm.trashItem(at: URL(fileURLWithPath: t), resultingItemURL: nil)
            trashed.append(t)
        }
        let purged = try lifecycle.db.write { db -> Int in
            let n = try Int.fetchOne(db, sql: "SELECT count(*) FROM messages WHERE session_id=?", arguments: [id]) ?? 0
            try db.execute(sql: "INSERT INTO search_fts(search_fts, rowid, body) SELECT 'delete', rowid, body FROM search_docs WHERE session_id=?", arguments: [id])
            try db.execute(sql: "DELETE FROM search_docs WHERE session_id=?", arguments: [id])
            try db.execute(sql: "DELETE FROM tool_calls WHERE message_uuid IN (SELECT uuid FROM messages WHERE session_id=?)", arguments: [id])
            try db.execute(sql: "DELETE FROM task_ops WHERE message_uuid IN (SELECT uuid FROM messages WHERE session_id=?)", arguments: [id])
            try db.execute(sql: "DELETE FROM files_touched WHERE session_id=?", arguments: [id])
            try db.execute(sql: "DELETE FROM messages WHERE session_id=?", arguments: [id])
            try db.execute(sql: "DELETE FROM copy_uuids WHERE copy_id IN (SELECT id FROM session_copies WHERE session_id=?)", arguments: [id])
            try db.execute(sql: "UPDATE session_copies SET state='gone', byte_cursor=0, head_hash=NULL, uuid_count=0 WHERE session_id=?", arguments: [id])
            try db.execute(sql: "DELETE FROM sleep_states WHERE session_id=?", arguments: [id])
            try db.execute(sql: "UPDATE sessions SET deleted_at=?, message_count=0, first_prompt=NULL WHERE id=?", arguments: [nowMs(), id])
            return n
        }
        lifecycle.legacy.removeSleeping(id)
        lifecycle.onChange(["sessions", "messages", "search_docs", "sleep_states"])
        AgtLog.shared.info("delete \(id.prefix(8)) : \(trashed.count) éléments à la corbeille, \(purged) messages purgés")
        return DeleteResult(trashed: trashed, messages_purged: purged)
    }

    // MARK: move-project

    public struct MoveProjectResult: Codable, Sendable {
        public var from: String
        public var to: String
        public var dry_run: Bool
        public var renamed_dirs: [[String]]
        public var settings_updated: [String]
        public var sessions: Int
        public var conflicts: [String]
    }

    /// Renames the project folder and the `projects/<slug>` folders of each profile (project and subprojects)
    /// and updates the database (`projects.cwd`, `sessions.cwd`, copy paths, sleeping states).
    public func moveProject(from a: String, to b: String, dryRun: Bool) throws -> MoveProjectResult {
        let A = normalizeCwd((a as NSString).expandingTildeInPath), B = normalizeCwd((b as NSString).expandingTildeInPath)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: A, isDirectory: &isDir), isDir.boolValue else { throw AgtError.notFound(L(format: "folder %@ not found", A)) }
        let caseOnly = A.lowercased() == B.lowercased() && A != B
        if fm.fileExists(atPath: B) && !caseOnly { throw AgtError.refused(L(format: "%@ already exists", B)) }
        guard A != B, !B.hasPrefix(A + "/") else { throw AgtError.invalid(L("invalid destination")) }
        if let l = lifecycle.live.refreshNow().first(where: { ($0.entry.cwd.map(normalizeCwd) ?? "") == A || ($0.entry.cwd ?? "").hasPrefix(A + "/") }) {
            throw AgtError.refused(L(format: "a session is running in this project (pid %@): put it to sleep or close it first", "\(l.entry.pid)"))
        }
        let profiles = try lifecycle.db.read { db in try ProfileRow.fetchAll(db) }.filter { $0.agent == "claude-code" }
        let cwds = Set(try lifecycle.db.read { db in
            try String.fetchAll(db, sql: "SELECT cwd FROM projects WHERE cwd=? OR cwd LIKE ? ESCAPE '\\'", arguments: [A, Self.likePrefix(A + "/")])
        } + [A])
        var renames: [(String, String)] = [], conflicts: [String] = []
        for p in profiles {
            let base = (p.configDir as NSString).appendingPathComponent("projects")
            for c in cwds {
                let nc = B + c.dropFirst(A.count)
                let from = (base as NSString).appendingPathComponent(Self.slug(c)), to = (base as NSString).appendingPathComponent(Self.slug(nc))
                guard fm.fileExists(atPath: from), from != to else { continue }
                if fm.fileExists(atPath: to) { conflicts.append(to); continue }
                renames.append((from, to))
            }
        }
        // settings.local.json under the project's .claude/ (absolute permission paths).
        var settings: [String] = []
        if let e = fm.enumerator(atPath: A) {
            while let f = e.nextObject() as? String {
                if f.hasPrefix("node_modules") || f.contains("/node_modules/") || f.hasPrefix(".git/") { e.skipDescendants(); continue }
                if f.hasSuffix(".claude/settings.local.json"), let s = try? String(contentsOfFile: (A as NSString).appendingPathComponent(f), encoding: .utf8),
                   s.contains(A) { settings.append(f) }
            }
        }
        let count = try lifecycle.db.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM sessions WHERE cwd=? OR cwd LIKE ? ESCAPE '\\'", arguments: [A, Self.likePrefix(A + "/")]) ?? 0
        }
        var result = MoveProjectResult(from: A, to: B, dry_run: dryRun, renamed_dirs: renames.map { [$0.0, $0.1] },
                                       settings_updated: settings.map { (B as NSString).appendingPathComponent($0) }, sessions: count, conflicts: conflicts)
        if dryRun { return result }
        guard conflicts.isEmpty else { throw AgtError.refused(L(format: "folders already present on the Claude Code side: %@", conflicts.joined(separator: ", "))) }

        // 1. The folder itself (case-only rename in two steps).
        try fm.createDirectory(atPath: (B as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if caseOnly {
            let tmp = A + ".agco-tmp-\(getpid())"
            try fm.moveItem(atPath: A, toPath: tmp)
            try fm.moveItem(atPath: tmp, toPath: B)
        } else {
            try fm.moveItem(atPath: A, toPath: B)
        }
        // 2. The paths in settings.local.json.
        for f in result.settings_updated {
            if let s = try? String(contentsOfFile: f, encoding: .utf8) {
                try s.replacingOccurrences(of: A, with: B).write(toFile: f, atomically: true, encoding: .utf8)
            }
        }
        // 3. The database first (copy paths), then Claude Code's folders: the next scan finds everything again.
        try lifecycle.db.write { db in
            for c in cwds {
                let nc = B + c.dropFirst(A.count)
                if let oldID = try Int64.fetchOne(db, sql: "SELECT id FROM projects WHERE cwd=?", arguments: [c]) {
                    if let newID = try Int64.fetchOne(db, sql: "SELECT id FROM projects WHERE cwd=?", arguments: [nc]) {
                        try db.execute(sql: "UPDATE sessions SET project_id=? WHERE project_id=?", arguments: [newID, oldID])
                        try db.execute(sql: "DELETE FROM projects WHERE id=?", arguments: [oldID])
                    } else {
                        try db.execute(sql: "UPDATE projects SET cwd=? WHERE id=?", arguments: [nc, oldID])
                    }
                }
                try db.execute(sql: "UPDATE sessions SET cwd=? WHERE cwd=?", arguments: [nc, c])
                try db.execute(sql: "UPDATE sleep_states SET cwd=?, resume_command=replace(resume_command, ?, ?) WHERE cwd=?",
                               arguments: [nc, shellQuoted(c), shellQuoted(nc), c])
            }
            for (from, to) in renames {
                try db.execute(sql: "UPDATE session_copies SET transcript_path = ? || substr(transcript_path, ?) WHERE transcript_path LIKE ? ESCAPE '\\'",
                               arguments: [to, from.unicodeScalars.count + 1, Self.likePrefix(from + "/")])
            }
        }
        var done: [[String]] = []
        for (from, to) in renames {
            try fm.moveItem(atPath: from, toPath: to)
            done.append([from, to])
        }
        result.renamed_dirs = done
        lifecycle.onChange(["projects", "sessions", "sleep_states"])
        rescan()
        AgtLog.shared.info("move-project : \(renames.count) dossiers Claude Code renommés, \(count) sessions")
        return result
    }

    static func likePrefix(_ s: String) -> String {
        likeLiteral(s) + "%"
    }
}
