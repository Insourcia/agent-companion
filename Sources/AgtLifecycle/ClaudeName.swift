import AgtCore
import Foundation
import GRDB

/// One name per session: Claude Code's. Renaming a session in the app writes it into Claude Code the way
/// `/rename` does: a `custom-title` line at the end of the transcript and `custom-title.json` in the session
/// folder. `claude --resume`, the Remote Control list and the tab pick it up when the session resumes.
///
/// An open session keeps its name in memory and rewrites it on every turn (so does a title hook): a name
/// written while it runs would be replaced at once. So it is renamed from its tab (`/rename`), and
/// the app follows. Renames made in the app before this rule (`text_fields.user_value`) are written to
/// Claude Code as soon as their session is stopped (`flushPending`).
public enum ClaudeName {
    /// Writes `name` into each primary copy still present, then adopts it in the database without waiting for the
    /// transcript scan (which will confirm it). Returns the number of transcripts written. Refuses an open session.
    @discardableResult
    public static func write(_ db: Database, session: String, name: String) throws -> Int {
        let n = name.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { throw AgtError.invalid(L("empty name")) }
        guard try !isOpen(db, session: session) else {
            throw AgtError.refused(L(format: "open session: Claude Code keeps its name while it runs. Rename it in its tab with /rename %@", n))
        }
        let paths = try String.fetchAll(db, sql: """
            SELECT transcript_path FROM session_copies WHERE session_id=? AND is_subagent=0 AND state IS NOT 'gone'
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
        guard written > 0 else { throw AgtError.notFound(L("no transcript of the session is present on this Mac")) }
        try db.execute(sql: "UPDATE sessions SET cc_custom_title=? WHERE id=?", arguments: [n, session])
        try db.execute(sql: "UPDATE text_fields SET user_value=NULL, user_at=NULL WHERE session_id=? AND field='title'",
                       arguments: [session])
        return written
    }

    /// Renames made in the app before this version: written to Claude Code as soon as their session is stopped.
    /// Call after a process scan (`live_processes` is empty at daemon startup).
    @discardableResult
    public static func flushPending(_ db: Database) throws -> [String] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT t.session_id, t.user_value FROM text_fields t JOIN sessions s ON s.id=t.session_id
            WHERE t.field='title' AND t.user_value IS NOT NULL AND t.user_value != '' AND s.deleted_at IS NULL
              AND NOT EXISTS (SELECT 1 FROM live_processes lp WHERE lp.session_id=t.session_id)
            """)
        var done: [String] = []
        for r in rows {
            let id: String = r["session_id"], name: String = r["user_value"]
            // No transcript present (session from another machine, copy gone): the name stays in the app.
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

    /// Appends at the end of the file, preceded by a newline if the last line is not terminated.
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
