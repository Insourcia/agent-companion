import Foundation
import GRDB

/// Rapprochement d'une de ses sessions avec la session d'un collègue. Du moins cher au plus cher : la mécanique
/// (ticket, branche, fichiers en commun), puis un score de mots partagés sur le titre, le résumé et les étiquettes.
/// Pas de jugement par le modèle à cette étape.
public struct TeamMatch: Codable, Sendable, Equatable {
    /// Signal le plus fort : `ticket`, `branche`, `fichiers`, `mots`.
    public var kind: String
    public var score: Double
    public var mine: TeamCard
    public var other: TeamCard
    public var tickets: [String]
    public var files: [String]
    public var words: [String]
    public var sameBranch: Bool

    /// Une ligne lisible, pour le bilan.
    public var evidence: String {
        var parts: [String] = []
        if !tickets.isEmpty { parts.append("ticket \(tickets.joined(separator: ", "))") }
        if sameBranch, let b = mine.branch { parts.append("branche \(b)") }
        if !files.isEmpty {
            parts.append("\(files.count) fichier\(files.count > 1 ? "s" : "") en commun (\(files.prefix(4).joined(separator: ", "))\(files.count > 4 ? ", …" : ""))")
        }
        if !words.isEmpty { parts.append("mots : \(words.prefix(8).joined(separator: ", "))") }
        return parts.joined(separator: " · ")
    }
}

public enum TeamMatcher {
    /// Mots partagés : au moins trois, et au moins un quart de l'ensemble (indice de Jaccard).
    public static let minSharedWords = 3
    public static let minJaccard = 0.25
    /// Branches que tout le monde partage : elles ne disent rien du sujet.
    static let commonBranches: Set<String> = ["main", "master", "develop", "dev", "staging", "production", "prod", "release", "head", "trunk"]
    /// Fichiers que tout le monde touche (verrous de dépendances, consignes d'agent).
    static let commonFiles: Set<String> = ["package-lock.json", "pnpm-lock.yaml", "yarn.lock", "bun.lockb", "Package.resolved", "uv.lock",
                                           "poetry.lock", "Cargo.lock", "Gemfile.lock", "CLAUDE.md", "AGENTS.md", "CHANGELOG.md", ".gitignore"]
    static let stopwords: Set<String> = [
        // français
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

    /// Mots significatifs d'un texte : minuscules, sans accents, quatre lettres au moins, pluriel en « s » retiré.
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

    /// Rapproche deux cartes ; nil s'il n'y a rien. Seules les cartes d'un même dépôt se comparent, sauf un ticket
    /// ClickUp en commun (un ticket ClickUp vaut pour tous les dépôts, un numéro GitLab non).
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
        else if sameBranch { kind = "branche"; score = 0.9 }
        else if !files.isEmpty { kind = "fichiers"; score = min(0.8, 0.5 + 0.1 * Double(files.count - 1)) }
        else if wordsHit { kind = "mots"; score = (jaccard * 100).rounded() / 100 }
        else { return nil }
        return TeamMatch(kind: kind, score: score, mine: mine, other: other, tickets: tickets, files: files,
                         words: shared.sorted(), sameBranch: sameBranch)
    }

    /// Toutes les paires entre ses cartes et celles des collègues, les plus fortes d'abord.
    public static func matchAll(mine: [TeamCard], others: [TeamCard]) -> [TeamMatch] {
        var out: [TeamMatch] = []
        for m in mine { for o in others { if let x = match(m, o) { out.append(x) } } }
        return out.sorted { ($0.score, $0.mine.session, $0.other.key) > ($1.score, $1.mine.session, $1.other.key) }
    }
}

/// Table `team_matches` : une ligne par paire (sa session, la session du collègue), mise à jour à chaque passage.
/// Pas d'historique horaire : première et dernière fois vue, le signal le plus fort, la dernière preuve.
public enum TeamMatchStore {
    /// Rapprochements gardés 30 jours après leur dernière observation.
    public static let retentionMs: Int64 = 30 * 86_400_000
    static let rank = ["mots": 0, "fichiers": 1, "branche": 2, "ticket": 3]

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

    /// Avis de l'utilisateur sur une paire : `vrai` doublon, `faux`, ou nil pour l'effacer.
    public static func setVerdict(_ db: Database, id: Int64, verdict: String?, now: Int64) throws {
        if let v = verdict, !["vrai", "faux"].contains(v) { throw AgtError.invalid("avis attendu : vrai, faux ou aucun") }
        try db.execute(sql: "UPDATE team_matches SET verdict=?, verdict_at=? WHERE id=?", arguments: [verdict, verdict == nil ? nil : now, id])
        if db.changesCount == 0 { throw AgtError.notFound("rapprochement \(id) inconnu") }
    }
}

/// Bilan de la semaine : combien de paires, lesquelles, et ce que l'utilisateur en a dit.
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
        var byKind: [String: Int] = [:], verdicts: [String: Int] = ["vrai": 0, "faux": 0, "sans_avis": 0]
        for i in items {
            byKind[i.kind, default: 0] += 1
            verdicts[i.verdict ?? "sans_avis", default: 0] += 1
        }
        return TeamReport(days: days, since: since, pairs: items.count, byKind: byKind, verdicts: verdicts, items: items)
    }

    public static let kindOrder = ["ticket", "branche", "fichiers", "mots"]

    /// Texte du bilan (CLI), en français.
    public func render() -> [String] {
        let f = DateFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.dateFormat = "dd/MM HH:mm"
        func d(_ ms: Int64) -> String { f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000)) }
        var out = ["Équipe : rapprochements des \(days) derniers jours (depuis le \(d(since)))", ""]
        guard pairs > 0 else { return out + ["Aucune paire."] }
        let kinds = Self.kindOrder.compactMap { k in byKind[k].map { "\(k) \($0)" } }.joined(separator: " · ")
        out.append("\(pairs) paire\(pairs > 1 ? "s" : "") : \(kinds)")
        out.append("Avis : \(verdicts["vrai"] ?? 0) vrai\((verdicts["vrai"] ?? 0) > 1 ? "s" : "") doublon\((verdicts["vrai"] ?? 0) > 1 ? "s" : ""), \(verdicts["faux"] ?? 0) faux, \(verdicts["sans_avis"] ?? 0) sans avis")
        out.append("")
        for i in items {
            let v = i.verdict.map { " [\($0)]" } ?? ""
            out.append("#\(i.id)  \(i.kind) \(String(format: "%.2f", i.score))\(v)  \(i.repo ?? "")  vu \(d(i.firstSeen)) → \(d(i.lastSeen))")
            out.append("    moi    \(i.mySession.prefix(8))  \(i.myTitle ?? "(sans titre)")")
            out.append("    \(i.otherName ?? i.otherPerson)  \(i.otherSession.prefix(8))  \(i.otherTitle ?? "(sans titre)")\(i.otherBranch.map { "  · \($0)" } ?? "")")
            if let e = i.evidence, !e.isEmpty { out.append("    \(e)") }
        }
        out.append("")
        out.append("Donner un avis : agco team verdict <n°> vrai|faux")
        return out
    }
}
