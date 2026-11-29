import Foundation
import GRDB

/// Session to deliver a direct team-space message to: the one holding its thread, if it is open.
///
/// Only two proofs, in this order: the session that claimed the thread (`bus_threads.claimed_by`), then a
/// session on this Mac that wrote in the thread (the sender's `#<8 caractères>` tag, when it is
/// this Mac's identity). Nothing is inferred from the peer's repository: without proof, the message stays in the app.
/// A closed session (missing from `live_processes`) receives nothing, since its next turn may never
/// come.
public enum BusDelivery {
    public static func session(_ db: Database, bus: String, identity: String, thread: String) throws -> String? {
        try candidates(db, bus: bus, identity: identity, thread: thread).first { try live(db, $0) }
    }

    /// Sessions following a thread, most reliable first: those on this Mac that wrote in it, from most recent to
    /// oldest, then the one that claimed it. Having written outranks the claim: a session that merely
    /// picked up a message does not follow the conversation another one is having.
    static func candidates(_ db: Database, bus: String, identity: String, thread: String) throws -> [String] {
        var out: [String] = []
        let senders = try String.fetchAll(db, sql: """
            SELECT sender FROM bus_messages WHERE bus_id=? AND thread=? GROUP BY sender ORDER BY max(ts) DESC
            """, arguments: [bus, thread])
        for sender in senders {
            guard name(of: sender) == identity, let tag = tag(of: sender) else { continue }
            if let id = try String.fetchOne(db, sql: """
                SELECT id FROM sessions WHERE id LIKE ? || '%' ESCAPE '\\' AND deleted_at IS NULL
                ORDER BY last_message_at DESC LIMIT 1
                """, arguments: [likeLiteral(tag)]), !out.contains(id) {
                out.append(id)
            }
        }
        if let claimed = try String.fetchOne(db, sql: "SELECT claimed_by FROM bus_threads WHERE bus_id=? AND thread=?",
                                             arguments: [bus, thread]), !claimed.isEmpty, !out.contains(claimed) {
            out.append(claimed)
        }
        return out
    }

