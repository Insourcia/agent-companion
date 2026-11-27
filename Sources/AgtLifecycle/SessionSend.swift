import AgtCore
import Foundation
import GRDB

/// Envoi d'une session à un collègue, et sa reprise (ticket « App : envoyer et reprendre une session ») : le
/// transcript part, secrets masqués, avec des repères git ; jamais un fichier du dépôt. Chez le collègue, il est
/// importé dans le profil choisi, le dossier remappé vers son clone.
extension Transfer {
    public struct SendPreparation: Sendable {
        public var session: EnvoiSession
        public var title: String
        public var masked: [SecretScan.Finding]
        public var doubtful: [SecretScan.Finding]
        /// État du dépôt du dossier de la session (nil hors d'un dépôt git).
        public var git: Git.State?
        /// La session tourne : l'envoi part tel que le transcript est maintenant.
        public var live: Bool
    }

    /// Transcript principal le plus long de la session, sur ce Mac.
    func mainTranscript(_ id: String) throws -> String {
        let paths = try lifecycle.db.read { db in
            try String.fetchAll(db, sql: "SELECT transcript_path FROM session_copies WHERE session_id=? AND is_subagent=0", arguments: [id])
        }.filter { fm.fileExists(atPath: $0) }
        guard let p = paths.max(by: { size($0) < size($1) }) else { throw AgtError.notFound("aucun transcript de la session \(id) sur le disque") }
        return p
    }

    /// Prépare l'envoi : transcript et annexes (sous-agents, résultats d'outils) passés au crible des secrets,
    /// repères git du dossier. Rien ne part ici.
    public func prepareSend(_ id: String, maskDoubtful: Bool) throws -> SendPreparation {
        let t = try lifecycle.target(id)
        let main = try mainTranscript(id)
        let cwd = t.cwd ?? NSHomeDirectory()
        var files: [EnvoiFile] = []
        var masked: [SecretScan.Finding] = [], doubtful: [SecretScan.Finding] = []
        func add(_ path: String, as rel: String) throws {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            // Blocs privés et système retirés avant le crible des secrets (`Outbound`).
            if rel.hasSuffix(".jsonl") {
                let r = SecretScan.scanJSONL(Outbound.stripTagsJSONL(data), maskDoubtful: maskDoubtful)
                files.append(EnvoiFile(path: rel, data: r.data)); masked += r.masked; doubtful += r.doubtful
            } else if let text = String(data: data, encoding: .utf8) {
                let r = SecretScan.scan(Outbound.stripTags(text), maskDoubtful: maskDoubtful)
                files.append(EnvoiFile(path: rel, data: Data(r.text.utf8))); masked += r.masked; doubtful += r.doubtful
            }
            // Fichier binaire (image collée…) : il ne part pas.
        }
        try add(main, as: "\(id).jsonl")
        // Annexes : sous-agents et résultats d'outils, à côté du transcript.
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
        var git: EnvoiGit?
        let recorded = try lifecycle.db.read { db in try String.fetchOne(db, sql: "SELECT git_branch FROM sessions WHERE id=?", arguments: [id]) }
        let state = fm.fileExists(atPath: cwd) ? Git.state(of: cwd, branch: recorded) : nil
        if let st = state, let remote = st.remote {
            let root = normalizeCwd(st.root), here = normalizeCwd(cwd)
            let rel = here == root ? "" : here.hasPrefix(root + "/") ? String(here.dropFirst(root.count + 1)) : ""
            let home = normalizeCwd(NSHomeDirectory())
            git = EnvoiGit(remote: remote, branch: st.remoteBranch, commit: st.commit, root: root, relDir: rel,
                           rootFromHome: root.hasPrefix(home + "/") ? String(root.dropFirst(home.count + 1)) : nil, pushed: st.pushed)
        }
        let live = lifecycle.live.refreshNow().contains { $0.entry.sessionId == id }
        let session = EnvoiSession(id: id, title: t.title == id ? nil : t.title, cwd: cwd, git: git, files: files, masked: masked.count)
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

    /// Chemin relatif d'un fichier d'envoi, sûr à écrire sous le dossier projet : `<id>.jsonl` ou `<id>/…`.
    static func safeRelative(_ path: String, id: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return false }
        return path == "\(id).jsonl" || (parts.count > 1 && parts[0] == Substring(id))
    }

    /// Importe une session reçue dans le profil `profile`, son dossier remappé vers `root` (le clone local du dépôt,
    /// ou le dossier choisi hors git). La session doit pouvoir y être reprise par `claude --resume`.
    public func importSession(_ s: EnvoiSession, profile ref: String, root localRoot: String) throws -> ImportResult {
        guard s.id.range(of: #"^[A-Za-z0-9-]{8,64}$"#, options: .regularExpression) != nil else { throw AgtError.invalid("identifiant de session invalide") }
        guard s.files.contains(where: { $0.path == "\(s.id).jsonl" }), s.files.allSatisfy({ Self.safeRelative($0.path, id: s.id) }) else {
            throw AgtError.invalid("envoi de session mal formé")
        }
        try refuseIfLive(s.id)
        let dest = try profile(ref)
        let root = normalizeCwd((localRoot as NSString).expandingTildeInPath)
        let from = s.git?.root ?? s.cwd
        let rel = s.git?.relDir ?? ""
        guard !rel.hasPrefix("/"), !rel.split(separator: "/").contains(".."),
              !rel.unicodeScalars.contains(where: { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }) else {
            throw AgtError.invalid("sous-dossier de la session reçue invalide")
        }
        let cwd = rel.isEmpty ? root : (root as NSString).appendingPathComponent(rel)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else { throw AgtError.notFound("dossier \(cwd) introuvable") }
        // Liens symboliques suivis, le dossier de reprise reste dans le clone choisi : un lien posé dans le dépôt
        // ne fait pas rouvrir la session ailleurs sur ce Mac.
        let realRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        let realCwd = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
        guard realCwd == realRoot || realCwd.hasPrefix(realRoot.hasSuffix("/") ? realRoot : realRoot + "/") else {
            throw AgtError.refused("sous-dossier de la session reçue refusé : il sort du dépôt")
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
            throw AgtError.refused("cette session est déjà dans \(dest.displayLabel) pour un autre dossier (\((existing as NSString).deletingLastPathComponent)) : choisir un autre profil")
        }
        try fm.createDirectory(atPath: projectDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var action = "copie", backup: String?
        let mainPath = (projectDir as NSString).appendingPathComponent("\(s.id).jsonl")
        for f in s.files {
            let data = EnvoiRemap.apply(f.data, from: from, to: root)
            let target = (projectDir as NSString).appendingPathComponent(f.path)
            if f.path == "\(s.id).jsonl", let existing {
                // Déjà là (session renvoyée) : même règle que le déplacement entre profils.
                let tmp = supportDir.appendingPathComponent("envoi-\(s.id)-\(UUID().uuidString).jsonl")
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
