import GRDB

/// Sessions found by a typed search, for a caller that does not hold the session list (iTerm2's toolbelt panel).
/// Same rules as the app's list: by name first (`SessionSummary.matches`), then by message (`Queries.searchSessions`).
public struct FoundSessions: Sendable {
    public struct Found: Sendable {
        public var session: SessionSummary
        /// Best message, found terms in brackets; nil when only the name matches.
        public var excerpt: String?
    }

    /// Open, then asleep, then stopped, then archived; the most recent first in each group.
    public var byName: [Found]
    /// Not found by name; by relevance.
    public var byMessage: [Found]
    /// The index refused the query (operators that do not go together): only the names were searched.
    public var invalidQuery: Bool
    public var total: Int { byName.count + byMessage.count }
}

extension Queries {
    /// Sessions whose transcripts are gone are left out: they can no longer be resumed.
    public static func findSessions(_ db: Database, query: String) throws -> FoundSessions {
        guard query.contains(where: { !$0.isWhitespace }) else { return FoundSessions(byName: [], byMessage: [], invalidQuery: false) }
        let all = try sessions(db).filter(\.state.isResumable)
        let named = all.filter { $0.matches(query) }
        let byName = [SessionFilter.Scope.live, .asleep, .stopped, .archived].flatMap { named.filter($0.contains) }

        let matches: [SessionMatch]
        var invalid = false
        do { matches = try searchSessions(db, query: query).matches } catch let e as DatabaseError where e.resultCode == .SQLITE_ERROR {
            matches = []
            invalid = true
        }
        let seen = Set(byName.map(\.id))
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let excerpts = Dictionary(matches.map { ($0.sessionID, $0.snippet) }, uniquingKeysWith: { a, _ in a })
        let byMessage = matches.compactMap { m -> FoundSessions.Found? in
            guard !seen.contains(m.sessionID), let s = byID[m.sessionID] else { return nil }
            return .init(session: s, excerpt: m.snippet)
        }
        return FoundSessions(byName: byName.map { .init(session: $0, excerpt: excerpts[$0.id]) }, byMessage: byMessage, invalidQuery: invalid)
    }
}
