import Foundation
import GRDB

/// Echoes of a session search. The session where someone asked "retrouve-moi la session où…" contains the
/// question, then the answer that cites the session found: it comes out on top of any search on the same topic
/// (seen in practice: "Restauration session CIR" ranked first for three topics that were not its own).
/// Only the messages of that turn are excluded; the rest of the session stays searchable, since the work
/// found is often resumed there.
public enum SearchEcho {
    /// Invocations of session search tools, in the raw prompt text.
    static let markers = ["/conversation-search", "agco search", "session-dedup"]

    /// "retrouve-moi la session où…", "je cherche la conversation dans laquelle…", "tu peux chercher la session
    /// qui a fait ça": a search verb, then "session" or "conversation" followed by a relative clause.
    /// "trouve pourquoi la session ne se réveille pas" does not count: no relative clause after "session".
    static let request = try! NSRegularExpression(
        pattern: #"\b(retrouv|recherch|cherch|trouv)\w*\b[^.?!\n]{0,40}\b(sessions?|conversations?)\b[^.?!\n]{0,15}\b(ou|dans|qui|quand|sur|de|d|avec|lors|pendant)\b"#,
        options: [])

    /// Does the prompt ask to find a session?
    public static func isSearchRequest(_ text: String) -> Bool {
        if markers.contains(where: { text.contains($0) }) { return true }
        let head = fold(String(text.prefix(400)))
        return request.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)) != nil
    }

    /// Lowercase without accents: the rule reads the same on "où", "ou", "Où".
    public static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr_FR"))
    }

    /// Echo windows per session: from the prompt that asks for a search up to the next prompt that does not
    /// (excluded). A request in the last prompt runs to the end of the session.
    public static func windows(_ db: Database, sessions ids: [String]) throws -> [String: [ClosedRange<Int64>]] {
        guard !ids.isEmpty else { return [:] }
        var out: [String: [ClosedRange<Int64>]] = [:]
        for chunk in stride(from: 0, to: ids.count, by: 400).map({ Array(ids[$0..<min($0 + 400, ids.count)]) }) {
            let marks = chunk.map { _ in "?" }.joined(separator: ",")
            // Dates of all prompts, without their text (the `body` column comes last: its pages are not read).
            let all = try Row.fetchAll(db, sql: """
                SELECT session_id, ts FROM search_docs WHERE kind='prompt' AND ts IS NOT NULL AND session_id IN (\(marks))
                ORDER BY session_id, ts
                """, arguments: StatementArguments(chunk))
            // A request names a session, a conversation or a search command: the index finds them without rereading
            // pasted prompts of several hundred KB. Only the beginning of those is reread.
            let named = try Row.fetchAll(db, sql: """
                SELECT d.session_id, d.ts, substr(d.body, 1, 400) AS head FROM search_fts JOIN search_docs d ON d.rowid=search_fts.rowid
                WHERE search_fts MATCH '"session"* OR "conversation"* OR "agco"' AND d.kind='prompt' AND d.ts IS NOT NULL
                  AND d.session_id IN (\(marks))
                """, arguments: StatementArguments(chunk))
            var requests = Set<String>()
            for r in named where isSearchRequest(r["head"] ?? "") { requests.insert("\(r["session_id"] as String)|\(r["ts"] as Int64)") }
            var bySession: [String: [(ts: Int64, request: Bool)]] = [:]
            for r in all {
                let sid: String = r["session_id"], ts: Int64 = r["ts"]
                bySession[sid, default: []].append((ts, requests.contains("\(sid)|\(ts)")))
            }
            for (sid, prompts) in bySession {
                var ranges: [ClosedRange<Int64>] = []
                var i = 0
                while i < prompts.count {
                    guard prompts[i].request else { i += 1; continue }
                    let start = prompts[i].ts
                    var j = i + 1
                    while j < prompts.count, prompts[j].request { j += 1 }
                    let end = j < prompts.count ? prompts[j].ts - 1 : Int64.max
                    ranges.append(start...max(start, end))
                    i = j
                }
                if !ranges.isEmpty { out[sid] = ranges }
            }
        }
        return out
    }
}
