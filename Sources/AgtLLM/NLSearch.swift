import AgtCore
import Foundation
import GRDB

/// Recherche par le modèle : retrouver une session décrite en langage naturel (« la session où je configurais
/// Reaper »). Tapée telle quelle, une phrase ne trouve rien dans l'index plein texte, ou seulement la session où on
/// l'avait déjà demandée. Trois temps :
/// 1. le modèle traduit la question en requêtes FTS (synonymes, français et anglais, identifiants, dates) ;
/// 2. l'app les passe sur l'index (prompts et réponses), écarte les échos de recherche et classe les sessions ;
/// 3. le modèle relit la trentaine de candidates (fiche et extraits) et rend les plus probables, avec une raison.
/// Sans modèle joignable, la recherche se fait sur les mots de la question et le classement reste celui de l'index.
public struct NLSearchOptions: Sendable {
    public var project: String?
    public var profile: String?
    public var since: Int64?
    public var until: Int64?
    /// Sessions à écarter : celle d'où part la recherche, qui contient la question.
    public var exclude: [String] = []
    /// Candidates relues par le modèle.
    public var candidates = 30
    /// Sessions rendues au plus.
    public var limit = 5
    public var trigger = "manuel"
    /// Arrêt demandé par l'app (méthode `search.cancel`) : l'appel en cours est tué, la phase suivante ne part pas.
    public var cancel: LLMCancel?
    public init() {}
}

public struct NLSearchHit: Codable, Sendable, Identifiable {
    public var id: String { session.id }
    public var session: SessionSummary
    /// Ce qui correspond, selon le modèle ; nil quand le classement est celui de l'index.
    public var reason: String?
    /// Le passage à ouvrir dans le transcript.
    public var excerpt: SearchHit?
    /// Requêtes qui ont trouvé la session, et nombre de messages trouvés.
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
    /// Vrai quand le modèle a trié les candidates.
    public var ranked: Bool
    public var results: [NLSearchHit]
    /// Autres sessions où les mots apparaissent, dans l'ordre de l'index.
    public var others: [NLSearchHit]
    /// Ce qui s'est écarté du chemin normal (modèle injoignable, période élargie…).
    public var notes: [String]
    public var runs: [Int64]
    public var candidateCount: Int
    /// Messages écartés comme échos d'une recherche précédente.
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

    /// Minuit (heure locale) du jour `AAAA-MM-JJ`, en millisecondes.
    static func parseDay(_ s: String?) -> Int64? {
        guard let s, let d = dayFmt.date(from: String(s.prefix(10))) else { return nil }
        return Int64(Calendar.current.startOfDay(for: d).timeIntervalSince1970 * 1000)
    }

    // MARK: Entrées des deux phases

