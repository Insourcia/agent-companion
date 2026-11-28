import AgtCore
import AgtLLM
import CryptoKit
import Foundation
import GRDB

/// Destinations optionnelles (spec §10, ticket 10) : note Obsidian, rétrospective Notion.
/// ClickUp a été retiré le 2026-11-22 : `clickup-session-task` le fait par le MCP ClickUp (écart 70).
/// Toutes désactivées par défaut ; leurs jetons vivent dans le trousseau, leurs réglages dans `settings`.
public enum Destination: String, CaseIterable, Codable, Sendable {
    case obsidian, notion

    public var label: String {
        switch self {
        case .obsidian: return "Obsidian"
        case .notion: return "Notion"
        }
    }

    /// Ce que la destination reçoit, pour l'interface.
    public var content: String {
        switch self {
        case .obsidian: return "note d'apprentissage"
        case .notion: return "rétrospective"
        }
    }

    /// Jeton rangé dans le trousseau (Obsidian n'en a pas : c'est un dossier local).
    public var needsToken: Bool { self != .obsidian }
}

public struct DestFailure: Error, CustomStringConvertible, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// Contenu prêt à partir : l'utilisateur peut le modifier avant l'envoi.
public struct Draft: Codable, Sendable, Equatable {
    public var title: String
    public var body: String
    public var tags: [String]
    public init(title: String, body: String, tags: [String] = []) { self.title = title; self.body = body; self.tags = tags }
}

/// Envoi déjà fait (ligne de `exports`).
public struct ExportRecord: Sendable, Equatable {
    public var externalID: String?
    public var url: String?
    public var contentHash: String?
    public var sentAt: Int64?
    public var title: String?
}

/// Matière source d'un envoi : son empreinte décide si « Renvoyer » est proposé.
public struct SourceState: Sendable {
    public var hash: String
    public var ready: Bool
    public var reason: String?
}

public final class DestinationService: @unchecked Sendable {
    public static let keychainService = AgtIdentity.keychainService("destinations")
    public static let notionVersion = "2022-06-28"

    public typealias Transport = @Sendable (_ method: String, _ url: URL, _ headers: [String: String], _ body: Data?) throws -> Curl.Response

    let db: DatabasePool
    public let keys: KeyStore
    /// HTTP réel par curl ; remplacé dans les tests.
    public var transport: Transport = { m, u, h, b in try Curl.request(m, u, headers: h, body: b, timeout: 30) }
    /// Rédaction par le moteur LLM (type `export`) ; branchée par le démon.
    public var drafter: ((String, Destination) throws -> Draft)?
    public var onChange: (([String]) -> Void)?
    /// Lecture du jeton (trousseau) ; remplacée dans les tests.
    public lazy var token: (Destination) -> String? = { [keys] d in keys.key(for: d.rawValue) }
    public var notionBase: URL

    public init(db: DatabasePool, keys: KeyStore? = nil) {
        self.db = db
        let env = ProcessInfo.processInfo.environment
        self.keys = keys ?? KeyStore(service: env["AGT_DEST_KEYCHAIN_SERVICE"] ?? Self.keychainService)
        notionBase = URL(string: env["AGT_NOTION_URL"] ?? "https://api.notion.com/v1")!
    }

    // MARK: Réglages

