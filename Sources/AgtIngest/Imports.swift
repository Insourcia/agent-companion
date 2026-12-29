import AgtCore
import Foundation
import GRDB

/// One-time import of existing data (spec §13): `cc-notion-logger` summaries as the generated value
/// of the `resume` field, native `session-summaries/*.txt` summaries as the initial title.
/// Imported rows point to a dummy run of kind `import`.
public enum Imports {
    static let doneKey = "imports.v1"

    public static func runOnce(db: DatabasePool) throws {
        let done = try db.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key=?", arguments: [doneKey]) }
        guard done == nil else { return }
        let profiles = try db.read { try ProfileRow.fetchAll($0) }
        var summaries: [(String, String)] = []   // (session, summary)
        var titles: [(String, String)] = []      // (session, titre)
        let fm = FileManager.default
        for p in profiles {
            let stateDir = (p.configDir as NSString).appendingPathComponent("hooks/notion-session-logger/state")
            for f in (try? fm.contentsOfDirectory(atPath: stateDir)) ?? [] where f.hasSuffix(".json") {
                guard let d = fm.contents(atPath: (stateDir as NSString).appendingPathComponent(f)),
                      let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let sid = o["session_id"] as? String, let s = o["summary"] as? String,
                      !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                summaries.append((sid, s))
            }
            let sumDir = (p.configDir as NSString).appendingPathComponent("session-summaries")
            for f in (try? fm.contentsOfDirectory(atPath: sumDir)) ?? [] where f.hasSuffix(".txt") {
                let sid = String(f.dropLast(4))
                guard UUID(uuidString: sid) != nil,
                      let s = try? String(contentsOfFile: (sumDir as NSString).appendingPathComponent(f), encoding: .utf8) else { continue }
                let line = s.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                if !line.isEmpty { titles.append((sid, String(line.prefix(200)))) }
            }
        }
        try db.write { db in
            let now = nowMs()
            try db.execute(sql: """
                INSERT INTO llm_runs(task_type, provider, model, status, trigger, started_at, finished_at)
                VALUES('import', 'import', NULL, 'ok', 'import', ?, ?)
                """, arguments: [now, now])
            let run = db.lastInsertedRowID
            for (sid, s) in summaries {
                try db.execute(sql: """
                    INSERT INTO text_fields(session_id, field, generated_value, generated_run_id, generated_at)
                    VALUES(?, 'summary', ?, ?, ?) ON CONFLICT(session_id, field) DO NOTHING
                    """, arguments: [sid, s, run, now])
            }
            for (sid, t) in titles {
                try db.execute(sql: """
                    INSERT INTO text_fields(session_id, field, generated_value, generated_run_id, generated_at)
                    VALUES(?, 'title', ?, ?, ?) ON CONFLICT(session_id, field) DO NOTHING
                    """, arguments: [sid, t, run, now])
            }
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?)",
                           arguments: [doneKey, "{\"resumes\":\(summaries.count),\"titres\":\(titles.count),\"at\":\(now)}"])
        }
        AgtLog.shared.info("reprise de l'existant : \(summaries.count) résumés, \(titles.count) titres")
    }
}