    static func input(_ db: Database, job: LLMJob, prompt: Prompts.Prompt, maxChars: Int) throws -> LLMEngine.Input {
        let question = (job.params["question"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { throw LLMFailure(.configuration, "question attendue") }
        let today = todayFmt.string(from: Date())
        if job.params["phase"]?.stringValue == "tri" {
            let tri = Prompts.rechercheTri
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
            guard !cards.isEmpty else { throw LLMFailure(.configuration, "aucune session candidate") }
            parts.append("SESSIONS CANDIDATES (\(cards.count)\(truncated ? " sur \(job.sessions.count), la liste a été coupée" : ""), dans l'ordre de l'index)\n\n"
                         + cards.joined(separator: "\n\n"))
            let kept = cards.compactMap { c in c.split(separator: "\n").first.map { String($0.dropFirst(4)) } }
            return LLMEngine.Input(system: tri.text, user: parts.joined(separator: "\n\n"), promptVersion: tri.version, truncated: truncated,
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

    /// Fiche d'une candidate : la fiche compacte des analyses sans le temps actif ni les comptes d'outils, coûteux
    /// sur les grosses sessions et inutiles pour reconnaître un sujet.
    static func card(_ db: Database, session id: String) throws -> String {
        guard let s = try Queries.summary(db, id: id) else { return "" }
        var out = ["### \(id)",
                   "titre : \(s.title) · projet : \(s.project ?? "—") · branche : \(s.gitBranch ?? "—")",
                   "période : \(day(s.startedAt)) → \(day(s.lastMessageAt)) · messages : \(s.messageCount) · état : \(s.state.rawValue)"]
        if let r = try TaskContext.textValue(db, session: id, field: "resume") { out.append("résumé : \(oneLine(r, max: 500))") }
        if let f = try TaskContext.prompts(db, session: id, first: true, limit: 1).first { out.append("premier prompt : \(f)") }
        if let l = try TaskContext.prompts(db, session: id, first: false, limit: 1).first { out.append("dernier prompt : \(l)") }
        return out.joined(separator: "\n")
    }

    // MARK: Lecture des réponses

    /// Phase 1 : au plus huit requêtes distinctes, non vides ; dates et projet seulement s'ils sont lisibles.
    static func parseQueries(_ o: [String: JSONValue]) throws -> JSONValue {
        var seen = Set<String>()
        let queries = (o["requetes"]?.stringArray ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert(SearchEcho.fold($0)).inserted }
            .prefix(8)
        guard !queries.isEmpty else { throw LLMFailure(.reponse, "aucune requête dans la réponse") }
        var out: [String: JSONValue] = ["requetes": .array(queries.map { .string($0) })]
        for k in ["depuis", "jusqu_a"] { if let v = o[k]?.stringValue, parseDay(v) != nil { out[k] = .string(String(v.prefix(10))) } }
        if let p = o["projet"]?.stringValue?.trimmingCharacters(in: .whitespaces), !p.isEmpty { out["projet"] = .string(p) }
        return .object(out)
    }

    /// Phase 2 : seules les sessions reçues sont gardées (un identifiant abrégé d'au moins 8 caractères est complété),
    /// sans doublon, cinq au plus. L'extrait désigné est remplacé par le message qu'il cite.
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
        var out = ["# Recherche : \(data["question"]?.stringValue ?? "")", ""]
        let queries = data["requetes"]?.stringArray ?? []
        if !queries.isEmpty { out.append("Requêtes : " + queries.map { "`\($0)`" }.joined(separator: ", ")) }
        let picks = data["sessions"]?.arrayValue ?? []
        if picks.isEmpty { out.append(""); out.append("Aucune session retenue.") }
        for p in picks {
            out.append("")
            out.append("- `\(p["id"]?.stringValue ?? "?")` : \(p["raison"]?.stringValue ?? "")")
        }
        return out.joined(separator: "\n")
    }

    // MARK: Sans modèle

    static let stopwords: Set<String> = [
        "a", "au", "aux", "avec", "avais", "avait", "avons", "ce", "ces", "cette", "chercher", "cherche", "comment", "conversation",
        "conversations", "dans", "de", "des", "du", "elle", "en", "est", "et", "etait", "faire", "fait", "il", "j", "je", "la", "le",
        "les", "leur", "lui", "ma", "me", "mes", "moi", "mon", "ne", "nous", "on", "ou", "par", "pas", "pour", "pourrais", "qu",
        "que", "qui", "quoi", "retrouver", "retrouve", "sa", "se", "ses", "session", "sessions", "son", "sont", "sur", "ta", "te",
        "tes", "toi", "ton", "tu", "un", "une", "vous", "y", "deja", "peux", "peut", "bosse", "travaille", "travail", "parle",
        "the", "of", "to", "in", "and", "for", "with", "on", "is", "where", "that", "find",
    ]

    /// Requêtes de repli : chaque mot significatif de la question seul, six au plus. Une session qui en contient
    /// plusieurs passe devant.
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

    /// Passe les requêtes sur l'index, écarte les échos et classe les sessions : d'abord le nombre de requêtes qui les
    /// trouvent, puis leur nombre de messages trouvés (amorti), puis la dernière activité.
    static func gather(_ db: Database, queries: [String], options o: NLSearchOptions, since: Int64?, until: Int64?, project: String?)
        throws -> (candidates: [Candidate], echoes: Int, invalid: [String]) {
        var byID: [String: Candidate] = [:]
        var invalid: [String] = []
        var opts = Queries.SearchOptions()
        opts.kinds = ["prompt", "reponse"]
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

    /// Trois extraits au plus, de requêtes différentes d'abord (la plus précise en premier).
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
    /// Recherche par le modèle (voir `NLSearch`). Bloque le temps des deux appels : à lancer hors du fil principal.
    public func searchNL(_ question: String, options o: NLSearchOptions = NLSearchOptions()) throws -> NLSearchResult {
        let t0 = Date()
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { throw LLMFailure(.configuration, "question vide") }
        var notes: [String] = []
        var runs: [Int64] = []

        // 1. Requêtes.
        let first = try run(LLMJob(type: .recherche, sessions: [], trigger: o.trigger, params: ["phase": "requetes", "question": .string(q)]),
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
                // « jusqu'à » est exclu : le jour donné ne fait pas partie de la période.
                until = NLSearch.parseDay(out["jusqu_a"]?.stringValue)
            }
            project = o.project == nil ? out["projet"]?.stringValue : nil
        } else {
            queries = NLSearch.fallbackQueries(q)
            notes.append("Le modèle n'a pas répondu (\(first.failure ?? "raison inconnue")) : recherche sur les mots de la question.")
        }
        guard !queries.isEmpty else { throw LLMFailure(.configuration, "aucun mot à chercher dans la question") }

        // 2. Index local.
        var g = try db.read { try NLSearch.gather($0, queries: queries, options: o, since: since, until: until, project: project) }
        if g.candidates.isEmpty, since != nil || until != nil, o.since == nil, o.until == nil {
            notes.append("Rien dans la période comprise (\(NLSearch.day(since)) → \(NLSearch.day(until))) : recherche sur toute la base.")
            since = nil; until = nil
            g = try db.read { try NLSearch.gather($0, queries: queries, options: o, since: nil, until: nil, project: project) }
        }
        if !g.invalid.isEmpty { notes.append("Requêtes illisibles par l'index, ignorées : \(g.invalid.joined(separator: " · "))") }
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

        // 3. Tri par le modèle.
        var excerpts: [String: JSONValue] = [:]
        for c in pool {
            excerpts[c.id] = .array(NLSearch.excerpts(c).map { (h: SearchHit) -> JSONValue in
                let ts: JSONValue = h.ts.map { JSONValue.int($0) } ?? .null
                return .object(["uuid": .string(h.messageUUID), "kind": .string(h.kind), "ts": ts, "text": .string(oneLine(h.snippet, max: 300))])
            })
        }
        let second = try run(LLMJob(type: .recherche, sessions: pool.map(\.id), trigger: o.trigger,
                                    params: ["phase": "tri", "question": .string(q), "requetes": .array(queries.map { .string($0) }),
                                             "extraits": .object(excerpts)]), cancel: o.cancel)
        runs.append(second.runID)
        try o.cancel?.check()
        guard second.ok, let data = second.output else {
            notes.append("Le tri par le modèle a échoué (\(second.failure ?? "raison inconnue")) : classement de l'index.")
            return try finish(ranked: false, results: try pool.prefix(o.limit).map { try hit($0, reason: nil, message: nil) })
        }
        let byID = Dictionary(uniqueKeysWithValues: pool.map { ($0.id, $0) })
        let results = try (data["sessions"]?.arrayValue ?? []).prefix(o.limit).compactMap { p -> NLSearchHit? in
            guard let id = p["id"]?.stringValue, let c = byID[id] else { return nil }
            return try hit(c, reason: p["raison"]?.stringValue, message: p["message"]?.stringValue)
        }
        if results.isEmpty { notes.append("Le modèle n'a retenu aucune des \(pool.count) candidates : voici celles où les mots apparaissent.") }
        return try finish(ranked: true, results: results)
    }
}
