import AgtCore
import Foundation

/// Fichiers lus par les anciens utilitaires (`ccwake`, `ccsleep --auto`, le logger Notion) dans
/// `~/.local/state/cc-tabs/`. Le démon les écrit tant que ces outils n'ont pas basculé (spec §5.2).
public struct LegacyState: Sendable {
    public let dir: URL

    public init(dir: URL? = nil) {
        if let dir { self.dir = dir; return }
        let env = ProcessInfo.processInfo.environment
        if let d = env["AGT_LEGACY_STATE_DIR"] ?? env["CC_TABS_DIR"], !d.isEmpty {
            self.dir = URL(fileURLWithPath: (d as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            self.dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state/cc-tabs", isDirectory: true)
        }
    }

    var sleepingDir: URL { dir.appendingPathComponent("sleeping", isDirectory: true) }
    var keepDir: URL { dir.appendingPathComponent("keep-awake", isDirectory: true) }

    public struct SleepRecord: Codable, Sendable {
        public var session_id: String
        public var profile: String
        public var cwd: String?
        public var title: String?
        public var name: String?
        public var note: String?
        public var resume: String
        public var transcript: String?
        public var page_id: String?
        public var last_message_at: Double?
        public var slept_at: String
        public var freed_mb: Int?
        public var tty: String?
        public var tab: TabRef?
    }

    public struct TabRef: Codable, Sendable {
        public var window_slot: Int?
        public var tab: Int?
        public var pane: Int?
        public var iterm_session: String?
    }

    static func iso(_ ms: Int64) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000)).replacingOccurrences(of: "Z", with: "+00:00")
    }

    /// Écriture atomique en 600, comme `ccsleep` (le hook SessionEnd du logger la lit avant le signal).
    public func writeSleeping(_ r: SleepRecord) {
        writeAtomic(sleepingDir.appendingPathComponent("\(r.session_id).json"), try? JSONEncoder.sorted.encode(r))
    }

    public func removeSleeping(_ sessionID: String) {
        try? FileManager.default.removeItem(at: sleepingDir.appendingPathComponent("\(sessionID).json"))
    }

    public func setKeep(_ sessionID: String, title: String?, on: Bool) {
        let f = keepDir.appendingPathComponent(sessionID)
        if on {
            let body: [String: String] = ["title": title ?? "", "at": Self.iso(nowMs())]
            writeAtomic(f, try? JSONEncoder.sorted.encode(body))
        } else {
            try? FileManager.default.removeItem(at: f)
        }
    }

    /// N'écrit que si les anciens outils ont créé leur dossier : sur une autre machine, rien n'apparaît dans ~/.local/state.
    func writeAtomic(_ url: URL, _ data: Data?) {
        guard let data else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return }
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(getpid()).tmp")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        if rename(tmp.path, url.path) != 0 { try? fm.removeItem(at: tmp) }
    }
}

extension JSONEncoder {
    static var sorted: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }
}
