import AgtCore
import Foundation
import GRDB

/// Sending a session to a colleague, and resuming it (ticket "App : envoyer et reprendre une session"): the
/// transcript goes out, secrets masked, with git markers; never a file from the repository. On the colleague's
/// side, it is imported into the chosen profile, its folder remapped to their clone.
extension Transfer {
    public struct SendPreparation: Sendable {
        public var session: SendSession
        public var title: String
        public var masked: [SecretScan.Finding]
        public var doubtful: [SecretScan.Finding]
        /// Repository state of the session's folder (nil outside a git repository).
        public var git: Git.State?
        /// The session is running: it is sent as the transcript stands now.
        public var live: Bool
    }

    /// Longest primary transcript of the session, on this Mac.
    func mainTranscript(_ id: String) throws -> String {
        let paths = try lifecycle.db.read { db in
            try String.fetchAll(db, sql: "SELECT transcript_path FROM session_copies WHERE session_id=? AND is_subagent=0", arguments: [id])
        }.filter { fm.fileExists(atPath: $0) }
        guard let p = paths.max(by: { size($0) < size($1) }) else { throw AgtError.notFound(L(format: "no transcript of session %@ on disk", id)) }
        return p
    }

    /// Prepares the send: transcript and attachments (subagents, tool results) screened for secrets,
    /// git markers of the folder. Nothing is sent here.
    public func prepareSend(_ id: String, maskDoubtful: Bool) throws -> SendPreparation {
        let t = try lifecycle.target(id)
        let main = try mainTranscript(id)
        let cwd = t.cwd ?? NSHomeDirectory()
        var files: [SendFile] = []
        var masked: [SecretScan.Finding] = [], doubtful: [SecretScan.Finding] = []
        func add(_ path: String, as rel: String) throws {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            // Private and system blocks removed before the secret screening (`Outbound`).
            if rel.hasSuffix(".jsonl") {
                let r = SecretScan.scanJSONL(Outbound.stripTagsJSONL(data), maskDoubtful: maskDoubtful)
                files.append(SendFile(path: rel, data: r.data)); masked += r.masked; doubtful += r.doubtful
            } else if let text = String(data: data, encoding: .utf8) {
                let r = SecretScan.scan(Outbound.stripTags(text), maskDoubtful: maskDoubtful)
                files.append(SendFile(path: rel, data: Data(r.text.utf8))); masked += r.masked; doubtful += r.doubtful
            }
            // Binary file (pasted image…): it is not sent.
        }
        try add(main, as: "\(id).jsonl")
        // Attachments: subagents and tool results, next to the transcript.
        let annex = ((main as NSString).deletingLastPathComponent as NSString).appendingPathComponent(id)
        if let e = fm.enumerator(atPath: annex) {
            while let rel = e.nextObject() as? String {
                var isDir: ObjCBool = false
                let full = (annex as NSString).appendingPathComponent(rel)
                guard fm.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue else { continue }
                if (try? fm.destinationOfSymbolicLink(atPath: full)) != nil { continue }
                try add(full, as: "\(id)/\(rel)")
            }
        }
        var git: SendGit?
        let recorded = try lifecycle.db.read { db in try String.fetchOne(db, sql: "SELECT git_branch FROM sessions WHERE id=?", arguments: [id]) }
        let state = fm.fileExists(atPath: cwd) ? Git.state(of: cwd, branch: recorded) : nil
        if let st = state, let remote = st.remote {
            let root = normalizeCwd(st.root), here = normalizeCwd(cwd)
            let rel = here == root ? "" : here.hasPrefix(root + "/") ? String(here.dropFirst(root.count + 1)) : ""
            let home = normalizeCwd(NSHomeDirectory())
            git = SendGit(remote: remote, branch: st.remoteBranch, commit: st.commit, root: root, relDir: rel,
                           rootFromHome: root.hasPrefix(home + "/") ? String(root.dropFirst(home.count + 1)) : nil, pushed: st.pushed)
        }
        let live = lifecycle.live.refreshNow().contains { $0.entry.sessionId == id }
        let session = SendSession(id: id, title: t.title == id ? nil : t.title, cwd: cwd, git: git, files: files, masked: masked.count)
        return SendPreparation(session: session, title: t.title, masked: masked, doubtful: doubtful, git: state, live: live)
    }

