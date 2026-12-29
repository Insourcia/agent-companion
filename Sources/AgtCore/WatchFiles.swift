import Darwin
import Foundation

/// The running watches (`agco hook rewake`), one file per Claude Code process, named after its pid:
/// "<watch pid> <session>". Written by the watch, read by the next one and by the app, which needs to know whether a
/// session at rest can be handed something without a prompt.
public enum WatchFiles {
    public static func directory(_ paths: AgtPaths = AgtPaths()) -> URL {
        paths.supportDir.appendingPathComponent("rewake", isDirectory: true)
    }

    public static func holder(_ file: URL) -> (pid: pid_t, sid: String)? {
        guard let raw = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let parts = raw.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, let pid = pid_t(parts[0]) else { return nil }
        return (pid, parts[1])
    }

    /// A watch is alive for this session in the Claude Code process `pid`.
    public static func isListening(session: String, pid: pid_t, in directory: URL = directory()) -> Bool {
        guard let h = holder(directory.appendingPathComponent("\(pid)")), h.sid == session else { return false }
        return kill(h.pid, 0) == 0 || errno == EPERM
    }
}
