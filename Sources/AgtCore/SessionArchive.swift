import Foundation
import GRDB

/// Sessions the user put aside (`sessions.archived_at`). Nothing else changes: the transcript stays in place, search
/// finds them and they resume like any other. They only leave the lists of open, asleep and stopped sessions.
public enum SessionArchive {
    public static func set(_ db: Database, _ ids: [String], on: Bool, now: Int64 = nowMs()) throws {
        for id in ids {
            try db.execute(sql: "UPDATE sessions SET archived_at=? WHERE id=?", arguments: [on ? now : nil, id])
            guard db.changesCount > 0 else { throw AgtError.notFound(L(format: "unknown session %@", id)) }
        }
    }

    /// A session used again leaves the archive: its process started, or it wrote a message, after it was archived.
    /// The process being stopped when it is archived (`sessions.archive` on an open session) started before.
    /// Returns the number of sessions released.
    @discardableResult
    public static func release(_ db: Database) throws -> Int {
        try db.execute(sql: """
            UPDATE sessions SET archived_at=NULL WHERE archived_at IS NOT NULL AND (last_message_at > archived_at
              OR EXISTS (SELECT 1 FROM live_processes l WHERE l.session_id=sessions.id AND l.proc_start*1000 > sessions.archived_at))
            """)
        return db.changesCount
    }
}
