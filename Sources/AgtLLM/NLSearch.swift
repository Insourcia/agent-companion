import AgtCore
import Foundation
import GRDB

/// Model-assisted search: find a session described in natural language ("the session where I was configuring
/// Reaper"). Typed as is, a sentence finds nothing in the full-text index, or only the session where it was
/// asked before. Three steps:
/// 1. the model turns the question into FTS queries (synonyms, French and English, identifiers, dates);
/// 2. the app runs them on the index (prompts and replies), drops search echoes and ranks the sessions;
/// 3. the model rereads the thirty or so candidates (summary and excerpts) and returns the most likely, with a reason.
/// With no reachable model, the search runs on the words of the question and the index ranking stays.
public struct NLSearchOptions: Sendable {
    public var project: String?
    public var profile: String?
    public var since: Int64?
    public var until: Int64?
    /// Sessions to leave out: the one the search starts from, which contains the question.
    public var exclude: [String] = []
    /// Candidates reread by the model.
    public var candidates = 30
    /// Maximum number of sessions returned.
    public var limit = 5
    public var trigger = "manual"
    /// Stop requested by the app (`search.cancel` method): the running call is killed, the next phase does not start.
    public var cancel: LLMCancel?
    public init() {}
}

public struct NLSearchHit: Codable, Sendable, Identifiable {
    public var id: String { session.id }
    public var session: SessionSummary
    /// What matches, according to the model; nil when the ranking is the index's.
    public var reason: String?
    /// The passage to open in the transcript.
    public var excerpt: SearchHit?
    /// Queries that found the session, and number of messages found.
    public var matchedQueries: Int
    public var hitCount: Int
    public var resumeCommand: String?
}

public struct NLSearchResult: Codable, Sendable {
    public var question: String
    public var queries: [String]
    public var since: Int64?
    public var until: Int64?
    public var project: String?
    /// True when the model sorted the candidates.
    public var ranked: Bool
    public var results: [NLSearchHit]
    /// Other sessions where the words appear, in index order.
    public var others: [NLSearchHit]
    /// What departed from the normal path (model unreachable, period widened…).
    public var notes: [String]
    public var runs: [Int64]
    public var candidateCount: Int
    /// Messages dropped as echoes of a previous search.
    public var echoesDropped: Int
    public var elapsedMs: Double
}

