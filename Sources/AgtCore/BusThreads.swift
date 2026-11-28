import Foundation

/// Names of bus threads that are not those of a peer's session. In AgtCore because the daemon
/// creates them and the app names them on screen.
public enum BusThreads {
    /// Thread of a session on this machine writing to a peer it holds no thread with: its own
    /// tag followed by the peer's name, in letters and digits (a thread name is also a file name
    /// for the scripts). The tag alone is already the thread of its broadcasts to everyone.
    public static func own(tag: String, remote: String) -> String {
        let name = String(String.UnicodeScalarView(remote.unicodeScalars.filter { $0.isASCII && CharacterSet.alphanumerics.contains($0) }))
        return tag + (name.isEmpty ? "x" : name)
    }

    /// Tag of the session on this machine that opened `thread`, if it is a thread of its own (`own`) and not one of
    /// a peer's session.
    public static func ownTag(_ thread: String, remote: String) -> String? {
        let tag = String(thread.prefix(8))
        return thread.count > 8 && thread == own(tag: tag, remote: remote) ? tag : nil
    }
}
