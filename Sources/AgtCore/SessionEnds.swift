import Foundation
import GRDB

/// When a session was closed (`sessions.ended_at`): its Claude Code stopped, or its tab was closed. Nil while it runs.
///
/// The live scan sees it within seconds (`record`). What it could not see comes from elsewhere: a daemon that was not
/// running (`carryOver`), and sessions older than this column (`fill`).
public enum SessionEnds {
    /// Daemon start, before `live_processes` is emptied: what the last daemon saw running was last seen then. The first
    /// scan takes the time back from the sessions still running; the others closed with the Mac, or while no daemon ran.
    public static func carryOver(_ db: Database) throws {
        try db.execute(sql: """
            UPDATE sessions SET ended_at=(SELECT max(seen_at) FROM live_processes l WHERE l.session_id=sessions.id)
            WHERE id IN (SELECT session_id FROM live_processes)
            """)
    }

    /// Sessions in `live_processes`: read before a scan rewrites it, then given to `record`.
    public static func running(_ db: Database) throws -> Set<String> {
        Set(try String.fetchAll(db, sql: "SELECT session_id FROM live_processes WHERE session_id IS NOT NULL"))
    }

    /// After a scan: the sessions that were running `before` and no longer are have just closed; one running again is open.
    public static func record(_ db: Database, before: Set<String>, now: Int64 = nowMs()) throws {
        for id in before.subtracting(try running(db)) {
            try db.execute(sql: "UPDATE sessions SET ended_at=? WHERE id=?", arguments: [now, id])
        }
        try db.execute(sql: """
            UPDATE sessions SET ended_at=NULL WHERE ended_at IS NOT NULL AND id IN (SELECT session_id FROM live_processes)
            """)
    }

    /// Closed sessions without a time, or that wrote messages after it (`claude -p`, which the scan may never see).
    /// A sleeping one closed when it was put to sleep. For the others, the last write of the transcript: Claude Code
    /// adds lines to it as it exits (within 90 s of the known time for 206 of 217 sleeping sessions, 2026-12-26).
    /// A session whose transcript is gone keeps no time. Returns the number of sessions updated.
    @discardableResult
    public static func fill(_ pool: any DatabaseWriter, now: Int64 = nowMs()) throws -> Int {
        let rows = try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT s.id, s.last_message_at AS last, ss.slept_at AS slept, c.transcript_path AS path
                FROM sessions s
                JOIN session_copies c ON c.session_id=s.id AND c.is_subagent=0 AND c.state IS NOT 'gone'
                JOIN profiles p ON p.id=c.profile_id AND p.agent='claude-code'
                LEFT JOIN sleep_states ss ON ss.session_id=s.id
                WHERE s.last_message_at IS NOT NULL AND (s.ended_at IS NULL OR s.ended_at < s.last_message_at)
                  AND NOT EXISTS (SELECT 1 FROM live_processes l WHERE l.session_id=s.id)
                """)
        }
        var ends: [String: Int64] = [:]
        for r in rows {
            let id: String = r["id"], last: Int64 = r["last"], path: String = r["path"]
            let slept: Int64? = r["slept"]
            guard let at = slept ?? lastWrite(path) else { continue }
            ends[id] = max(ends[id] ?? 0, last, min(at, now))
        }
        guard !ends.isEmpty else { return 0 }
        try pool.write { db in
            for (id, at) in ends {
                // Opened in the meantime: it is not closed.
                try db.execute(sql: """
                    UPDATE sessions SET ended_at=? WHERE id=? AND id NOT IN (SELECT session_id FROM live_processes WHERE session_id IS NOT NULL)
                    """, arguments: [at, id])
            }
        }
        return ends.count
    }

    static func lastWrite(_ path: String) -> Int64? {
        let date = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        return date.map { Int64($0.timeIntervalSince1970 * 1000) }
    }
}
