import Foundation

/// Identifiants de l'app (spec §0, écart 98).
public enum AgtIdentity {
    public static let bundleID = "app.agentcompanion"
    public static let daemonLabel = "\(bundleID).daemon"
    public static let daemonPlistName = "\(daemonLabel).plist"
    public static let version = "0.4.0"

    /// Services du trousseau : un par famille de secrets, préfixé par l'identifiant de l'app.
    public static let keychainFamilies = ["espace", "llm", "destinations"]
    public static func keychainService(_ family: String, prefix: String = bundleID) -> String { "\(prefix).\(family)" }

    /// Paquet `.app` qui contient cet exécutable (`…/Agent Companion.app/Contents/Helpers/agcod`), son numéro de
    /// build (`CFBundleVersion`) et son identifiant, ou nil hors d'un paquet. Le démon les lit à son démarrage et rend
    /// les deux premiers dans `daemon.status` : après une mise à jour, l'app voit qu'il tourne encore sur l'ancien
    /// binaire (écart 97).
    public static func enclosingApp(of executable: URL?) -> (path: String, build: String?, identifier: String?)? {
        var dir = executable?.resolvingSymlinksInPath().deletingLastPathComponent()
        while let d = dir, d.path != "/" {
            if d.pathExtension == "app" {
                // Lecture directe : `Bundle(url:)` garde en cache un paquet remplacé depuis.
                let plist = NSDictionary(contentsOf: d.appendingPathComponent("Contents/Info.plist"))
                return (d.path, plist?["CFBundleVersion"] as? String, plist?["CFBundleIdentifier"] as? String)
            }
            dir = d.deletingLastPathComponent()
        }
        return nil
    }
}

/// Emplacements de l'app. `AGT_SUPPORT_DIR` remplace le dossier de données (tests, essais isolés).
public struct AgtPaths: Sendable {
    public let supportDir: URL

    public init(supportDir: URL? = nil) {
        if let supportDir {
            self.supportDir = supportDir
        } else if let env = ProcessInfo.processInfo.environment["AGT_SUPPORT_DIR"], !env.isEmpty {
            self.supportDir = URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.supportDir = base.appendingPathComponent("AgentCompanion", isDirectory: true)
        }
    }

    public var database: URL { supportDir.appendingPathComponent("agent-companion.sqlite") }
    public var socket: URL { supportDir.appendingPathComponent("daemon.sock") }
    public var logsDir: URL { supportDir.appendingPathComponent("logs", isDirectory: true) }
    public var daemonLog: URL { logsDir.appendingPathComponent("agcod.log") }
    /// cwd des sessions `claude -p` lancées par le moteur LLM : jamais ingéré (§7.4).
    public var llmRunsDir: URL { supportDir.appendingPathComponent("llm-runs", isDirectory: true) }

    public func backup(forVersion v: Int) -> URL {
        supportDir.appendingPathComponent("\(database.lastPathComponent).bak-\(v)")
    }

    /// Copies d'avant migration présentes, de la plus récente à la plus ancienne (ordre des versions, pas des noms :
    /// `bak-10` passe avant `bak-9`).
    public func backups() -> [URL] {
        let prefix = "\(database.lastPathComponent).bak-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: supportDir.path)) ?? []
        return names
            .compactMap { name -> (version: Int, name: String)? in
                guard name.hasPrefix(prefix), let v = Int(name.dropFirst(prefix.count)) else { return nil }
                return (v, name)
            }
            .sorted { $0.version > $1.version }
            .map { supportDir.appendingPathComponent($0.name) }
    }

    /// Crée le dossier en 700 (spec §2).
    public func ensureSupportDir() throws {
        let fm = FileManager.default
        for dir in [supportDir, logsDir, llmRunsDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
    }

    public static func chmod600(_ url: URL) {
        _ = Darwin.chmod(url.path, 0o600)
    }
}

public extension URL {
    /// Chemin normalisé : realpath quand il existe, sans « / » final.
    var normalizedPath: String {
        var p = (path as NSString).standardizingPath
        if let r = realpath(p, nil) { p = String(cString: r); free(r) }
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }
}

public func normalizeCwd(_ s: String) -> String {
    URL(fileURLWithPath: (s as NSString).expandingTildeInPath).normalizedPath
}

public func nowMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }
