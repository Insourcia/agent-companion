import CryptoKit
import Foundation
import GRDB

/// Équipe, étape 1 « observer » : une carte
/// par session vivante des dépôts suivis part dans un seau clé-valeur du bus d'équipe ; chaque Mac rapproche les
/// cartes des collègues de ses propres sessions et note les rapprochements, sans rien afficher.
///
/// La carte ne porte que ce que l'équipe a accepté de partager : dépôt (URL du remote normalisée), branche, titre,
/// résumé de deux phrases, étiquettes, fichiers modifiés (relatifs au dépôt), ticket, état. Jamais de transcript :
/// pas de prompt, pas de sortie d'outil. Les textes passent par `Outbound.clean` (blocs privés et système retirés, secrets masqués).
public struct TeamSettings: Codable, Sendable, Equatable {
    /// Désactivé par défaut : rien ne part tant que ce réglage n'est pas mis.
    public var enabled = false
    /// Nom montré aux collègues.
    public var name = ""
    /// Règles de dépôts ajoutées sur ce Mac (`TeamRules` : URL de dépôt ou espace de noms), en plus de celles de
    /// l'espace (`TeamSpace.repos`). Avant les espaces, c'était la seule liste ; elle reste valable telle quelle.
    public var repos: [String] = []
    /// Bus qui porte le seau (`equipe`, `local`…). Vide : le premier bus d'équipe activé.
    public var bus: String?
    /// Sessions « discrètes » : leur carte n'est pas publiée et elles ne sont pas rapprochées.
    public var discreet: [String] = []

    public init() {}

    public static let enabledKey = "team.enabled", nameKey = "team.name", reposKey = "team.repos"
    public static let busKey = "team.bus", discreetKey = "team.discreet"

    /// Lit les réglages `team.*` (valeurs JSON de la table `settings`, comme les autres réglages).
    public static func load(_ db: Database) throws -> TeamSettings {
        var s = TeamSettings()
        func value<T: Decodable>(_ key: String, _ t: T.Type) throws -> T? {
            guard let raw = try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key=?", arguments: [key]) else { return nil }
            return try? JSONDecoder().decode(T.self, from: Data(raw.utf8))
        }
        s.enabled = try value(enabledKey, Bool.self) ?? false
        s.name = try value(nameKey, String.self) ?? ""
        s.repos = (try value(reposKey, [String].self) ?? []).compactMap(TeamRepo.normalize)
        s.bus = try value(busKey, String.self).flatMap { $0.isEmpty ? nil : $0 }
        s.discreet = try value(discreetKey, [String].self) ?? []
        return s
    }
}

/// Avancement d'une liste de tâches sur une carte d'équipe : des compteurs et la tâche en cours, pas la liste.
public struct TeamTasks: Codable, Sendable, Equatable {
    public var done: Int
    public var total: Int
    public var current: String?
    public init(done: Int, total: Int, current: String?) { self.done = done; self.total = total; self.current = current }
}

/// Carte d'une session, telle qu'elle est écrite dans le seau sous la clé `<personne>.<session>`.
public struct TeamCard: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public var v: Int
    /// Identité sur le bus (`BUS_ID`), en clé de seau : c'est aussi ce qui reconnaît ses propres cartes.
    public var person: String
    /// Nom affiché (réglage `team.name`).
    public var name: String
    public var session: String
    /// URL du remote normalisée (`gitlab.com/acme/app`).
    public var repo: String
    public var branch: String?
    public var title: String?
    public var summary: String?
    public var tags: [String]
    /// Fichiers modifiés ou écrits, relatifs au dépôt, les plus récents d'abord.
    public var files: [String]
    /// `cu:<id>` (ClickUp), `mr:<n>`, `issue:<n>` (GitLab, propres au dépôt).
    public var tickets: [String]
    /// `vivante`, `inactive`, `endormie`, `arretee`.
    public var state: String
    /// Dernière activité, arrondie aux cinq minutes : l'état présent, pas un relevé d'heures.
    public var lastActivity: Int64?
    public var updatedAt: Int64
    /// Avancement de la liste de tâches native (« 3/7 faites, en cours : X »). Champ facultatif : une carte d'une
    /// version de l'app qui ne le connaît pas se lit toujours, et l'inverse.
    public var tasks: TeamTasks?

    public init(v: Int = TeamCard.currentVersion, person: String, name: String, session: String, repo: String, branch: String?,
                title: String?, summary: String?, tags: [String], files: [String], tickets: [String], state: String,
                lastActivity: Int64?, updatedAt: Int64, tasks: TeamTasks? = nil) {
        self.v = v; self.person = person; self.name = name; self.session = session; self.repo = repo; self.branch = branch
        self.title = title; self.summary = summary; self.tags = tags; self.files = files; self.tickets = tickets
        self.state = state; self.lastActivity = lastActivity; self.updatedAt = updatedAt; self.tasks = tasks
    }

    public var key: String { Self.key(person: person, session: session) }

    /// Clé du seau : `<personne>.<session>`, réduite aux caractères qu'accepte JetStream KV.
    public static func key(person: String, session: String) -> String {
        "\(keyPart(person)).\(keyPart(session))"
    }

    /// Accents retirés (`Élodie` → `elodie`), et jamais de `_` en tête : ce préfixe est réservé aux clés de
    /// l'espace (`TeamKeys`), une carte dont la clé commencerait par `_` serait ignorée de tous.
    public static func keyPart(_ s: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789_-")
        let folded = s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX")).lowercased()
        let out = String(folded.map { allowed.contains($0) ? $0 : "_" })
        if out.isEmpty { return "m" }
        return out.hasPrefix("_") ? "m" + out : out
    }

    /// Empreinte de ce qui mérite une nouvelle publication : la date de mise à jour et la dernière activité
    /// en sont exclues, sinon une session active republierait à chaque minute pour rien.
    public var contentHash: String {
        var c = self
        c.updatedAt = 0
        c.lastActivity = nil
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        let data = (try? e.encode(c)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }

    /// Carte lue dans le seau ; nil si elle n'est pas d'un format connu (version future, valeur étrangère).
    public static func decode(_ text: String) -> TeamCard? {
        guard let c = try? JSONDecoder().decode(TeamCard.self, from: Data(text.utf8)), c.v == currentVersion, !c.session.isEmpty else { return nil }
        return c
    }
}

/// Dépôt d'une session : racine locale (pour rendre les chemins relatifs), remote normalisé, branche courante,
/// et les worktrees liés du dépôt (une session lancée dans un dossier modifie souvent les fichiers d'un autre worktree).
public struct TeamRepoInfo: Sendable, Equatable {
    public var root: String
    public var remote: String
    public var branch: String?
    public var worktrees: [TeamWorktree]
    public init(root: String, remote: String, branch: String?, worktrees: [TeamWorktree] = []) {
        self.root = root; self.remote = remote; self.branch = branch; self.worktrees = worktrees
    }

    /// Worktree lié qui contient ce fichier (le plus profond), ou nil.
    public func worktree(of path: String) -> TeamWorktree? {
        worktrees.filter { path.hasPrefix(Self.slash($0.path)) }.max { $0.path.count < $1.path.count }
    }

    /// Chemin relatif au worktree du fichier s'il en a un, sinon à la racine ; nil hors du dépôt.
    public func relative(_ path: String) -> String? {
        if let w = worktree(of: path), w.path != root, let rel = TeamRepo.relative(path, root: w.path) { return rel }
        return TeamRepo.relative(path, root: root)
    }

    static func slash(_ p: String) -> String { p.hasSuffix("/") ? p : p + "/" }
}

/// Worktree d'un dépôt (`worktree list --porcelain`) : son dossier et sa branche (nil si détaché).
public struct TeamWorktree: Sendable, Equatable {
    public var path: String
    public var branch: String?
    public init(path: String, branch: String?) { self.path = path; self.branch = branch }

    /// Lit la sortie de `worktree list --porcelain`. L'entrée du dépôt nu lui-même (`bare`) n'est pas un worktree.
    public static func parse(_ porcelain: String) -> [TeamWorktree] {
        var out: [TeamWorktree] = []
        for block in porcelain.components(separatedBy: "\n\n") {
            var path: String?, branch: String?, bare = false
            for line in block.split(separator: "\n") {
                if line.hasPrefix("worktree ") {
                    path = String(line.dropFirst(9))
                } else if line.hasPrefix("branch ") {
                    let ref = String(line.dropFirst(7))
                    branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst(11)) : ref
                } else if line == "bare" {
                    bare = true
                }
            }
            if let path, !bare { out.append(TeamWorktree(path: path, branch: branch)) }
        }
        return out
    }
}

public enum TeamRepo {
    /// URL de remote ramenée à `hôte/chemin`, sans schéma, identifiants, port, `.git` ni casse sur l'hôte :
    /// `git@gitlab.com:acme/app.git` et `https://jeton@gitlab.com/acme/app` donnent `gitlab.com/acme/app`.
    public static func normalize(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        var host = "", path = ""
        if let r = s.range(of: "://") {
            s = String(s[r.upperBound...])
            let slash = s.firstIndex(of: "/") ?? s.endIndex
            host = String(s[..<slash])
            path = String(s[slash...])
        } else if let colon = s.firstIndex(of: ":"), !s[..<colon].contains("/") {
            // Forme scp : `git@hôte:chemin`.
            host = String(s[..<colon])
            path = String(s[s.index(after: colon)...])
        } else {
            // Déjà normalisée (`hôte/chemin`), ou chemin local : gardée telle quelle si elle a un hôte.
            let parts = s.split(separator: "/", maxSplits: 1)
            guard parts.count == 2, parts[0].contains(".") else { return nil }
            host = String(parts[0]); path = "/" + parts[1]
        }
        if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
        if let colon = host.firstIndex(of: ":") { host = String(host[..<colon]) }
        host = host.lowercased()
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix(".git") { path.removeLast(4) }
        while path.hasPrefix("/") { path.removeFirst() }
        guard !host.isEmpty, !path.isEmpty else { return nil }
        return "\(host)/\(path)"
    }