public enum NLSearch {
    static let dayFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static let todayFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.dateFormat = "yyyy-MM-dd (EEEE)"
        return f
    }()

    static func day(_ ms: Int64?) -> String {
        guard let ms else { return "?" }
        return dayFmt.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    /// Midnight (local time) of day `YYYY-MM-DD`, in milliseconds.
    static func parseDay(_ s: String?) -> Int64? {
        guard let s, let d = dayFmt.date(from: String(s.prefix(10))) else { return nil }
        return Int64(Calendar.current.startOfDay(for: d).timeIntervalSince1970 * 1000)
    }

    // MARK: Inputs of the two phases

    static func input(_ db: Database, job: LLMJob, prompt: Prompts.Prompt, maxChars: Int) throws -> LLMEngine.Input {
        let question = (job.params["question"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { throw LLMFailure(.configuration, "question attendue") }
        let today = todayFmt.string(from: Date())
        if job.params["phase"]?.stringValue == "tri" {
            let ranking = Prompts.searchRanking
            var parts = ["QUESTION\n" + question, "AUJOURD'HUI\n" + today]
            let queries = job.params["requetes"]?.stringArray ?? []
            if !queries.isEmpty { parts.append("REQUÊTES PASSÉES SUR L'INDEX\n" + queries.map { "- \($0)" }.joined(separator: "\n")) }
            let excerpts = job.params["extraits"]?.objectValue ?? [:]
            var cards: [String] = []
            var size = parts.joined().utf8.count
            var truncated = false
            for id in job.sessions {
                var c = try card(db, session: id)
                guard !c.isEmpty else { continue }
                let ex = excerpts[id]?.arrayValue ?? []
                if !ex.isEmpty {
                    c += "\nextraits :\n" + ex.enumerated().map { i, e in
                        let kind = e["kind"]?.stringValue == "prompt" ? "prompt" : "réponse"
                        return "[\(i + 1)] \(kind) · \(day(e["ts"]?.intValue)) : \(e["text"]?.stringValue ?? "")"
                    }.joined(separator: "\n")
                }
                size += c.utf8.count + 2
                if size > maxChars { truncated = true; break }
                cards.append(c)
            }
            guard !cards.isEmpty else { throw LLMFailure(.configuration, L("no candidate session")) }
            parts.append("SESSIONS CANDIDATES (\(cards.count)\(truncated ? " sur \(job.sessions.count), la liste a été coupée" : ""), dans l'ordre de l'index)\n\n"
                         + cards.joined(separator: "\n\n"))
            let kept = cards.compactMap { c in c.split(separator: "\n").first.map { String($0.dropFirst(4)) } }
            return LLMEngine.Input(system: ranking.text, user: parts.joined(separator: "\n\n"), promptVersion: ranking.version, truncated: truncated,
                                   inputMessages: nil, inputLastTs: nil, sessions: kept, wantsJSON: true)
        }
        let projects = try Row.fetchAll(db, sql: """
            SELECT p.cwd, count(s.id) AS n, max(s.last_message_at) AS last FROM projects p JOIN sessions s ON s.project_id=p.id
            WHERE s.deleted_at IS NULL GROUP BY p.id ORDER BY last DESC LIMIT 60
            """).map { "- \(($0["cwd"] as String?) ?? "?") : \(($0["n"] as Int?) ?? 0)" }
        let user = "QUESTION\n\(question)\n\nAUJOURD'HUI\n\(today)\n\nPROJETS (dossier : nombre de sessions)\n"
            + (projects.isEmpty ? "(aucun)" : projects.joined(separator: "\n"))
        return LLMEngine.Input(system: prompt.text, user: user, promptVersion: prompt.version, truncated: false,
                               inputMessages: nil, inputLastTs: nil, sessions: [], wantsJSON: true)
    }

    /// Summary of a candidate: the compact analysis summary without active time or tool counts, costly
    /// on large sessions and useless for recognizing a topic.
    static func card(_ db: Database, session id: String) throws -> String {
        guard let s = try Queries.summary(db, id: id) else { return "" }
        var out = ["### \(id)",
                   "titre : \(s.title) · projet : \(s.project ?? "—") · branche : \(s.gitBranch ?? "—")",
                   "période : \(day(s.startedAt)) → \(day(s.lastMessageAt)) · messages : \(s.messageCount) · état : \(s.state.rawValue)"]
        if let r = try TaskContext.textValue(db, session: id, field: "summary") { out.append("résumé : \(oneLine(r, max: 500))") }
        if let f = try TaskContext.prompts(db, session: id, first: true, limit: 1).first { out.append("premier prompt : \(f)") }
        if let l = try TaskContext.prompts(db, session: id, first: false, limit: 1).first { out.append("dernier prompt : \(l)") }
        return out.joined(separator: "\n")
    }

    // MARK: Parsing the replies

    /// Phase 1: at most eight distinct, non-empty queries; dates and project only if they can be parsed.
    static func parseQueries(_ o: [String: JSONValue]) throws -> JSONValue {
        var seen = Set<String>()
        let queries = (o["requetes"]?.stringArray ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert(SearchEcho.fold($0)).inserted }
            .prefix(8)
        guard !queries.isEmpty else { throw LLMFailure(.response, L("no query in the response")) }
        var out: [String: JSONValue] = ["requetes": .array(queries.map { .string($0) })]
        for k in ["depuis", "jusqu_a"] { if let v = o[k]?.stringValue, parseDay(v) != nil { out[k] = .string(String(v.prefix(10))) } }
        if let p = o["projet"]?.stringValue?.trimmingCharacters(in: .whitespaces), !p.isEmpty { out["projet"] = .string(p) }
        return .object(out)
    }

    /// Phase 2: only the sessions received are kept (a shortened id of at least 8 characters is completed),
    /// no duplicates, five at most. The designated excerpt is replaced by the message it quotes.
    static func parsePicks(_ o: [String: JSONValue], job: LLMJob, known: [String]) -> JSONValue {
        let excerpts = job.params["extraits"]?.objectValue ?? [:]
        var seen = Set<String>()
        var picks: [JSONValue] = []
        for g in o["sessions"]?.arrayValue ?? [] {
            guard let raw = g["id"]?.stringValue?.trimmingCharacters(in: .whitespaces),
                  let id = known.first(where: { $0 == raw }) ?? (raw.count >= 8 ? known.first { $0.hasPrefix(raw) } : nil),
                  seen.insert(id).inserted else { continue }
            var p: [String: JSONValue] = ["id": .string(id)]
            if let r = g["raison"]?.stringValue, !r.isEmpty { p["raison"] = .string(oneLine(r, max: 300)) }
            if let n = g["extrait"]?.intValue, let ex = excerpts[id]?.arrayValue, n >= 1, Int(n) <= ex.count {
                p["extrait"] = .int(n)
                if let uuid = ex[Int(n) - 1]["uuid"]?.stringValue { p["message"] = .string(uuid) }
            }
            picks.append(.object(p))
            if picks.count >= 5 { break }
        }
        return .object(["question": job.params["question"] ?? .null, "requetes": job.params["requetes"] ?? .array([]), "sessions": .array(picks)])
    }

    static func render(_ data: JSONValue) -> String {
        var out = ["# " + L(format: "Search: %@", data["question"]?.stringValue ?? ""), ""]
        let queries = data["requetes"]?.stringArray ?? []
        if !queries.isEmpty { out.append(L("Queries: ") + queries.map { "`\($0)`" }.joined(separator: ", ")) }
        let picks = data["sessions"]?.arrayValue ?? []
        if picks.isEmpty { out.append(""); out.append(L("No session selected.")) }
        for p in picks {
            out.append("")
            out.append("- `\(p["id"]?.stringValue ?? "?")` : \(p["raison"]?.stringValue ?? "")")
        }
        return out.joined(separator: "\n")
    }

    // MARK: Without a model

    static let stopwords: Set<String> = [
        "a", "au", "aux", "avec", "avais", "avait", "avons", "ce", "ces", "cette", "chercher", "cherche", "comment", "conversation",
        "conversations", "dans", "de", "des", "du", "elle", "en", "est", "et", "etait", "faire", "fait", "il", "j", "je", "la", "le",
        "les", "leur", "lui", "ma", "me", "mes", "moi", "mon", "ne", "nous", "on", "ou", "par", "pas", "pour", "pourrais", "qu",
        "que", "qui", "quoi", "retrouver", "retrouve", "sa", "se", "ses", "session", "sessions", "son", "sont", "sur", "ta", "te",
        "tes", "toi", "ton", "tu", "un", "une", "vous", "y", "deja", "peux", "peut", "bosse", "travaille", "travail", "parle",
        "the", "of", "to", "in", "and", "for", "with", "on", "is", "where", "that", "find",
    ]

    /// Fallback queries: each meaningful word of the question on its own, six at most. A session that contains
    /// several of them ranks higher.
    public static func fallbackQueries(_ question: String) -> [String] {
        var seen = Set<String>()
        let words = question.components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.")).inverted)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-_.")) }
            .filter { w in
                let f = SearchEcho.fold(w)
                return w.count >= 3 && !stopwords.contains(f) && seen.insert(f).inserted
            }
        return Array(words.prefix(6))
    }

    // MARK: Classement local

    struct Candidate {
        var id: String
        var summary: SessionSummary
        var matched = 0
        var hits: [(query: Int, hit: SearchHit)] = []
        var score = 0.0
    }

    /// Runs the queries on the index, drops echoes and ranks the sessions: first by the number of queries that
    /// find them, then by their number of messages found (damped), then by last activity.
    static func gather(_ db: Database, queries: [String], options o: NLSearchOptions, since: Int64?, until: Int64?, project: String?)
        throws -> (candidates: [Candidate], echoes: Int, invalid: [String]) {
        var byID: [String: Candidate] = [:]
        var invalid: [String] = []
        var opts = Queries.SearchOptions()
        opts.kinds = ["prompt", "response"]
        opts.profile = o.profile
        opts.project = o.project
        opts.since = since
        opts.until = until
        opts.limit = 1_000
        for (qi, q) in queries.enumerated() {
            let r: SearchResult
            do { r = try Queries.search(db, query: q, options: opts) } catch { invalid.append(q); continue }
            for g in r.groups where !o.exclude.contains(g.session.id) {
                var c = byID[g.session.id] ?? Candidate(id: g.session.id, summary: g.session)
                c.hits += g.hits.map { (qi, $0) }
                byID[g.session.id] = c
            }
        }
        let windows = try SearchEcho.windows(db, sessions: Array(byID.keys))
        var echoes = 0
        var out: [Candidate] = []
        for var c in byID.values {
            if let w = windows[c.id] {
                let before = c.hits.count
                c.hits.removeAll { h in h.hit.ts.map { ts in w.contains { $0.contains(ts) } } ?? false }
                echoes += before - c.hits.count
            }
            guard !c.hits.isEmpty else { continue }
            let perQuery = Dictionary(grouping: c.hits, by: { $0.query })
            c.matched = perQuery.count
            c.score = Double(c.matched) * 10 + perQuery.values.reduce(0.0) { $0 + log2(1 + Double(min($1.count, 50))) }
            if let p = project, let path = c.summary.project ?? c.summary.cwd,
               SearchEcho.fold(path).contains(SearchEcho.fold(p)) { c.score += 5 }
            out.append(c)
        }
        out.sort { a, b in a.score != b.score ? a.score > b.score : (a.summary.lastMessageAt ?? 0) > (b.summary.lastMessageAt ?? 0) }
        return (out, echoes, invalid)
    }

    /// Three excerpts at most, from different queries first (the most precise first).
    static func excerpts(_ c: Candidate, max: Int = 3) -> [SearchHit] {
        var picked: [SearchHit] = []
        var used = Set<Int>()
        for h in c.hits.sorted(by: { $0.query < $1.query }) where !used.contains(h.query) && picked.count < max {
            picked.append(h.hit); used.insert(h.query)
        }
        for h in c.hits where picked.count < max && !picked.contains(where: { $0.id == h.hit.id }) { picked.append(h.hit) }
        return picked
    }
}

