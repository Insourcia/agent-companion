import Foundation

/// opencode (https://opencode.ai) keeps its sessions in one SQLite database, not in transcript files.
/// Its session identifiers start with `ses_`, which never collides with Claude Code's UUIDs.
public enum OpenCode {
    public static let agent = "opencode"

    /// `$XDG_DATA_HOME/opencode`, otherwise `~/.local/share/opencode`. `AGT_OPENCODE_DIR` replaces it (tests).
    public static func dataDir(environment env: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let d = env["AGT_OPENCODE_DIR"], !d.isEmpty { return d }
        if let x = env["XDG_DATA_HOME"], !x.isEmpty { return (x as NSString).appendingPathComponent("opencode") }
        return (NSHomeDirectory() as NSString).appendingPathComponent(".local/share/opencode")
    }

    public static func databasePath(dataDir: String) -> String {
        (dataDir as NSString).appendingPathComponent("opencode.db")
    }

    public static func isSessionID(_ id: String) -> Bool { id.hasPrefix("ses_") }

    /// `opencode -s <id>` reopens the session; it must run in the session's folder.
    public static func resumeCommand(sessionID: String, cwd: String?) -> String {
        var cmd = ""
        if let cwd { cmd += "cd \(shellQuoted(cwd)) && " }
        return cmd + "opencode -s \(shellQuoted(sessionID))"
    }
}

public extension SessionSummary {
    /// An opencode session: listed and opened, never put to sleep nor moved.
    var isOpenCode: Bool { OpenCode.isSessionID(id) }
    /// Open, and one Agent Companion can put to sleep.
    var canSleep: Bool { state.isLive && !isOpenCode }
}
