import AgtCore
import Foundation
import GRDB

/// Un seul nom par session : celui de Claude Code. Renommer une session dans l'app l'écrit dans Claude Code comme
/// le fait `/rename` : une ligne `custom-title` à la fin du transcript et `custom-title.json` dans le dossier de la
/// session. `claude --resume`, la liste Remote Control et l'onglet le reprennent à la reprise de la session.
///
/// Une session ouverte garde son nom en mémoire et le réécrit à chaque tour (un hook de titre aussi) : un nom
/// écrit pendant qu'elle tourne serait aussitôt remplacé. Elle se renomme donc dans son onglet (`/rename`), et
/// l'app suit. Les renommages faits dans l'app avant cette règle (`text_fields.user_value`) sont écrits dans
/// Claude Code dès que leur session est arrêtée (`flushPending`).
public enum ClaudeName {
    /// Écrit `name` dans chaque copie principale encore présente, puis l'adopte en base sans attendre le relevé
    /// du transcript (qui le confirmera). Rend le nombre de transcripts écrits. Refuse une session ouverte.
    @discardableResult
    public static func write(_ db: Database, session: String, name: String) throws -> Int {
        let n = name.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { throw AgtError.invalid("nom vide") }
        guard try !isOpen(db, session: session) else {
            throw AgtError.refused("session ouverte : Claude Code garde son nom tant qu'elle tourne. Renomme-la dans son onglet avec /rename \(n)")
        }
        let paths = try String.fetchAll(db, sql: """
            SELECT transcript_path FROM session_copies WHERE session_id=? AND is_subagent=0 AND state IS NOT 'disparu'
            """, arguments: [session])
        let line = try serialize(["type": "custom-title", "customTitle": n, "sessionId": session])
        let fm = FileManager.default
        var written = 0
        for path in paths where fm.fileExists(atPath: path) {
            try append(line, to: path)
            let dir = (path as NSString).deletingPathExtension
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try Data(try serialize(["customTitle": n]).utf8)
                .write(to: URL(fileURLWithPath: (dir as NSString).appendingPathComponent("custom-title.json")), options: .atomic)
            written += 1
        }
        guard written > 0 else { throw AgtError.notFound("aucun transcript de la session n'est présent sur ce Mac") }
        try db.execute(sql: "UPDATE sessions SET cc_custom_title=? WHERE id=?", arguments: [n, session])
        try db.execute(sql: "UPDATE text_fields SET user_value=NULL, user_at=NULL WHERE session_id=? AND field='titre'",
                       arguments: [session])
        return written
    }

    /// Renommages faits dans l'app avant cette version : écrits dans Claude Code dès que leur session est arrêtée.
    /// À appeler après un relevé des processus (`live_processes` est vide au démarrage du démon).
    @discardableResult
    public static func flushPending(_ db: Database) throws -> [String] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT t.session_id, t.user_value FROM text_fields t JOIN sessions s ON s.id=t.session_id
            WHERE t.field='titre' AND t.user_value IS NOT NULL AND t.user_value != '' AND s.deleted_at IS NULL
              AND NOT EXISTS (SELECT 1 FROM live_processes lp WHERE lp.session_id=t.session_id)
            """)
        var done: [String] = []
        for r in rows {
            let id: String = r["session_id"], name: String = r["user_value"]
            // Sans transcript présent (session d'une autre machine, copie disparue) : le nom reste dans l'app.
            if (try? write(db, session: id, name: name)) != nil { done.append(id) }
        }
        return done
    }

    public static func isOpen(_ db: Database, session: String) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM live_processes WHERE session_id=?)", arguments: [session]) ?? false
    }

    static func serialize(_ o: [String: String]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: o, options: [.withoutEscapingSlashes, .sortedKeys]), as: UTF8.self)
    }

    /// Ajout en fin de fichier, précédé d'un saut de ligne si la dernière ligne n'est pas terminée.
    static func append(_ line: String, to path: String) throws {
        guard let h = FileHandle(forUpdatingAtPath: path) else { throw AgtError.refused("transcript illisible : \(path)") }
        defer { try? h.close() }
        let end = try h.seekToEnd()
        var text = line + "\n"
        if end > 0 {
            try h.seek(toOffset: end - 1)
            if try h.read(upToCount: 1) != Data([0x0A]) { text = "\n" + text }
            try h.seekToEnd()
        }
        try h.write(contentsOf: Data(text.utf8))
    }
}
