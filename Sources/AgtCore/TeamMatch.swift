import Foundation
import GRDB

/// Matching one of your sessions with a colleague's session. From cheapest to most expensive: the mechanical
/// signals (ticket, branch, files in common), then a shared-words score on the title, summary and tags.
/// No judgment by the model at this step.
public struct TeamMatch: Codable, Sendable, Equatable {
    /// Strongest signal: `ticket`, `branch`, `files`, `words`.
    public var kind: String
    public var score: Double
    public var mine: TeamCard
    public var other: TeamCard
    public var tickets: [String]
    public var files: [String]
    public var words: [String]
    public var sameBranch: Bool

    /// A readable line, for the report.
    public var evidence: String {
        var parts: [String] = []
        if !tickets.isEmpty { parts.append(L(format: "ticket %@", tickets.joined(separator: ", "))) }
        if sameBranch, let b = mine.branch { parts.append(L(format: "branch %@", b)) }
        if !files.isEmpty {
            parts.append(L(format: "%lld file%@ in common (%@%@)", files.count, files.count > 1 ? "s" : "",
                           files.prefix(4).joined(separator: ", "), files.count > 4 ? ", …" : ""))
        }
        if !words.isEmpty { parts.append(L(format: "words: %@", words.prefix(8).joined(separator: ", "))) }
        return parts.joined(separator: " · ")
    }
}

public enum TeamMatcher {
    /// Shared words: at least three, and at least a quarter of the union (Jaccard index).
    public static let minSharedWords = 3
    public static let minJaccard = 0.25
    /// Branches everyone shares: they say nothing about the topic.
    static let commonBranches: Set<String> = ["main", "master", "develop", "dev", "staging", "production", "prod", "release", "head", "trunk"]
    /// Files everyone touches (dependency lock files, agent instructions).
    static let commonFiles: Set<String> = ["package-lock.json", "pnpm-lock.yaml", "yarn.lock", "bun.lockb", "Package.resolved", "uv.lock",
                                           "poetry.lock", "Cargo.lock", "Gemfile.lock", "CLAUDE.md", "AGENTS.md", "CHANGELOG.md", ".gitignore"]
    static let stopwords: Set<String> = [
        // French
        "avec", "dans", "pour", "sans", "sous", "vers", "chez", "entre", "depuis", "pendant", "avant", "apres", "puis", "donc",
        "mais", "comme", "plus", "moins", "tres", "tout", "tous", "toute", "toutes", "cette", "celui", "celle", "ceux", "leur",
        "leurs", "notre", "votre", "elle", "elles", "nous", "vous", "sont", "etre", "avoir", "fait", "faire", "encore", "deja",
        "aussi", "ainsi", "alors", "quand", "quoi", "dont", "autre", "autres", "meme", "chaque", "sera", "etait", "ont",
        "session", "sessions", "travail", "ajout", "ajouter", "correction", "corriger", "mise", "jour", "etat", "actuel",
        "actuellement", "objectif", "fichier", "fichiers", "projet", "code", "claude", "reste", "cours", "suite",
        // anglais
        "with", "from", "into", "that", "this", "then", "than", "have", "been", "were", "will", "what", "when", "which",
        "about", "after", "before", "over", "some", "more", "most", "also", "only", "just", "they", "them", "their", "your",
        "update", "feature", "work", "added", "adding", "fixed", "fixes",
    ]