    public func setting(_ key: String) -> JSONValue? {
        guard let s = try? db.read({ try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key=?", arguments: [key]) }),
              let v = try? JSONDecoder().decode(JSONValue.self, from: Data(s.utf8)) else { return nil }
        return v
    }

    func string(_ key: String) -> String? {
        guard let s = setting(key)?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    public func setSetting(_ key: String, _ value: JSONValue?) throws {
        try db.write { db in
            if let value, value != .null, value.stringValue.map({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? true {
                let raw = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
                try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", arguments: [key, raw])
            } else {
                try db.execute(sql: "DELETE FROM settings WHERE key=?", arguments: [key])
            }
        }
        onChange?(["settings"])
    }

    /// Champs réglables par destination (clé de réglage, libellé, valeur par défaut).
    public static func fields(_ d: Destination) -> [(key: String, label: String, placeholder: String)] {
        switch d {
        case .obsidian: return [("vault", "Coffre (dossier)", "~/Obsidian"), ("folder", "Sous-dossier des notes", "Claude Code")]
        case .notion: return [("database_id", "Identifiant de la base", "32 caractères hexadécimaux"),
                              ("title_property", "Colonne de l'identifiant de session", "Session ID"),
                              ("property", "Colonne de la rétrospective", "Retrospective")]
        }
    }

    public func enabled(_ d: Destination) -> Bool { setting("dest.\(d.rawValue).enabled")?.boolValue ?? false }

    /// Ce qui manque pour envoyer (vide = prêt).
    public func missing(_ d: Destination) -> [String] {
        var m: [String] = []
        if d.needsToken, token(d) == nil { m.append("jeton") }
        switch d {
        case .obsidian: if string("dest.obsidian.vault") == nil { m.append("coffre") }
        case .notion: if string("dest.notion.database_id") == nil { m.append("base") }
        }
        return m
    }

    public func config() -> JSONValue {
        .array(Destination.allCases.map { d in
            var o: [String: JSONValue] = ["destination": .string(d.rawValue), "label": .string(d.label), "content": .string(d.content),
                                          "enabled": .bool(enabled(d)), "missing": .array(missing(d).map(JSONValue.string))]
            if d.needsToken { o["token"] = .bool(token(d) != nil) }
            if d == .notion {
                o["journal_sync"] = .bool(setting("dest.notion.journal_sync")?.boolValue ?? false)
                o["layout_sync"] = .bool(setting("dest.notion.layout_sync")?.boolValue ?? false)
            }
            var f: [String: JSONValue] = [:]
            for field in Self.fields(d) { f[field.key] = string("dest.\(d.rawValue).\(field.key)").map(JSONValue.string) ?? .null }
            o["fields"] = .object(f)
            return .object(o)
        })
    }

    // MARK: Matière source et empreinte

    static func sha(_ parts: [String]) -> String {
        let d = SHA256.hash(data: Data(parts.joined(separator: "\u{1F}").utf8))
        return d.map { String(format: "%02x", $0) }.joined()
    }

    /// Dernière rétrospective de la session (corps Markdown).
    public static func retrospective(_ db: Database, session id: String) throws -> String? {
        try String.fetchOne(db, sql: """
            SELECT body_markdown FROM analysis_results WHERE kind='retrospective' AND scope=? ORDER BY id DESC LIMIT 1
            """, arguments: [String(decoding: try JSONEncoder().encode([id]), as: UTF8.self)])
    }

    public func source(_ db: Database, session id: String, _ d: Destination) throws -> SourceState {
        guard let detail = try Queries.detail(db, id: id) else { throw DestFailure("session \(id) inconnue") }
        func text(_ f: String) throws -> String { try TaskContext.textValue(db, session: id, field: f) ?? "" }
        switch d {
        case .obsidian:
            let h = Self.sha(["obsidian", try text("titre"), try text("resume"), try text("journal"), try text("notes")])
            return SourceState(hash: h, ready: detail.summary.messageCount > 0, reason: detail.summary.messageCount > 0 ? nil : "session vide")
        case .notion:
            guard let r = try Self.retrospective(db, session: id) else {
                return SourceState(hash: "", ready: false, reason: "pas encore de rétrospective : lance-la d'abord")
            }
            return SourceState(hash: Self.sha(["notion", r]), ready: true, reason: nil)
        }
    }

    public func record(_ db: Database, session id: String, _ d: Destination) throws -> ExportRecord? {
        try Row.fetchOne(db, sql: "SELECT * FROM exports WHERE entity_kind='session' AND entity_id=? AND destination=?",
                         arguments: [id, d.rawValue]).map {
            ExportRecord(externalID: $0["external_id"], url: $0["url"], contentHash: $0["content_hash"], sentAt: $0["sent_at"], title: $0["title"])
        }
    }

    /// État des destinations pour une session : déjà envoyé (lien), contenu modifié depuis (« Renvoyer »).
    public func status(session id: String) throws -> JSONValue {
        // Réglages lus avant : GRDB refuse une lecture imbriquée dans une autre.
        let conf = Dictionary(uniqueKeysWithValues: Destination.allCases.map { ($0, (enabled($0), missing($0))) })
        return try db.read { db in
            .array(try Destination.allCases.map { d in
                let src = try self.source(db, session: id, d)
                var o: [String: JSONValue] = ["destination": .string(d.rawValue), "label": .string(d.label), "content": .string(d.content),
                                              "enabled": .bool(conf[d]!.0), "missing": .array(conf[d]!.1.map(JSONValue.string)),
                                              "ready": .bool(src.ready)]
                if let r = src.reason { o["reason"] = .string(r) }
                if let rec = try self.record(db, session: id, d) {
                    o["sent_at"] = rec.sentAt.map(JSONValue.int) ?? .null
                    o["url"] = rec.url.map(JSONValue.string) ?? .null
                    o["title"] = rec.title.map(JSONValue.string) ?? .null
                    o["changed"] = .bool(src.ready && rec.contentHash != src.hash)
                }
                return .object(o)
            })
        }
    }

    // MARK: Rédaction

    public func draft(session id: String, _ d: Destination) throws -> Draft {
        let (detail, src) = try db.read { db -> (SessionDetail, SourceState) in
            guard let det = try Queries.detail(db, id: id) else { throw DestFailure("session \(id) inconnue") }
            return (det, try self.source(db, session: id, d))
        }
        guard src.ready else { throw DestFailure(src.reason ?? "rien à envoyer") }
        switch d {
        case .notion:
            let body = try db.read { try Self.retrospective($0, session: id) } ?? ""
            return Draft(title: detail.summary.title, body: body)
        case .obsidian:
            guard let drafter else { throw DestFailure("moteur LLM indisponible") }
            var llm = try drafter(id, d)
            llm.tags = llm.tags.map { $0.lowercased().replacingOccurrences(of: "#", with: "").replacingOccurrences(of: " ", with: "-") }.filter { !$0.isEmpty }
            return llm
        }
    }

    // MARK: Envoi

    /// Envoie (ou renvoie) le brouillon donné, ou un brouillon rédigé sur le moment.
    @discardableResult
    /// `folder` : sous-dossier du coffre pour cette note (Obsidian), à la place du réglage ; ignoré quand la session a déjà sa note.
    /// `fresh` (Obsidian) : nouvelle note même si la session en a déjà une ; l'envoi suivant réécrira la nouvelle.
    public func send(session id: String, _ d: Destination, draft given: Draft? = nil, folder: String? = nil, fresh: Bool = false) throws -> JSONValue {
        guard enabled(d) else { throw DestFailure("\(d.label) est désactivé (Réglages › Intégrations)") }
        let miss = missing(d)
        guard miss.isEmpty else { throw DestFailure("\(d.label) n'est pas réglé : \(miss.joined(separator: ", ")) manquant") }
        let draft = try given ?? self.draft(session: id, d)
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DestFailure("titre ou contenu vide") }
        let (src, prev) = try db.read { db in (try self.source(db, session: id, d), try self.record(db, session: id, d)) }
        let result: (externalID: String, url: String?)
        switch d {
        case .obsidian: result = try sendObsidian(session: id, draft: Draft(title: title, body: draft.body, tags: draft.tags), previous: fresh ? nil : prev?.externalID, folder: folder)
        case .notion: result = try sendNotion(session: id, body: draft.body)
        }
        let now = nowMs()
        try db.write { db in
            try db.execute(sql: """
                INSERT INTO exports(entity_kind, entity_id, destination, external_id, url, content_hash, sent_at, title, updated_at)
                VALUES('session', ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(entity_kind, entity_id, destination) DO UPDATE SET external_id=excluded.external_id, url=excluded.url,
                  content_hash=excluded.content_hash, sent_at=excluded.sent_at, title=excluded.title, updated_at=excluded.updated_at
                """, arguments: [id, d.rawValue, result.externalID, result.url, src.hash, now, title, now])
        }
        onChange?(["exports"])
        AgtLog.shared.info("envoi \(d.rawValue) \(id.prefix(8)) : \(prev == nil || fresh ? "créé" : "renvoyé") (\(result.externalID))")
        return ["destination": .string(d.rawValue), "session": .string(id), "external_id": .string(result.externalID),
                "url": result.url.map(JSONValue.string) ?? .null, "resent": .bool(prev != nil && !fresh), "title": .string(title)]
    }

    // MARK: HTTP

    func json(_ r: Curl.Response) -> [String: Any] { (try? JSONSerialization.jsonObject(with: r.data)) as? [String: Any] ?? [:] }

    func httpFailure(_ service: String, _ r: Curl.Response) -> DestFailure {
        let o = json(r)
        let detail = (o["err"] as? String) ?? (o["message"] as? String) ?? String(decoding: r.data.prefix(160), as: UTF8.self)
        switch r.status {
        case 401, 403: return DestFailure("\(service) refuse le jeton (HTTP \(r.status)) : \(detail)")
        case 404: return DestFailure("\(service) : introuvable (HTTP 404) : \(detail)")
        case 429: return DestFailure("\(service) : trop de requêtes (HTTP 429), réessaie dans une minute")
        default: return DestFailure("\(service) : HTTP \(r.status) : \(detail)")
        }
    }

    func call(_ method: String, _ url: URL, _ headers: [String: String], _ body: [String: Any]?) throws -> Curl.Response {
        do {
            return try transport(method, url, headers, try body.map { try JSONSerialization.data(withJSONObject: $0) })
        } catch let e as Curl.NetworkError { throw DestFailure(e.message) }
    }

    // MARK: Obsidian

    public static func sanitizeFilename(_ title: String) -> String {
        var s = title.replacingOccurrences(of: #"[<>:"/\\|?*#^\[\]]"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        while s.hasPrefix(".") { s.removeFirst() }
        return String((s.isEmpty ? "Note" : s).prefix(150))
    }

    public static func noteText(_ draft: Draft, session: String, date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        var fm = ["---", "title: \(q(draft.title))", "date: \(f.string(from: date))"]
        if !draft.tags.isEmpty { fm.append("tags:"); fm += draft.tags.map { "  - \($0)" } }
        fm += ["source: \"Claude Code\"", "session: \(q(session))", "created_by: \"Agent Companion\"", "---"]
        var body = draft.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.hasPrefix("# ") { body = "# \(draft.title)\n\n" + body }
        return fm.joined(separator: "\n") + "\n\n" + body + "\n"
    }

    public func vaultURL() throws -> URL {
        guard let v = string("dest.obsidian.vault") else { throw DestFailure("coffre Obsidian non réglé") }
        return URL(fileURLWithPath: (v as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// Le renvoi réécrit le même fichier, même si le titre a changé ; un fichier qui n'est pas de l'app n'est jamais écrasé.
    func sendObsidian(session: String, draft: Draft, previous: String?, folder chosen: String? = nil) throws -> (String, String?) {
        let fm = FileManager.default
        let vault = try vaultURL()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: vault.path, isDirectory: &isDir), isDir.boolValue else { throw DestFailure("coffre introuvable : \(vault.path)") }
        var rel: String
        if let previous, fm.fileExists(atPath: vault.appendingPathComponent(previous).path) {
            rel = previous
        } else {
            if let chosen, chosen.split(separator: "/").contains("..") || chosen.hasPrefix("~") { throw DestFailure("sous-dossier invalide : \(chosen)") }
            let folder = (chosen ?? string("dest.obsidian.folder")).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) } ?? ""
            let base = Self.sanitizeFilename(draft.title)
            rel = (folder.isEmpty ? "" : folder + "/") + base + ".md"
            var n = 2
            while fm.fileExists(atPath: vault.appendingPathComponent(rel).path) {
                rel = (folder.isEmpty ? "" : folder + "/") + "\(base) (\(n)).md"
                n += 1
            }
        }
        let file = vault.appendingPathComponent(rel)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try Self.noteText(draft, session: session).write(to: file, atomically: true, encoding: .utf8) }
        catch { throw DestFailure("écriture refusée : \(file.path) (\(error.localizedDescription))") }
        var c = URLComponents()
        c.scheme = "obsidian"
        c.host = "open"
        c.queryItems = [URLQueryItem(name: "vault", value: vault.lastPathComponent),
                        URLQueryItem(name: "file", value: String(rel.dropLast(3)))]
        return (rel, c.url?.absoluteString)
    }

    // MARK: Notion

    func notionHeaders() throws -> [String: String] {
        guard let t = token(.notion) else { throw DestFailure("jeton Notion absent du trousseau") }
        return ["Authorization": "Bearer \(t)", "Notion-Version": Self.notionVersion, "Content-Type": "application/json"]
    }

    /// Même chemin que `set_retrospective.py` : ligne trouvée par sa colonne titre (identifiant de session),
    /// Markdown brut dans la colonne `Retrospective` (morceaux de 1 900 caractères), corps de page remplacé par des blocs.
    func sendNotion(session: String, body: String) throws -> (String, String?) {
        let h = try notionHeaders()
        guard let dbid = string("dest.notion.database_id") else { throw DestFailure("base Notion non réglée") }
        let titleProp = string("dest.notion.title_property") ?? "Session ID"
        let prop = string("dest.notion.property") ?? "Retrospective"
        let q = try call("POST", notionBase.appendingPathComponent("databases/\(dbid)/query"), h,
                         ["filter": ["property": titleProp, "title": ["equals": session]], "page_size": 1])
        guard (200..<300).contains(q.status) else { throw httpFailure("Notion", q) }
        guard let page = (json(q)["results"] as? [[String: Any]])?.first, let pid = page["id"] as? String else {
            throw DestFailure("aucune ligne Notion pour la session \(session.prefix(8)) (colonne « \(titleProp) »)")
        }
        let p = try call("PATCH", notionBase.appendingPathComponent("pages/\(pid)"), h,
                         ["properties": [prop: ["rich_text": NotionMarkdown.richTextChunks(body)]]])
        guard (200..<300).contains(p.status) else { throw httpFailure("Notion", p) }
        // Corps de page : les anciens blocs sont retirés avant l'ajout, un renvoi remplace au lieu d'accumuler.
        var cursor: String?
        var old: [String] = []
        repeat {
            var c = URLComponents(url: notionBase.appendingPathComponent("blocks/\(pid)/children"), resolvingAgainstBaseURL: false)!
            c.queryItems = [URLQueryItem(name: "page_size", value: "100")] + (cursor.map { [URLQueryItem(name: "start_cursor", value: $0)] } ?? [])
            let r = try call("GET", c.url!, h, nil)
            guard (200..<300).contains(r.status) else { throw httpFailure("Notion", r) }
            let o = json(r)
            old += (o["results"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
            cursor = (o["has_more"] as? Bool == true) ? o["next_cursor"] as? String : nil
        } while cursor != nil
        for b in old {
            let r = try call("DELETE", notionBase.appendingPathComponent("blocks/\(b)"), h, nil)
            guard (200..<300).contains(r.status) || r.status == 404 else { throw httpFailure("Notion", r) }
        }
        let blocks = NotionMarkdown.blocks(body)
        for start in stride(from: 0, to: blocks.count, by: 100) {
            let r = try call("PATCH", notionBase.appendingPathComponent("blocks/\(pid)/children"), h,
                             ["children": Array(blocks[start..<min(start + 100, blocks.count)])])
            guard (200..<300).contains(r.status) else { throw httpFailure("Notion", r) }
        }
        return (pid, page["url"] as? String)
    }

    // MARK: Miroir Notion des journaux (bascule de claude-notion-summarizer)

    nonisolated(unsafe) var journalHashes: [String: String] = [:]
    let journalLock = NSLock()

    /// Colonnes que tenait `summarizer.py`, sur la ligne de la session.
    public static let journalColumns = ["titre": "Title", "resume": "Summary", "journal": "Journal"]

    /// Après un journal : réécrit Title, Summary, Journal et Open items de la ligne Notion de la session.
    /// Rien si le réglage `dest.notion.journal_sync` est coupé, si rien n'a changé depuis le dernier envoi,
    /// ou si la ligne n'existe pas (le hook `logger.py` la crée au démarrage de la session).
    @discardableResult
    public func syncJournal(session id: String) throws -> String {
        guard setting("dest.notion.journal_sync")?.boolValue == true else { return "désactivé" }
        guard let dbid = string("dest.notion.database_id") else { throw DestFailure("base Notion non réglée") }
        let (fields, points) = try db.read { db -> ([String: String], [String]) in
            var f: [String: String] = [:]
            for r in try Row.fetchAll(db, sql: "SELECT field, COALESCE(user_value, generated_value) AS v FROM text_fields WHERE session_id=?", arguments: [id]) {
                if let v: String = r["v"] { f[r["field"]] = v }
            }
            let p = try String.fetchAll(db, sql: "SELECT text FROM open_points WHERE session_id=? AND done=0 ORDER BY id", arguments: [id])
            return (f, p)
        }
        var props: [String: Any] = [:]
        for (field, column) in Self.journalColumns {
            if let v = fields[field], !v.isEmpty { props[column] = ["rich_text": NotionMarkdown.richTextChunks(v)] }
        }
        props["Open items"] = ["rich_text": points.isEmpty ? [] : NotionMarkdown.richTextChunks(points.map { "- \($0)" }.joined(separator: "\n"))]
        let hash = SHA256.hash(data: (try? JSONSerialization.data(withJSONObject: props, options: .sortedKeys)) ?? Data())
            .map { String(format: "%02x", $0) }.joined()
        journalLock.lock(); let same = journalHashes[id] == hash; journalLock.unlock()
        if same { return "inchangé" }
        let h = try notionHeaders()
        let titleProp = string("dest.notion.title_property") ?? "Session ID"
        let q = try call("POST", notionBase.appendingPathComponent("databases/\(dbid)/query"), h,
                         ["filter": ["property": titleProp, "title": ["equals": id]], "page_size": 1])
        guard (200..<300).contains(q.status) else { throw httpFailure("Notion", q) }
        guard let pid = (json(q)["results"] as? [[String: Any]])?.first?["id"] as? String else { return "pas de ligne" }
        let p = try call("PATCH", notionBase.appendingPathComponent("pages/\(pid)"), h, ["properties": props])
        guard (200..<300).contains(p.status) else { throw httpFailure("Notion", p) }
        journalLock.lock(); journalHashes[id] = hash; journalLock.unlock()
        return "mis à jour"
    }

    // MARK: Miroir Notion de la disposition iTerm (bascule de cc-tabs-snapshot)

    public struct PanePosition: Sendable {
        public var session: String, window: Int, tab: Int, pane: Int, status: String?
        public init(session: String, window: Int, tab: Int, pane: Int, status: String?) {
            self.session = session; self.window = window; self.tab = tab; self.pane = pane; self.status = status
        }
    }

    nonisolated(unsafe) var layoutSynced: [String: (pos: [Int], status: String, at: Date)] = [:]
    nonisolated(unsafe) var pageIDs: [String: String] = [:]
    /// Dossier d'état du logger Notion : il donne la page de chaque session sans requête.
    public var loggerStateDir = URL(fileURLWithPath: NSHomeDirectory() + "/.claude/hooks/notion-session-logger/state")

    func notionPage(_ session: String, _ h: [String: String]) throws -> String? {
        journalLock.lock(); let cached = pageIDs[session]; journalLock.unlock()
        if let cached { return cached }
        var pid: String?
        if let d = try? Data(contentsOf: loggerStateDir.appendingPathComponent("claude-session-\(session).json")),
           let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] { pid = o["page_id"] as? String }
        if pid == nil, let dbid = string("dest.notion.database_id") {
            let q = try call("POST", notionBase.appendingPathComponent("databases/\(dbid)/query"), h,
                             ["filter": ["property": string("dest.notion.title_property") ?? "Session ID", "title": ["equals": session]], "page_size": 1])
            if (200..<300).contains(q.status) { pid = (json(q)["results"] as? [[String: Any]])?.first?["id"] as? String }
        }
        if let pid { journalLock.lock(); pageIDs[session] = pid; journalLock.unlock() }
        return pid
    }

    /// Colonnes Window, Tab #, Pane, Claude status et Layout seen, comme `cc-tabs-snapshot` : rien si la position
    /// n'a pas bougé (le statut seul est rafraîchi au plus toutes les 5 min), 15 lignes au plus par passe,
    /// arrêt sur un 429. Les sessions disparues gardent leur dernière position.
    @discardableResult
    public func syncLayout(_ panes: [PanePosition], now: Date = Date()) -> Int {
        guard setting("dest.notion.layout_sync")?.boolValue == true, let h = try? notionHeaders() else { return 0 }
        var patched = 0
        let iso = ISO8601DateFormatter()
        for p in panes {
            let pos = [p.window, p.tab, p.pane], status = p.status ?? ""
            journalLock.lock(); let prev = layoutSynced[p.session]; journalLock.unlock()
            if let prev, prev.pos == pos, prev.status == status || now.timeIntervalSince(prev.at) < 300 { continue }
            guard patched < 15, let page = try? notionPage(p.session, h) else { continue }
            var props: [String: Any] = ["Window": ["number": p.window], "Tab #": ["number": p.tab], "Pane": ["number": p.pane],
                                        "Layout seen": ["date": ["start": iso.string(from: now)]]]
            if !status.isEmpty { props["Claude status"] = ["select": ["name": status]] }
            guard let r = try? call("PATCH", notionBase.appendingPathComponent("pages/\(page)"), h, ["properties": props]) else { break }
            if r.status == 429 { break }
            guard (200..<300).contains(r.status) else { continue }
            journalLock.lock(); layoutSynced[p.session] = (pos, status, now); journalLock.unlock()
            patched += 1
        }
        return patched
    }

    // MARK: Essai de connexion et import

    /// Vérifie les réglages sans rien écrire chez le service.
    public func test(_ d: Destination) throws -> String {
        let miss = missing(d)
        guard miss.isEmpty else { throw DestFailure("\(miss.joined(separator: ", ")) manquant") }
        switch d {
        case .notion:
            let dbid = string("dest.notion.database_id")!
            let r = try call("GET", notionBase.appendingPathComponent("databases/\(dbid)"), try notionHeaders(), nil)
            guard (200..<300).contains(r.status) else { throw httpFailure("Notion", r) }
            let o = json(r)
            let name = ((o["title"] as? [[String: Any]])?.compactMap { $0["plain_text"] as? String }.joined()).flatMap { $0.isEmpty ? nil : $0 } ?? dbid
            let props = o["properties"] as? [String: [String: Any]] ?? [:]
            let titleProp = string("dest.notion.title_property") ?? "Session ID"
            let prop = string("dest.notion.property") ?? "Retrospective"
            guard props[titleProp]?["type"] as? String == "title" else { throw DestFailure("base « \(name) » : pas de colonne titre « \(titleProp) »") }
            guard props[prop]?["type"] as? String == "rich_text" else { throw DestFailure("base « \(name) » : pas de colonne texte « \(prop) »") }
            return "base « \(name) », colonnes « \(titleProp) » et « \(prop) » présentes"
        case .obsidian:
            let v = try vaultURL()
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: v.path, isDirectory: &isDir), isDir.boolValue else { throw DestFailure("dossier introuvable : \(v.path)") }
            guard FileManager.default.isWritableFile(atPath: v.path) else { throw DestFailure("dossier non inscriptible : \(v.path)") }
            let isVault = FileManager.default.fileExists(atPath: v.appendingPathComponent(".obsidian").path)
            return isVault ? "coffre « \(v.lastPathComponent) »" : "dossier inscriptible, mais sans .obsidian : ce n'est peut-être pas un coffre"
        }
    }

    /// Reprend le jeton et la base de cc-notion-logger (`logger.env`) sans les afficher.
    public func importNotion(from path: String) throws -> String {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw DestFailure("fichier illisible : \(url.path)") }
        var env: [String: String] = [:]
        for line in text.components(separatedBy: .newlines) {
            let l = line.trimmingCharacters(in: .whitespaces)
            guard !l.hasPrefix("#"), let eq = l.firstIndex(of: "=") else { continue }
            var k = String(l[..<eq]).trimmingCharacters(in: .whitespaces)
            if k.hasPrefix("export ") { k = String(k.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            var v = String(l[l.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if v.count >= 2, let f = v.first, f == v.last, f == "\"" || f == "'" { v = String(v.dropFirst().dropLast()) }
            env[k] = v
        }
        guard let token = env["NOTION_TOKEN"], !token.isEmpty else { throw DestFailure("NOTION_TOKEN absent de \(url.lastPathComponent)") }
        do { try keys.setKey(token, for: "notion") } catch let f as LLMFailure { throw DestFailure(f.message) }
        var done = ["jeton"]
        if let dbid = env["NOTION_DB_ID"], !dbid.isEmpty { try setSetting("dest.notion.database_id", .string(dbid)); done.append("base") }
        return "repris de \(url.lastPathComponent) : \(done.joined(separator: " et "))"
    }
}

/// Markdown vers blocs Notion, porté de `set_retrospective.py` (cc-notion-logger) : titres 1 à 3, paragraphes,
/// listes, citations, séparateurs, blocs de code ; gras, italique, code et liens en ligne.
public enum NotionMarkdown {
    static let chunk = 1900

    static func chunks(_ s: String, _ size: Int = chunk) -> [String] {
        guard !s.isEmpty else { return [""] }
        var out: [String] = []
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: size, limitedBy: s.endIndex) ?? s.endIndex
            out.append(String(s[i..<j]))
            i = j
        }
        return out
    }

    public static func richTextChunks(_ s: String) -> [[String: Any]] {
        chunks(s).map { ["type": "text", "text": ["content": $0]] }
    }

    nonisolated(unsafe) static let inline = try! NSRegularExpression(pattern:
        #"(\*\*(?<bold>[^*\n]+)\*\*)|(?<!\*)\*(?<ital>[^*\n]+)\*(?!\*)|(`(?<code>[^`\n]+)`)|(\[(?<lt>[^\]\n]+)\]\((?<lu>[^)\s]+)\))"#)

    public static func parseInline(_ text: String) -> [[String: Any]] {
        guard !text.isEmpty else { return [] }
        let ns = text as NSString
        var out: [[String: Any]] = []
        var pos = 0
        func plain(_ s: String) { out += chunks(s).map { ["type": "text", "text": ["content": $0]] } }
        func styled(_ s: String, _ ann: [String: Bool]) { out += chunks(s).map { ["type": "text", "text": ["content": $0], "annotations": ann] } }
        for m in inline.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            if m.range.location > pos { plain(ns.substring(with: NSRange(location: pos, length: m.range.location - pos))) }
            func g(_ n: String) -> String? { let r = m.range(withName: n); return r.location == NSNotFound ? nil : ns.substring(with: r) }
            if let b = g("bold") { styled(b, ["bold": true, "italic": false, "code": false]) }
            else if let i = g("ital") { styled(i, ["bold": false, "italic": true, "code": false]) }
            else if let c = g("code") { styled(c, ["bold": false, "italic": false, "code": true]) }
            else if let lt = g("lt"), let lu = g("lu") { out += chunks(lt).map { ["type": "text", "text": ["content": $0, "link": ["url": lu]]] } }
            pos = m.range.location + m.range.length
        }
        if pos < ns.length { plain(ns.substring(from: pos)) }
        return out
    }

    static let languages = ["py": "python", "python": "python", "js": "javascript", "ts": "typescript", "jsx": "javascript", "tsx": "typescript",
                            "sh": "shell", "bash": "shell", "zsh": "shell", "json": "json", "yaml": "yaml", "yml": "yaml", "md": "markdown",
                            "sql": "sql", "html": "html", "css": "css", "go": "go", "rust": "rust", "java": "java", "c": "c", "cpp": "c++",
                            "rb": "ruby", "php": "php", "swift": "swift"]

    public static func blocks(_ md: String) -> [[String: Any]] {
        let lines = md.components(separatedBy: "\n")
        var blocks: [[String: Any]] = []
        var para: [String] = []
        func block(_ type: String, _ text: String) { blocks.append(["object": "block", "type": type, type: ["rich_text": parseInline(text)]]) }
        func flush() {
            let t = para.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ").trimmingCharacters(in: .whitespaces)
            para.removeAll()
            if !t.isEmpty { block("paragraph", t) }
        }
        var i = 0
        while i < lines.count {
            let s = lines[i].trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("```") {
                flush()
                let lang = languages[String(s.dropFirst(3)).trimmingCharacters(in: .whitespaces).lowercased()] ?? "plain text"
                var code: [String] = []
                i += 1
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces) != "```" { code.append(lines[i]); i += 1 }
                i += 1
                blocks.append(["object": "block", "type": "code",
                               "code": ["rich_text": [["type": "text", "text": ["content": String(code.joined(separator: "\n").prefix(1990))]]], "language": lang]])
                continue
            }
            if s.hasPrefix("### ") { flush(); block("heading_3", String(s.dropFirst(4))) }
            else if s.hasPrefix("## ") { flush(); block("heading_2", String(s.dropFirst(3))) }
            else if s.hasPrefix("# ") { flush(); block("heading_1", String(s.dropFirst(2))) }
            else if let r = s.range(of: #"^[-*]\s+"#, options: .regularExpression) { flush(); block("bulleted_list_item", String(s[r.upperBound...])) }
            else if let r = s.range(of: #"^\d+\.\s+"#, options: .regularExpression) { flush(); block("numbered_list_item", String(s[r.upperBound...])) }
            else if s.hasPrefix("> ") { flush(); block("quote", String(s.dropFirst(2))) }
            else if ["---", "***", "___"].contains(s) { flush(); blocks.append(["object": "block", "type": "divider", "divider": [String: Any]()]) }
            else if s.isEmpty { flush() }
            else { para.append(lines[i]) }
            i += 1
        }
        flush()
        return blocks
    }
}