    public struct ImportResult: Codable, Sendable {
        /// copie, fusion, rattrapage, identique.
        public var action: String
        public var profile: String
        public var cwd: String
        public var transcript: String
        public var resume_command: String
        public var backup: String?
    }

    /// Relative path of a sent file, safe to write under the project folder: `<id>.jsonl` or `<id>/…`.
    static func safeRelative(_ path: String, id: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return false }
        return path == "\(id).jsonl" || (parts.count > 1 && parts[0] == Substring(id))
    }

    /// Imports a received session into profile `profile`, its folder remapped to `root` (the local clone of the
    /// repository, or the folder chosen outside git). The session must be resumable there with `claude --resume`.
    public func importSession(_ s: SendSession, profile ref: String, root localRoot: String) throws -> ImportResult {
        guard s.id.range(of: #"^[A-Za-z0-9-]{8,64}$"#, options: .regularExpression) != nil else { throw AgtError.invalid(L("invalid session id")) }
        guard s.files.contains(where: { $0.path == "\(s.id).jsonl" }), s.files.allSatisfy({ Self.safeRelative($0.path, id: s.id) }) else {
            throw AgtError.invalid(L("malformed session send"))
        }
        try refuseIfLive(s.id)
        let dest = try profile(ref)
        let root = normalizeCwd((localRoot as NSString).expandingTildeInPath)
        let from = s.git?.root ?? s.cwd
        let rel = s.git?.relDir ?? ""
        guard !rel.hasPrefix("/"), !rel.split(separator: "/").contains(".."),
              !rel.unicodeScalars.contains(where: { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }) else {
            throw AgtError.invalid(L("invalid subfolder for the received session"))
        }
        let cwd = rel.isEmpty ? root : (root as NSString).appendingPathComponent(rel)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else { throw AgtError.notFound(L(format: "folder %@ not found", cwd)) }
        // Symbolic links resolved, the resume folder stays inside the chosen clone: a link placed in the repository
        // does not make the session reopen elsewhere on this Mac.
        let realRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        let realCwd = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
        guard realCwd == realRoot || realCwd.hasPrefix(realRoot.hasSuffix("/") ? realRoot : realRoot + "/") else {
            throw AgtError.refused(L("subfolder of the received session refused: it leaves the repository"))
        }
        let projectDir = (dest.configDir as NSString).appendingPathComponent("projects/\(Self.slug(cwd))")
        let resume = Queries.resumeCommand(sessionID: s.id, configDir: dest.configDir, cwd: cwd)
        defer { rescan() }

        let existing = try lifecycle.db.read { db in
            try String.fetchAll(db, sql: """
                SELECT c.transcript_path FROM session_copies c WHERE c.session_id=? AND c.profile_id=? AND c.is_subagent=0
                """, arguments: [s.id, dest.id])
        }.first { fm.fileExists(atPath: $0) }
        if let existing, normalizeCwd((existing as NSString).deletingLastPathComponent) != normalizeCwd(projectDir) {
            throw AgtError.refused(L(format: "this session is already in %@ for another folder (%@): choose another profile", dest.displayLabel, (existing as NSString).deletingLastPathComponent))
        }
        try fm.createDirectory(atPath: projectDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var action = "copie", backup: String?
        let mainPath = (projectDir as NSString).appendingPathComponent("\(s.id).jsonl")
        for f in s.files {
            let data = SendRemap.apply(f.data, from: from, to: root)
            let target = (projectDir as NSString).appendingPathComponent(f.path)
            if f.path == "\(s.id).jsonl", let existing {
                // Already there (session sent back): same rule as moving between profiles.
                let tmp = supportDir.appendingPathComponent("send-\(s.id)-\(UUID().uuidString).jsonl")
                try fm.createDirectory(at: supportDir, withIntermediateDirectories: true)
                try data.write(to: tmp)
                defer { try? fm.removeItem(at: tmp) }
                let r = try merge(id: s.id, a: tmp.path, b: existing)
                action = r.action; backup = r.backup
                continue
            }
            if fm.fileExists(atPath: target) { continue }
            try fm.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: URL(fileURLWithPath: target))
            chmod(target, 0o600)
        }
        AgtLog.shared.info("envoi reçu : session \(s.id.prefix(8)) → \(dest.displayLabel) (\(action), \(cwd))")
        return ImportResult(action: action, profile: dest.displayLabel, cwd: cwd, transcript: existing ?? mainPath, resume_command: resume, backup: backup)
    }
}