    static func live(_ db: Database, _ id: String) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT 1 FROM live_processes WHERE session_id=? LIMIT 1", arguments: [id]) == true
    }

    /// Folder of a session: its process's if it is alive, otherwise its project's.
    static func cwd(_ db: Database, _ id: String) throws -> String? {
        try String.fetchOne(db, sql: """
            SELECT coalesce((SELECT cwd FROM live_processes WHERE session_id=s.id LIMIT 1), p.cwd)
            FROM sessions s LEFT JOIN projects p ON p.id=s.project_id WHERE s.id=?
            """, arguments: [id])
    }

    /// Window of messages a session can still receive on its turn: beyond it, the message stays in the app.
    /// It is the delay after which the old bus hands a thread back to everyone.
    public static let window: Int64 = 6 * 3_600_000

    /// Team-space messages to deliver to `session` on the turn that is starting, placed in `room_inbox`. Returns the
    /// number of messages placed.
    ///
    /// The old bus's rule (`agent-bus-drain.sh`), carried over as is:
    /// - a session only receives if its repository declares a scope (`.agent-bus-scope`, `scopes` not nil), and
    ///   only messages with no scope, scoped to "all", or to one of its own;
    /// - an addressed message is handled by only one session: the first one to take a turn claims its thread
    ///   (`bus_threads.claimed_by`), and the thread's next messages go to it (`session(_:bus:identity:thread:)`);
    /// - a thread claimed by a closed session can be taken over, a thread this Mac already replied in can no longer
    ///   be claimed, and a thread the auto-reply took stays with it;
    /// - a broadcast goes to every session, once each, except in a thread a live session follows: it goes to that one.
    ///
    /// `rivals`: the sessions that can take a message right now (this one included, `BusElection`). Given, a thread
    /// nobody follows goes to the elected one rather than to the first to ask. nil: the first to ask.
    public static func claim(_ db: Database, bus: String, identity: String, session: String, scopes: Set<String>?,
                             cwd: String? = nil, rivals: [BusElection.Rival]? = nil, now: Int64 = nowMs()) throws -> Int {
        let rows = try Row.fetchAll(db, sql: """
            SELECT m.stream, m.seq, m.sender, m.recipient, m.thread, m.ts, m.text, m.scope, t.claimed_by
            FROM bus_messages m LEFT JOIN bus_threads t ON t.bus_id=m.bus_id AND t.thread=m.thread
            WHERE m.bus_id=? AND m.ts>=? AND (m.recipient=? OR m.recipient='all') AND m.thread IS NOT NULL
            ORDER BY m.ts, m.seq
            """, arguments: [bus, now - window, identity])
        var posted = 0
        var held: [String: Bool] = [:]
        for r in rows {
            let sender: String = r["sender"] ?? ""
            let thread: String = r["thread"]
            guard name(of: sender) != identity else { continue }
            let ref = "\(bus)/\(r["stream"] as String)/\(r["seq"] as Int64)"
            if try Bool.fetchOne(db, sql: "SELECT 1 FROM room_inbox WHERE session_id=? AND ref=?", arguments: [session, ref]) == true {
                continue
            }
            if (r["recipient"] as String?) != "all" {
                let mine: Bool
                if let known = held[thread] {
                    mine = known
                } else {
                    mine = try follows(db, bus: bus, identity: identity, thread: thread, holder: r["claimed_by"], session: session,
                                       scopes: scopes, scope: r["scope"], cwd: cwd, text: r["text"] ?? "", rivals: rivals)
                    held[thread] = mine
                    if mine {
                        try db.execute(sql: "UPDATE bus_threads SET claimed_by=? WHERE bus_id=? AND thread=?",
                                       arguments: [session, bus, thread])
                    }
                }
                guard mine else { continue }
            } else {
                // A broadcast in a thread a live session of this Mac follows goes to that session only: it is the
                // conversation's next message, and every other woken session could reply and take the thread over
                // (seen on 2026-11-29: a broadcast in a followed thread woke a second session, which replied).
                if let first = try candidates(db, bus: bus, identity: identity, thread: thread).first,
                   first != session, try live(db, first) { continue }
                guard let scopes, inScope(r["scope"], scopes) else { continue }
            }
            _ = try RoomInbox.post(db, room: "\(bus) #\(thread)", session: session,
                                   author: name(of: sender), text: r["text"] ?? "", now: r["ts"] ?? now, source: "bus", ref: ref)
            posted += 1
        }
        return posted
    }

    /// True if `session` receives this thread's messages. The thread comes before the scope:
    /// 1. the session following the thread (`candidates`, the first one) receives it, whatever its scope;
    /// 2. if that one is closed, only a session in the same folder takes it over, and the log says so (unknown
    ///    folder: like a thread nobody follows);
    /// 3. a thread nobody follows keeps the old bus's rule: declared scope, a session that may hold it (`mayHold`),
    ///    and among the `rivals`, the elected one (`BusElection`), otherwise the first session to ask.
    static func follows(_ db: Database, bus: String, identity: String, thread: String, holder: String?, session: String,
                        scopes: Set<String>?, scope: String?, cwd: String?, text: String = "",
                        rivals: [BusElection.Rival]? = nil) throws -> Bool {
        if let first = try candidates(db, bus: bus, identity: identity, thread: thread).first {
            if first == session { return true }
            if try live(db, first) { return false }
            // Unknown folder (session missing from the index): nothing restricts, the unfollowed-thread rule applies.
            if let theirs = try self.cwd(db, first).map({ ($0 as NSString).standardizingPath }) {
                guard let cwd, (cwd as NSString).standardizingPath == theirs else { return false }
                AgtLog.shared.info("espace : fil #\(thread) remis à \(session.prefix(8)) (même dossier), sa session \(first.prefix(8)) est fermée")
                return true
            }
        }
        guard let scopes, inScope(scope, scopes),
              try mayHold(db, bus: bus, identity: identity, thread: thread, holder: holder, session: session) else { return false }
        guard let rivals else { return true }
        return BusElection.elect(rivals, scope: scope, text: text) == session
    }

    /// True if `session` can hold this thread: it is its own, or nobody's, or a closed session's, with no reply from this
    /// Mac and no auto-reply.
    static func mayHold(_ db: Database, bus: String, identity: String, thread: String, holder: String?,
                        session: String) throws -> Bool {
        if holder == session { return true }
        if let holder, !holder.isEmpty,
           try Bool.fetchOne(db, sql: "SELECT 1 FROM live_processes WHERE session_id=? LIMIT 1", arguments: [holder]) == true {
            return false
        }
        if try Bool.fetchOne(db, sql: "SELECT 1 FROM bus_autoreplies WHERE bus_id=? AND thread=? LIMIT 1",
                             arguments: [bus, thread]) == true { return false }
        let senders = try String.fetchAll(db, sql: "SELECT DISTINCT sender FROM bus_messages WHERE bus_id=? AND thread=?",
                                          arguments: [bus, thread])
        return !senders.contains { name(of: $0) == identity }
    }

    static func inScope(_ scope: String?, _ mine: Set<String>) -> Bool {
        guard let scope, !scope.isEmpty, scope != "all" else { return true }
        return mine.contains(scope)
    }

    /// Scopes declared by the repository of `cwd`: the first `.agent-bus-scope` going up, `#` comments stripped,
    /// values separated by whitespace or commas. nil when nothing is declared: a session that does not know its
    /// scope receives nothing, not even a message without a scope.
    public static func scopes(from cwd: String?) -> Set<String>? {
        declaredScopes(from: cwd).map(Set.init)
    }

    /// The same, in file order: the first is the scope of a send that does not specify one
    /// (`agco bus send`, like `agent-bus-say.sh`).
    public static func declaredScopes(from cwd: String?) -> [String]? {
        guard let cwd, !cwd.isEmpty else { return nil }
        // Paths as text: for "/", `URL.deletingLastPathComponent` returns "/..", and the climb would never end.
        var dir = (cwd as NSString).standardizingPath
        while true {
            let f = (dir as NSString).appendingPathComponent(".agent-bus-scope")
            if FileManager.default.fileExists(atPath: f) {
                guard let raw = try? String(contentsOfFile: f, encoding: .utf8) else { return nil }
                var vals: [String] = []
                for line in raw.split(separator: "\n") {
                    let kept = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
                    for v in kept.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init) where !vals.contains(v) {
                        vals.append(v)
                    }
                }
                return vals.isEmpty ? nil : vals
            }
            let parent = (dir as NSString).deletingLastPathComponent
            if parent == dir || parent.isEmpty { return nil }
            dir = parent
        }
    }

    /// Scope of a send: the one given, otherwise the first one declared by the repository we write from, like
    /// `agent-bus-say.sh`. Without a scope, a message goes to the recipient's first session that picks it up,
    /// whichever it is. Broadcasting to everyone is still possible: `--scope all`. The warning only applies to a send
    /// from a repository, outside a thread: a reply in a thread goes to the session holding it, and the app has no repository.
    public static func sendScope(_ given: String?, cwd: String?, thread: String?) -> (scope: String?, note: String?) {
        if let given, !given.isEmpty { return (given, nil) }
        if let first = declaredScopes(from: cwd)?.first {
            return (first, L(format: "[agco] scope taken from the repository: [%@] (--scope all for everyone)", first))
        }
        guard cwd?.isEmpty == false, thread?.isEmpty != false else { return (nil, nil) }
        return (nil, L("[agco] WARNING: message with no scope, and this repository declares none: it will go to the recipient's first session that picks it up, whichever it is. Pass --scope <slug>, or --scope all."))
    }

    /// "identité@dépôt#session" → identity.
    static func name(of sender: String) -> String { String(sender.prefix { $0 != "@" && $0 != "#" }) }

    /// "identité@dépôt#session" → session, if present.
    static func tag(of sender: String) -> String? {
        guard let h = sender.lastIndex(of: "#") else { return nil }
        let t = String(sender[sender.index(after: h)...])
        return t.isEmpty ? nil : t
    }
}
