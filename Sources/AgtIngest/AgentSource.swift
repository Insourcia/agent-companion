import AgtCore
import Foundation

/// Tout ce qui est propre à un agent de code passe par une source (spec §1, « Autres agents »).
public protocol AgentSource: Sendable {
    var agent: String { get }
    /// Profils candidats (dossiers de configuration).
    func discoverProfiles() -> [ProfileCandidate]
    /// Dossiers à surveiller pour un profil (FSEvents).
    func watchedDirectories(configDir: String) -> [String]
    /// Transcripts d'un profil.
    func transcripts(configDir: String) -> [TranscriptFile]
    /// Décrit un fichier de transcript (session, sous-agent) d'après son chemin, nil s'il n'en est pas un.
    func describe(path: String, configDir: String) -> TranscriptFile?
    /// Commande de reprise d'une session.
    func resumeCommand(sessionID: String, configDir: String, cwd: String?) -> String
}

public struct ProfileCandidate: Sendable, Equatable {
    public var configDir: String
    public var label: String
    public var lastTranscriptAt: Date?
}

public struct TranscriptFile: Sendable, Hashable {
    public var path: String
    public var size: Int64
    public var sessionID: String
    public var subagentID: String?
    public var isSubagent: Bool { subagentID != nil }
}

public struct ClaudeCodeSource: AgentSource {
    public let agent = "claude-code"
    /// `AGT_PROFILES=dir1:dir2` remplace la découverte (essais, corpus figé du benchmark).
    let override: [String]?

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        if let o = environment["AGT_PROFILES"], !o.isEmpty {
            override = o.split(separator: ":").map { normalizeCwd(String($0)) }
        } else {
            override = nil
        }
    }

    public func projectsDir(_ configDir: String) -> String {
        let p = (configDir as NSString).appendingPathComponent("projects")
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue { return p }
        return configDir   // dossier de projets passé directement (corpus du benchmark)
    }

    /// Valeurs de `CLAUDE_CONFIG_DIR` vues dans l'environnement des processus vivants (spec §4.1).
    nonisolated(unsafe) static var _seen = Set<String>()
    static let seenLock = NSLock()
    public static var seenConfigDirs: Set<String> {
        get { seenLock.lock(); defer { seenLock.unlock() }; return _seen }
        set { seenLock.lock(); _seen = newValue; seenLock.unlock() }
    }

    public func discoverProfiles() -> [ProfileCandidate] {
        var dirs: [String] = []
        if let override {
            dirs = override
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let names = (try? FileManager.default.contentsOfDirectory(atPath: home)) ?? []
            let found = names.sorted().filter { $0 == ".claude" || $0.hasPrefix(".claude-") }.map { (home as NSString).appendingPathComponent($0) }
            for d in found + ClaudeCodeSource.seenConfigDirs.subtracting(found).sorted() {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: (d as NSString).appendingPathComponent("projects"), isDirectory: &isDir), isDir.boolValue {
                    dirs.append(normalizeCwd(d))
                }
            }
        }
        return dirs.map { d in
            let base = (d as NSString).lastPathComponent
            let label = base.hasPrefix(".") ? String(base.dropFirst()) : base
            return ProfileCandidate(configDir: d, label: label, lastTranscriptAt: newestTranscript(d))
        }
    }

    func newestTranscript(_ configDir: String) -> Date? {
        var newest: Date?
        for t in transcripts(configDir: configDir) {
            if let m = (try? FileManager.default.attributesOfItem(atPath: t.path))?[.modificationDate] as? Date,
               newest == nil || m > newest! { newest = m }
        }
        return newest
    }

    public func watchedDirectories(configDir: String) -> [String] {
        [projectsDir(configDir), (configDir as NSString).appendingPathComponent("sessions")]
    }

    public func transcripts(configDir: String) -> [TranscriptFile] {
        let root = URL(fileURLWithPath: projectsDir(configDir))
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return [] }
        var out: [TranscriptFile] = []
        for case let u as URL in en {
            guard let v = try? u.resourceValues(forKeys: Set(keys)) else { continue }
            if v.isSymbolicLink == true { en.skipDescendants(); continue }
            guard v.isRegularFile == true, u.pathExtension == "jsonl" else { continue }
            if var t = describe(path: u.path, configDir: configDir) {
                t.size = Int64(v.fileSize ?? 0)
                out.append(t)
            }
        }
        return out
    }

    public func describe(path: String, configDir: String) -> TranscriptFile? {
        guard path.hasSuffix(".jsonl") else { return nil }
        let comps = path.split(separator: "/").map(String.init)
        guard let file = comps.last else { return nil }
        let stem = String(file.dropLast(6))
        // <session>/subagents/agent-<id>.jsonl, ou <session>/subagents/workflows/<wf>/agent-<id>.jsonl
        if let si = comps.lastIndex(of: "subagents"), si >= 1, si < comps.count - 1 {
            let sid = comps[si - 1]
            guard isUUID(sid), stem.hasPrefix("agent-") else { return nil }
            return TranscriptFile(path: path, size: 0, sessionID: sid, subagentID: String(stem.dropFirst(6)))
        }
        guard isUUID(stem) else { return nil }
        return TranscriptFile(path: path, size: 0, sessionID: stem, subagentID: nil)
    }

    public func resumeCommand(sessionID: String, configDir: String, cwd: String?) -> String {
        var cmd = ""
        if let cwd { cmd += "cd \(shellQuote(cwd)) && " }
        cmd += "CLAUDE_CONFIG_DIR=\(shellQuote(configDir)) claude --resume \(sessionID)"
        return cmd
    }
}

func isUUID(_ s: String) -> Bool {
    s.count == 36 && UUID(uuidString: s) != nil
}

public func shellQuote(_ s: String) -> String { shellQuoted(s) }