    /// Meaningful words of a text: lowercase, without accents, at least four letters, plural "s" removed.
    public static func words(_ text: String) -> Set<String> {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "fr_FR")).lowercased()
        var out = Set<String>()
        for raw in folded.split(whereSeparator: { !($0.isLetter || $0.isNumber) }) {
            var w = String(raw)
            guard w.count >= 4, !w.allSatisfy(\.isNumber), !stopwords.contains(w) else { continue }
            if w.count > 4, w.hasSuffix("s") { w.removeLast() }
            if !stopwords.contains(w) { out.insert(w) }
        }
        return out
    }

    static func cardWords(_ c: TeamCard) -> Set<String> {
        words([c.title ?? "", c.summary ?? "", c.tags.joined(separator: " ")].joined(separator: " "))
    }

    static func isCommonBranch(_ b: String?) -> Bool {
        guard let b, !b.isEmpty else { return true }
        return commonBranches.contains(b.lowercased())
    }

    static func isCommonFile(_ f: String) -> Bool { commonFiles.contains((f as NSString).lastPathComponent) }

    /// Matches two cards; nil if there is nothing. Only cards of the same repository are compared, except for a
    /// ClickUp ticket in common (a ClickUp ticket applies across repositories, a GitLab number does not).
    public static func match(_ mine: TeamCard, _ other: TeamCard) -> TeamMatch? {
        guard mine.person != other.person else { return nil }
        let sameRepo = mine.repo == other.repo
        let tickets = mine.tickets.filter { t in other.tickets.contains(t) && (sameRepo || t.hasPrefix("cu:")) }
        guard sameRepo || !tickets.isEmpty else { return nil }
        let sameBranch = sameRepo && !isCommonBranch(mine.branch) && mine.branch == other.branch
        let files = sameRepo ? mine.files.filter { other.files.contains($0) && !isCommonFile($0) } : []
        let a = cardWords(mine), b = cardWords(other)
        let shared = a.intersection(b)
        let jaccard = a.isEmpty || b.isEmpty ? 0 : Double(shared.count) / Double(a.union(b).count)
        let wordsHit = shared.count >= minSharedWords && jaccard >= minJaccard
        let kind: String, score: Double
        if !tickets.isEmpty { kind = "ticket"; score = 1.0 }
        else if sameBranch { kind = "branch"; score = 0.9 }
        else if !files.isEmpty { kind = "files"; score = min(0.8, 0.5 + 0.1 * Double(files.count - 1)) }
        else if wordsHit { kind = "words"; score = (jaccard * 100).rounded() / 100 }
        else { return nil }
        return TeamMatch(kind: kind, score: score, mine: mine, other: other, tickets: tickets, files: files,
                         words: shared.sorted(), sameBranch: sameBranch)
    }

    /// All pairs between your cards and your colleagues', strongest first.
    public static func matchAll(mine: [TeamCard], others: [TeamCard]) -> [TeamMatch] {
        var out: [TeamMatch] = []
        for m in mine { for o in others { if let x = match(m, o) { out.append(x) } } }
        return out.sorted { ($0.score, $0.mine.session, $0.other.key) > ($1.score, $1.mine.session, $1.other.key) }
    }
}

/// `team_matches` table: one row per pair (your session, the colleague's session), updated on each pass.
/// No hourly history: first and last time seen, the strongest signal, the latest evidence.
public enum TeamMatchStore {
    /// Matches kept for 30 days after they were last observed.
    public static let retentionMs: Int64 = 30 * 86_400_000
    static let rank = ["words": 0, "files": 1, "branch": 2, "ticket": 3]

    public static func record(_ db: Database, _ matches: [TeamMatch], now: Int64) throws {
        for m in matches {
            try db.execute(sql: """
                INSERT INTO team_matches(my_session, other_person, other_session, repo, kind, score, evidence,
                  my_title, other_name, other_title, other_branch, first_seen, last_seen)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(my_session, other_person, other_session) DO UPDATE SET
                  repo=excluded.repo, evidence=excluded.evidence, my_title=excluded.my_title, other_name=excluded.other_name,
                  other_title=excluded.other_title, other_branch=excluded.other_branch, last_seen=excluded.last_seen,
                  score=max(score, excluded.score),
                  kind=CASE WHEN \(rankSQL("excluded.kind")) > \(rankSQL("kind")) THEN excluded.kind ELSE kind END
                """, arguments: [m.mine.session, m.other.person, m.other.session, m.mine.repo, m.kind, m.score, m.evidence,
                                 m.mine.title, m.other.name, m.other.title, m.other.branch, now, now])
        }
    }

    static func rankSQL(_ col: String) -> String {
        "(CASE \(col) " + rank.map { "WHEN '\($0.key)' THEN \($0.value)" }.sorted().joined(separator: " ") + " ELSE -1 END)"
    }

    public static func prune(_ db: Database, now: Int64) throws {
        try db.execute(sql: "DELETE FROM team_matches WHERE last_seen < ?", arguments: [now - retentionMs])
    }

    /// Verdicts typed by hand: the stored ones, `none` to clear, and the French words used before v27.
    public static let verdictInput: [String: String?] = ["true": "true", "false": "false", "none": nil,
                                                         "vrai": "true", "faux": "false", "aucun": nil]

    /// The user's verdict on a pair: `true` (true duplicate), `false` (not the same topic), or nil to clear it.
    public static func setVerdict(_ db: Database, id: Int64, verdict: String?, now: Int64) throws {
        if let v = verdict, !["true", "false"].contains(v) { throw AgtError.invalid(L("verdict expected: true, false or none")) }
        try db.execute(sql: "UPDATE team_matches SET verdict=?, verdict_at=? WHERE id=?", arguments: [verdict, verdict == nil ? nil : now, id])
        if db.changesCount == 0 { throw AgtError.notFound(L(format: "match %lld unknown", id)) }
    }
}

