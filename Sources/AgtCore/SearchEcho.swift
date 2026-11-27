import Foundation
import GRDB

/// Échos d'une recherche de session. La session où l'on a demandé « retrouve-moi la session où… » contient la
/// question, puis la réponse qui cite la session trouvée : elle sort en tête de toute recherche sur le même sujet
/// (vécu : « Restauration session CIR » remontait en premier pour trois sujets qui n'étaient pas le sien).
/// Seuls les messages de ce tour sont écartés ; la suite de la session reste cherchable, car on y reprend souvent
/// le travail retrouvé.
public enum SearchEcho {
    /// Invocations d'outils de recherche de session, dans le texte brut du prompt.
    static let markers = ["/conversation-search", "agco search", "session-dedup"]

    /// « retrouve-moi la session où… », « je cherche la conversation dans laquelle… », « tu peux chercher la session
    /// qui a fait ça » : un verbe de recherche, puis « session » ou « conversation » suivi d'une relative.
    /// « trouve pourquoi la session ne se réveille pas » ne compte pas : pas de relative après « session ».
    static let request = try! NSRegularExpression(
        pattern: #"\b(retrouv|recherch|cherch|trouv)\w*\b[^.?!\n]{0,40}\b(sessions?|conversations?)\b[^.?!\n]{0,15}\b(ou|dans|qui|quand|sur|de|d|avec|lors|pendant)\b"#,
        options: [])

    /// Le prompt demande-t-il de retrouver une session ?
    public static func isSearchRequest(_ text: String) -> Bool {
        if markers.contains(where: { text.contains($0) }) { return true }
        let head = fold(String(text.prefix(400)))
        return request.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)) != nil
    }

    /// Minuscules sans accents : la règle se lit sur « où », « ou », « Où ».
    public static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr_FR"))
    }

    /// Fenêtres d'écho par session : du prompt qui demande une recherche jusqu'au prompt suivant qui n'en demande pas
    /// (exclu). Une demande en dernier prompt court jusqu'à la fin de la session.
    public static func windows(_ db: Database, sessions ids: [String]) throws -> [String: [ClosedRange<Int64>]] {
        guard !ids.isEmpty else { return [:] }
        var out: [String: [ClosedRange<Int64>]] = [:]
        for chunk in stride(from: 0, to: ids.count, by: 400).map({ Array(ids[$0..<min($0 + 400, ids.count)]) }) {
            let marks = chunk.map { _ in "?" }.joined(separator: ",")
            // Les dates de tous les prompts, sans leur texte (la colonne `body` vient en dernier : ses pages ne sont pas lues).
            let all = try Row.fetchAll(db, sql: """
                SELECT session_id, ts FROM search_docs WHERE kind='prompt' AND ts IS NOT NULL AND session_id IN (\(marks))
                ORDER BY session_id, ts
                """, arguments: StatementArguments(chunk))
            // Une demande nomme une session, une conversation ou une commande de recherche : l'index les trouve sans relire
            // les prompts collés de plusieurs centaines de Ko. Seul le début de ceux-là est relu.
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