extension LLMEngine {
    /// Model-assisted search (see `NLSearch`). Blocks for the duration of both calls: run it off the main thread.
    public func searchNL(_ question: String, options o: NLSearchOptions = NLSearchOptions()) throws -> NLSearchResult {
        let t0 = Date()
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { throw LLMFailure(.configuration, "question vide") }
        var notes: [String] = []
        var runs: [Int64] = []

        // 1. Queries.
        let first = try run(LLMJob(type: .search, sessions: [], trigger: o.trigger, params: ["phase": "requetes", "question": .string(q)]),
                            cancel: o.cancel)
        runs.append(first.runID)
        try o.cancel?.check()
        var queries: [String]
        var since = o.since, until = o.until
        var project: String?
        if first.ok, let out = first.output {
            queries = out["requetes"]?.stringArray ?? []
            if o.since == nil, o.until == nil {
                since = NLSearch.parseDay(out["depuis"]?.stringValue)
                // "jusqu'à" (until) is exclusive: the given day is not part of the period.
                until = NLSearch.parseDay(out["jusqu_a"]?.stringValue)
            }
            project = o.project == nil ? out["projet"]?.stringValue : nil
        } else {
            queries = NLSearch.fallbackQueries(q)
            notes.append(L(format: "The model did not answer (%@): searching the words of the question.", first.failure ?? L("unknown reason")))
        }
        guard !queries.isEmpty else { throw LLMFailure(.configuration, L("no word to search for in the question")) }

        // 2. Index local.
        var g = try db.read { try NLSearch.gather($0, queries: queries, options: o, since: since, until: until, project: project) }
        if g.candidates.isEmpty, since != nil || until != nil, o.since == nil, o.until == nil {
            notes.append(L(format: "Nothing in the period understood (%@ → %@): searching the whole database.", NLSearch.day(since), NLSearch.day(until)))
            since = nil; until = nil
            g = try db.read { try NLSearch.gather($0, queries: queries, options: o, since: nil, until: nil, project: project) }
        }
        if !g.invalid.isEmpty { notes.append(L(format: "Queries the index cannot read, ignored: %@", g.invalid.joined(separator: " · "))) }
        let pool = Array(g.candidates.prefix(o.candidates))

        func hit(_ c: NLSearch.Candidate, reason: String?, message: String?) throws -> NLSearchHit {
            let ex = NLSearch.excerpts(c)
            let excerpt = message.flatMap { m in c.hits.first { $0.hit.messageUUID == m }?.hit } ?? ex.first
            let resume = try db.read { try Queries.resumeCommand($0, summary: c.summary) }
            return NLSearchHit(session: c.summary, reason: reason, excerpt: excerpt, matchedQueries: c.matched, hitCount: c.hits.count, resumeCommand: resume)
        }
        func finish(ranked: Bool, results: [NLSearchHit]) throws -> NLSearchResult {
            let picked = Set(results.map(\.session.id))
            let others = try g.candidates.filter { !picked.contains($0.id) }.prefix(10).map { try hit($0, reason: nil, message: nil) }
            return NLSearchResult(question: q, queries: queries, since: since, until: until, project: project, ranked: ranked,
                                  results: results, others: others, notes: notes, runs: runs, candidateCount: g.candidates.count,
                                  echoesDropped: g.echoes, elapsedMs: Date().timeIntervalSince(t0) * 1000)
        }
        guard !pool.isEmpty else { return try finish(ranked: false, results: []) }

        // 3. Sorting by the model.
        var excerpts: [String: JSONValue] = [:]
        for c in pool {
            excerpts[c.id] = .array(NLSearch.excerpts(c).map { (h: SearchHit) -> JSONValue in
                let ts: JSONValue = h.ts.map { JSONValue.int($0) } ?? .null
                return .object(["uuid": .string(h.messageUUID), "kind": .string(h.kind), "ts": ts, "text": .string(oneLine(h.snippet, max: 300))])
            })
        }
        let second = try run(LLMJob(type: .search, sessions: pool.map(\.id), trigger: o.trigger,
                                    params: ["phase": "tri", "question": .string(q), "requetes": .array(queries.map { .string($0) }),
                                             "extraits": .object(excerpts)]), cancel: o.cancel)
        runs.append(second.runID)
        try o.cancel?.check()
        guard second.ok, let data = second.output else {
            notes.append(L(format: "Sorting by the model failed (%@): index ranking.", second.failure ?? L("unknown reason")))
            return try finish(ranked: false, results: try pool.prefix(o.limit).map { try hit($0, reason: nil, message: nil) })
        }
        let byID = Dictionary(uniqueKeysWithValues: pool.map { ($0.id, $0) })
        let results = try (data["sessions"]?.arrayValue ?? []).prefix(o.limit).compactMap { p -> NLSearchHit? in
            guard let id = p["id"]?.stringValue, let c = byID[id] else { return nil }
            return try hit(c, reason: p["raison"]?.stringValue, message: p["message"]?.stringValue)
        }
        if results.isEmpty { notes.append(L(format: "The model kept none of the %lld candidates: here are those where the words appear.", pool.count)) }
        return try finish(ranked: true, results: results)
    }
}