/// Weekly report: how many pairs, which ones, and what the user said about them.
public struct TeamReport: Codable, Sendable, Equatable {
    public struct Item: Codable, Sendable, Equatable, Identifiable {
        public var id: Int64
        public var mySession: String
        public var myTitle: String?
        public var otherPerson: String
        public var otherName: String?
        public var otherSession: String
        public var otherTitle: String?
        public var otherBranch: String?
        public var repo: String?
        public var kind: String
        public var score: Double
        public var evidence: String?
        public var firstSeen: Int64
        public var lastSeen: Int64
        public var verdict: String?
    }
    public var days: Int
    public var since: Int64
    public var pairs: Int
    public var byKind: [String: Int]
    public var verdicts: [String: Int]
    public var items: [Item]

    public static func load(_ db: Database, days: Int = 7, now: Int64 = nowMs()) throws -> TeamReport {
        let since = now - Int64(days) * 86_400_000
        let items = try Row.fetchAll(db, sql: """
            SELECT * FROM team_matches WHERE last_seen >= ? ORDER BY score DESC, last_seen DESC
            """, arguments: [since]).map { r in
            Item(id: r["id"], mySession: r["my_session"], myTitle: r["my_title"], otherPerson: r["other_person"], otherName: r["other_name"],
                 otherSession: r["other_session"], otherTitle: r["other_title"], otherBranch: r["other_branch"], repo: r["repo"],
                 kind: r["kind"], score: r["score"] ?? 0, evidence: r["evidence"], firstSeen: r["first_seen"], lastSeen: r["last_seen"],
                 verdict: r["verdict"])
        }
        var byKind: [String: Int] = [:], verdicts: [String: Int] = ["true": 0, "false": 0, "none": 0]
        for i in items {
            byKind[i.kind, default: 0] += 1
            verdicts[i.verdict ?? "none", default: 0] += 1
        }
        return TeamReport(days: days, since: since, pairs: items.count, byKind: byKind, verdicts: verdicts, items: items)
    }

    public static let kindOrder = ["ticket", "branch", "files", "words"]

    /// Text shown for a match kind (the kind itself is stored).
    public static func kindLabel(_ kind: String) -> String {
        switch kind {
        case "ticket": L("ticket")
        case "branch": L("branch")
        case "files": L("files")
        case "words": L("words")
        default: kind
        }
    }

    /// Report text (CLI).
    public func render() -> [String] {
        let f = DateFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.dateFormat = "dd/MM HH:mm"
        func d(_ ms: Int64) -> String { f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000)) }
        var out = [L(format: "Team: matches over the last %lld days (since %@)", days, d(since)), ""]
        guard pairs > 0 else { return out + [L("No pairs.")] }
        let kinds = Self.kindOrder.compactMap { k in byKind[k].map { "\(Self.kindLabel(k)) \($0)" } }.joined(separator: " · ")
        out.append(L(format: "%lld pair%@: %@", pairs, pairs > 1 ? "s" : "", kinds))
        let real = verdicts["true"] ?? 0
        out.append(L(format: "Verdicts: %1$lld real duplicate%2$@, %3$lld false, %4$lld without a verdict",
                     real, real > 1 ? "s" : "", verdicts["false"] ?? 0, verdicts["none"] ?? 0))
        out.append("")
        for i in items {
            let v = i.verdict.map { " [\($0)]" } ?? ""
            out.append("#\(i.id)  \(Self.kindLabel(i.kind)) \(String(format: "%.2f", i.score))\(v)  \(i.repo ?? "")  "
                + L(format: "seen %@ → %@", d(i.firstSeen), d(i.lastSeen)))
            out.append("    \(L("me"))    \(i.mySession.prefix(8))  \(i.myTitle ?? L("(untitled)"))")
            out.append("    \(i.otherName ?? i.otherPerson)  \(i.otherSession.prefix(8))  \(i.otherTitle ?? L("(untitled)"))\(i.otherBranch.map { "  · \($0)" } ?? "")")
            if let e = i.evidence, !e.isEmpty { out.append("    \(e)") }
        }
        out.append("")
        out.append(L("Give a verdict: agco team verdict <no.> true|false"))
        return out
    }
}
