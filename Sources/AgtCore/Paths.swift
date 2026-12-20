import Foundation

/// App identifiers (spec §0, gap 98).
public enum AgtIdentity {
    public static let bundleID = "app.agentcompanion"
    public static let daemonLabel = "\(bundleID).daemon"
    public static let daemonPlistName = "\(daemonLabel).plist"
    public static let version = "0.5.57"

    /// Keychain services: one per family of secrets, prefixed with the app identifier.
    public static let keychainFamilies = ["espace", "llm", "destinations", "account-loans"]
    public static func keychainService(_ family: String, prefix: String = bundleID) -> String { "\(prefix).\(family)" }

    /// `.app` bundle that contains this executable (`…/Agent Companion.app/Contents/Helpers/agcod`), its build
    /// number (`CFBundleVersion`) and its identifier, or nil outside a bundle. The daemon reads them at startup and
    /// returns the first two in `daemon.status`: after an update, the app sees that it is still running the old
    /// binary (gap 97).
    public static func enclosingApp(of executable: URL?) -> (path: String, build: String?, identifier: String?)? {
        var dir = executable?.resolvingSymlinksInPath().deletingLastPathComponent()
        while let d = dir, d.path != "/" {
            if d.pathExtension == "app" {
                // Direct read: `Bundle(url:)` keeps a cached copy of a bundle that has since been replaced.
                let plist = NSDictionary(contentsOf: d.appendingPathComponent("Contents/Info.plist"))
                return (d.path, plist?["CFBundleVersion"] as? String, plist?["CFBundleIdentifier"] as? String)
            }
            dir = d.deletingLastPathComponent()
        }
        return nil
    }
}

/// App locations. `AGT_SUPPORT_DIR` replaces the data folder (tests, isolated experiments).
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
    /// Exists while someone is at the Mac (unlocked, awake). Claude Code reads it through
    /// `CLAUDE_CLIENT_PRESENCE_FILE` and skips phone notifications while it is there.
    public var presenceFile: URL { supportDir.appendingPathComponent("presence") }
    public var logsDir: URL { supportDir.appendingPathComponent("logs", isDirectory: true) }
    public var daemonLog: URL { logsDir.appendingPathComponent("agcod.log") }
    /// cwd of the `claude -p` sessions started by the LLM engine: never ingested (§7.4).
    public var llmRunsDir: URL { supportDir.appendingPathComponent("llm-runs", isDirectory: true) }

    public func backup(forVersion v: Int) -> URL {
        supportDir.appendingPathComponent("\(database.lastPathComponent).bak-\(v)")
    }

    /// Pre-migration backups present, newest first (version order, not name order:
    /// `bak-10` comes before `bak-9`).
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

    /// Creates the folder with mode 700 (spec §2).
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
    /// Normalized path: realpath when it exists, without a trailing "/".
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

/// Files on disk renamed to English: the first read moves the file written by an earlier version
/// to its new name, so nothing is lost and the old name disappears.
public enum LegacyFile {
    /// Moves `legacy` to `url` when `url` does not exist yet, then returns `url`.
    @discardableResult
    public static func adopt(_ legacy: URL, as url: URL) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path), fm.fileExists(atPath: legacy.path) {
            try? fm.moveItem(at: legacy, to: url)
        }
        return url
    }
}
