import Foundation

/// Names of bus threads that are not those of a peer's session. In AgtCore because the daemon
/// creates them and the app names them on screen.
public enum BusThreads {
    nonisolated(unsafe) private static let opening = try! NSRegularExpression(
        pattern: #"^\s*(?:(?:re\b\s*:?|↩|[,/]|\[fil\s+#?[0-9a-f]{8}\]|[\w.@-]*#[0-9a-f]{8}\b|\[[^\]\s]{1,24}\])\s*)+"#,
        options: [.caseInsensitive])
    nonisolated(unsafe) private static let citation = try! NSRegularExpression(pattern: #"(?:#|\bfil\s+#?)([0-9a-f]{8})\b"#)

    /// Sessions a text cites at its very opening, the way agents say what they reply to since the format has no
    /// field for it: `Re #xxxxxxxx`, `↩ name#xxxxxxxx`, `[fil xxxxxxxx]`, possibly with a tag such as `[info]`.
    /// A citation further on is a mention, not an anchor (seen on 2026-11-29: a reply opening with
    /// `Re #30a5b17c` that went on to discuss threads #b430d337 and #663a9a84 was filed in #663a9a84).
    public static func openingCitations(_ text: String) -> [String] {
        let full = text as NSString
        guard let m = opening.firstMatch(in: text, range: NSRange(location: 0, length: min(full.length, 300))) else { return [] }
        let head = full.substring(with: m.range) as NSString
        return citation.matches(in: head as String, range: NSRange(location: 0, length: head.length)).map { head.substring(with: $0.range(at: 1)) }
    }

    /// The one tag a text cites anywhere, when it cites exactly one (`Réponse de Victor au fil #21780b38 : …`). A text
    /// citing several is a discussion of threads, not a reply to one, so it names nobody (incident of 2026-11-29 above).
    /// Seen on 2026-12-12: a peer agent answered thread #21780b38 by opening a new thread that cited it mid-sentence;
    /// with no opening citation, the word vote gave it to another session sharing "cold email" in its title.
    public static func soleCitation(_ text: String) -> String? {
        let full = text as NSString
        let tags = Set(citation.matches(in: text, range: NSRange(location: 0, length: full.length)).map { full.substring(with: $0.range(at: 1)).lowercased() })
        return tags.count == 1 ? tags.first : nil
    }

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

    /// Whether this Mac asked something in a thread and the correspondent wrote nothing in it, as an SQL condition on a
    /// `bus_threads` row. A thread that only holds messages calling for no reply is not waiting for one.
    public static func unansweredSQL(_ t: String) -> String {
        let messages = "SELECT 1 FROM bus_messages m WHERE m.bus_id=\(t).bus_id AND m.thread=\(t).thread"
        return """
            (\(t).remote <> 'all' AND EXISTS(\(messages) AND NOT \(RoomInbox.callsForNoReplySQL("m.text")))
             AND NOT EXISTS(\(messages) AND (m.sender = \(t).remote OR m.sender LIKE \(t).remote || '@%' OR m.sender LIKE \(t).remote || '#%')))
            """
    }

    /// The bus format carries no thread: the receiving Mac files a message in the thread of the session that sent it.
    /// A reply in a thread another session opened (the peer's, or another session of this Mac) therefore lands, on the
    /// other side, in the sending session's thread, whatever its subject (seen on 2026-11-29: a reply in the
    /// Crawler thread filed with the wake tests on the other Mac). This text opens with `Re #<tag of the session that
    /// opened the thread>`, which the receiving Mac reads to file it in that thread, and which every version already
    /// reads to hand the message to that session. A message that calls for no reply keeps its marker first
    /// (`[info] Re #<tag> …`): versions up to 0.5.83 look for it there and nowhere else.
    public static func citingThread(_ text: String, thread: String?, to: String, sessionTag: String?) -> String {
        guard let thread, !thread.isEmpty, to != "all" else { return text }
        let anchor: String
        if let tag = ownTag(thread, remote: to) { anchor = tag }
        else if thread.range(of: "^[0-9a-f]{8}$", options: .regularExpression) != nil { anchor = thread }
        else { return text }
        guard anchor != sessionTag, !text.prefix(300).contains("#\(anchor)") else { return text }
        let marker = RoomInbox.infoMarker
        return text.hasPrefix(marker) ? "\(marker) Re #\(anchor)" + text.dropFirst(marker.count) : "Re #\(anchor) " + text
    }
}