    /// Chemin relatif au dépôt, ou nil hors du dépôt (un fichier hors dépôt ne quitte pas le Mac).
    /// Un fichier d'un worktree de Claude Code (`.claude/worktrees/<nom>/…`) est ramené à son chemin dans le dépôt.
    public static func relative(_ path: String, root: String) -> String? {
        let r = root.hasSuffix("/") ? String(root.dropLast()) : root
        guard !r.isEmpty, path.hasPrefix(r + "/") else { return nil }
        var rel = String(path.dropFirst(r.count + 1))
        if let m = rel.range(of: #"^\.claude/worktrees/[^/]+/"#, options: .regularExpression) { rel.removeSubrange(m) }
        return rel.isEmpty ? nil : rel
    }
}

public enum TeamTickets {
    nonisolated(unsafe) private static let patterns: [(NSRegularExpression, String)] = [
        (try! NSRegularExpression(pattern: #"app\.clickup\.com/t/(?:\d+/)?([a-z0-9]{6,})"#, options: [.caseInsensitive]), "cu"),
        (try! NSRegularExpression(pattern: #"\bCU-([a-z0-9]{6,})\b"#, options: [.caseInsensitive]), "cu"),
        (try! NSRegularExpression(pattern: #"/-/merge_requests/(\d+)"#), "mr"),
        (try! NSRegularExpression(pattern: #"/-/issues/(\d+)"#), "issue"),
    ]
    /// Branche créée depuis un ticket GitLab : `123-titre` ou `feat/123-titre`.
    nonisolated(unsafe) private static let issueBranch = try! NSRegularExpression(pattern: #"(?:^|/)(\d{1,6})-[a-z]"#, options: [.caseInsensitive])

    /// Tickets repérés dans la branche et le premier prompt. Le prompt n'est lu que pour ça : il ne part pas.
    public static func extract(branch: String?, prompt: String?) -> [String] {
        var out: [String] = []
        func add(_ t: String) { if !out.contains(t) { out.append(t) } }
        for text in [branch, prompt].compactMap({ $0 }) {
            let ns = text as NSString
            for (re, kind) in patterns {
                for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                    add("\(kind):\(ns.substring(with: m.range(at: 1)).lowercased())")
                }
            }
        }
        if let b = branch {
            let ns = b as NSString
            if let m = issueBranch.firstMatch(in: b, range: NSRange(location: 0, length: ns.length)) { add("issue:\(ns.substring(with: m.range(at: 1)))") }
        }
        return Array(out.prefix(5))
    }
}

/// Ce qu'il faut d'une session pour bâtir sa carte, tiré de la base.
public struct TeamCardInput: Sendable, Equatable {
    public var session: String
    public var title: String?
    public var titleOrigin: TextOrigin
    public var state: SessionState
    public var lastMessageAt: Int64?
    public var sleptAt: Int64?
    public var deleted: Bool
    public var gitBranch: String?
    public var firstPrompt: String?
    public var summary: String?
    public var tags: String?
    /// Fichiers modifiés ou écrits (chemins absolus), les plus récents d'abord.
    public var files: [String]
    /// Liste de tâches native de la session.
    public var tasks: TaskListSummary? = nil
    /// Dossier du processus vivant d'abord, sinon celui de la session, sinon celui du projet.
    public var cwd: String?
    /// Les autres dossiers connus de la session, essayés si `cwd` n'est pas dans un dépôt.
    public var fallbackCwds: [String]

    public init(session: String, title: String?, titleOrigin: TextOrigin, state: SessionState, lastMessageAt: Int64?, sleptAt: Int64?,
                deleted: Bool = false, gitBranch: String?, firstPrompt: String?, summary: String?, tags: String?, files: [String], cwd: String?,
                fallbackCwds: [String] = []) {
        self.session = session; self.title = title; self.titleOrigin = titleOrigin; self.state = state; self.lastMessageAt = lastMessageAt
        self.sleptAt = sleptAt; self.deleted = deleted; self.gitBranch = gitBranch; self.firstPrompt = firstPrompt; self.summary = summary
        self.tags = tags; self.files = files; self.cwd = cwd; self.fallbackCwds = fallbackCwds
    }

    /// Dossiers à essayer pour trouver le dépôt, dans l'ordre, sans doublon.
    public var cwds: [String] {
        var out: [String] = []
        for c in [cwd].compactMap({ $0 }) + fallbackCwds where !c.isEmpty && !out.contains(c) { out.append(c) }
        return out
    }
}

public enum TeamCards {
    /// Une session arrêtée ou endormie garde sa carte tant que sa dernière activité (ou son endormissement)
    /// date de moins de 12 h : c'est le « récemment ». Au-delà, la carte est retirée du seau.
    public static let recentMs: Int64 = 12 * 3_600_000
    /// TTL du seau : une carte que plus personne ne rafraîchit (démon arrêté, Mac éteint) disparaît seule.
    public static let bucketTTLHours = 72
    /// Republication d'une carte inchangée, pour qu'elle reste loin du TTL et que l'état reste juste.
    public static let refreshMs: Int64 = 6 * 3_600_000
    /// Au plus une publication par minute et par session.
    public static let minIntervalMs: Int64 = 60_000
    /// Carte d'un collègue ignorée si elle n'a pas été republiée depuis 12 h (son démon ne tourne plus).
    public static let staleMs: Int64 = 12 * 3_600_000
    static let maxFiles = 40, maxTags = 6, maxSummary = 320, maxTitle = 160

    /// La carte de cette session doit-elle être dans le seau ?
    public static func eligible(_ i: TeamCardInput, now: Int64) -> Bool {
        if i.deleted || i.state == .archivee { return false }
        if i.state.isLive { return true }
        let last = max(i.lastMessageAt ?? 0, i.sleptAt ?? 0)
        return last >= now - recentMs
    }

    /// Les deux premières phrases, coupées à `maxSummary` caractères.
    public static func twoSentences(_ text: String) -> String {
        let t = oneLine(text, max: 2_000)
        var out = "", count = 0
        var i = t.startIndex
        while i < t.endIndex {
            let c = t[i]
            out.append(c)
            let next = t.index(after: i)
            if ".!?".contains(c), next == t.endIndex || t[next] == " " {
                count += 1
                if count == 2 { break }
            }
            i = next
        }
        out = out.trimmingCharacters(in: .whitespaces)
        if out.count > maxSummary { out = String(out.prefix(maxSummary - 1)) + "…" }
        return out
    }

    /// Bâtit la carte. Le titre tiré du premier prompt n'est pas repris (c'est du transcript), seulement un titre
    /// donné par l'utilisateur, par Claude Code ou par l'app.
    public static func build(_ i: TeamCardInput, repo: TeamRepoInfo, person: String, name: String, now: Int64,
                             home: String = NSHomeDirectory()) -> TeamCard {
        func clean(_ s: String?, max: Int) -> String? {
            guard let s else { return nil }
            let r = oneLine(Outbound.clean(s, home: home), max: max)
            return r.isEmpty ? nil : r
        }
        let title = [.utilisateur, .claude, .genere].contains(i.titleOrigin) ? clean(i.title, max: maxTitle) : nil
        let summary = i.summary.map { twoSentences(Outbound.clean($0, home: home)) }.flatMap { $0.isEmpty ? nil : $0 }
        let tags = (i.tags ?? "").split(separator: ",").map { Outbound.clean($0.trimmingCharacters(in: .whitespaces).lowercased(), home: home) }
            .filter { !$0.isEmpty }
        var files: [String] = []
        for f in i.files {
            guard let rel = repo.relative(f) else { continue }
            let r = Outbound.clean(rel, home: home)
            if r.count <= 200, !files.contains(r) { files.append(r) }
            if files.count == maxFiles { break }
        }
        // Branche : celle du worktree lié où la session a modifié un fichier en dernier (une session lancée à la
        // racine d'un dépôt nu travaille dans un de ses worktrees), sinon celle que Claude Code a notée, sinon celle
        // du dossier.
        let worktreeBranch = i.files.lazy.compactMap { repo.worktree(of: $0) }.first.flatMap { $0.path == repo.root ? nil : $0.branch }
        let noted = i.gitBranch?.isEmpty == false ? i.gitBranch : nil
        let branch = (worktreeBranch ?? noted ?? repo.branch).map { Outbound.clean($0, home: home) }
        let tickets = TeamTickets.extract(branch: branch, prompt: i.firstPrompt.map(Outbound.stripTags))
        let last = i.lastMessageAt.map { $0 - $0 % 300_000 }
        return TeamCard(person: TeamCard.keyPart(person), name: oneLine(name.isEmpty ? person : name, max: 60), session: i.session,
                        repo: repo.remote, branch: branch, title: title, summary: summary, tags: Array(tags.prefix(maxTags)),
                        files: files, tickets: tickets, state: i.state.rawValue, lastActivity: last, updatedAt: now,
                        tasks: i.tasks.map { TeamTasks(done: $0.done, total: $0.total, current: clean($0.current, max: maxTitle)) })
    }

    /// Sessions qui ont ou pourraient avoir une carte : vivantes, ou actives ces dernières `recentMs`,
    /// plus celles déjà publiées (pour retirer leur carte quand elles cessent d'être éligibles).
    public static func inputs(_ db: Database, now: Int64, alsoSessions: [String] = []) throws -> [TeamCardInput] {
        var ids = try String.fetchAll(db, sql: """
            SELECT s.id FROM sessions s
            LEFT JOIN sleep_states ss ON ss.session_id=s.id
            WHERE s.deleted_at IS NULL AND (
              EXISTS(SELECT 1 FROM live_processes l WHERE l.session_id=s.id)
              OR s.last_message_at >= ? OR ss.slept_at >= ?)
            """, arguments: [now - recentMs, now - recentMs])
        for id in alsoSessions where !ids.contains(id) { ids.append(id) }
        var out: [TeamCardInput] = []
        for id in ids {
            guard let s = try Queries.summary(db, id: id) else {
                out.append(TeamCardInput(session: id, title: nil, titleOrigin: .aucun, state: .archivee, lastMessageAt: nil, sleptAt: nil,
                                         deleted: true, gitBranch: nil, firstPrompt: nil, summary: nil, tags: nil, files: [], cwd: nil))
                continue
            }
            let row = try Row.fetchOne(db, sql: """
                SELECT s.deleted_at, s.first_prompt, p.cwd AS project_cwd,
                  (SELECT cwd FROM live_processes WHERE session_id=s.id LIMIT 1) AS live_cwd
                FROM sessions s LEFT JOIN projects p ON p.id=s.project_id WHERE s.id=?
                """, arguments: [id])
            let files = try String.fetchAll(db, sql: """
                SELECT path FROM files_touched WHERE session_id=? AND op IN ('modification','ecriture')
                GROUP BY path ORDER BY max(last_at) DESC LIMIT 80
                """, arguments: [id])
            let summary = try String.fetchOne(db, sql: "SELECT COALESCE(user_value, generated_value) FROM text_fields WHERE session_id=? AND field='resume'", arguments: [id])
            let tags = try String.fetchOne(db, sql: "SELECT COALESCE(user_value, generated_value) FROM text_fields WHERE session_id=? AND field='etiquettes'", arguments: [id])
            // Le dossier du processus vivant d'abord : celui noté pour la session peut être un worktree supprimé depuis.
            let cwds = [row?["live_cwd"] as String?, s.cwd, row?["project_cwd"] as String?].compactMap { $0 }
            var input = TeamCardInput(session: id, title: s.title, titleOrigin: s.titleOrigin, state: s.state, lastMessageAt: s.lastMessageAt,
                                      sleptAt: s.sleptAt, deleted: (row?["deleted_at"] as Int64?) != nil, gitBranch: s.gitBranch,
                                      firstPrompt: row?["first_prompt"], summary: summary, tags: tags, files: files, cwd: cwds.first,
                                      fallbackCwds: Array(cwds.dropFirst()))
            input.tasks = try Queries.tasks(db, session: id)
            out.append(input)
        }
        return out
    }
}

/// Décision de publication d'une carte, d'après ce qui a déjà été publié (`team_published`).
public enum TeamPublish: Equatable, Sendable {
    case put, keep, delete

    public static func decide(card: TeamCard?, publishedHash: String?, publishedAt: Int64?, now: Int64) -> TeamPublish {
        guard let card else { return publishedHash == nil ? .keep : .delete }
        guard let h = publishedHash, let at = publishedAt else { return .put }
        if now - at >= TeamCards.refreshMs { return .put }
        if h != card.contentHash && now - at >= TeamCards.minIntervalMs { return .put }
        return .keep
    }
}
