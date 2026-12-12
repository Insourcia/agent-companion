import Foundation
import GRDB

/// Session to deliver a direct team-space message to: the one following its thread (`follower`).
///
/// Only two proofs, in this order: the session that claimed the thread (`bus_threads.claimed_by`), then a
/// session on this Mac that wrote in the thread (the sender's `#<8 caractères>` tag, when it is
/// this Mac's identity). Nothing is inferred from the peer's repository: without proof, the message stays in the app.
/// A closed or sleeping follower keeps its thread: the message waits in its queue and the daemon reopens it
/// (`wakeups`). No other session takes a followed thread over.
public enum BusDelivery {
    /// The session following a thread: the first of `candidates` that is running or still in the index. A session
    /// missing from it (never indexed, deleted) cannot be reopened and no longer holds the thread.
    static func follower(_ db: Database, bus: String, identity: String, thread: String) throws -> String? {
        try candidates(db, bus: bus, identity: identity, thread: thread).first { id in
            try live(db, id)
                || Bool.fetchOne(db, sql: "SELECT 1 FROM sessions WHERE id=? AND deleted_at IS NULL", arguments: [id]) == true
        }
    }

    /// Where a direct message goes as soon as it arrives, whether that session is open or not: the session of another
    /// topic inside the thread (`topicRoute`), otherwise the thread's follower. Closed, the session finds the message
    /// in its queue when the daemon reopens it (`wakeups`). nil: nobody follows the thread, the first session to take
    /// a turn claims it (`claim`).
    public static func arrival(_ db: Database, bus: String, identity: String, thread: String, text: String,
                               rivals: [BusElection.Rival]?, now: Int64 = nowMs()) throws -> (session: String, why: String?)? {
        guard let first = try follower(db, bus: bus, identity: identity, thread: thread) else { return nil }
        if let part = try topicRoute(db, bus: bus, identity: identity, thread: thread, text: text, rivals: rivals, now: now) {
            return (part.session, part.why)
        }
        return (first, nil)
    }

    /// Records the session holding a thread. A hand (`hand`) only stands for the session it was given to: a holder
    /// chosen by the routing never inherits it. Inherited, it put an unrelated session ahead of the ones that had
    /// written in the thread (2026-12-05).
    static func setHolder(_ db: Database, bus: String, thread: String, session: String) throws {
        try db.execute(sql: """
            UPDATE bus_threads SET handed_at = CASE WHEN claimed_by=? THEN handed_at END, claimed_by=?
            WHERE bus_id=? AND thread=?
            """, arguments: [session, session, bus, thread])
    }

    /// Team-space messages waiting in the queue of a session that is not running (`Services.runBusWakeups`).
    public struct Wakeup: Equatable, Sendable {
        public var session: String
        /// The newest of these messages: a session is reopened once per new message, not at every pass.
        public var newest: Int64
        public var author: String
        public var room: String
    }

    /// Delay before reopening a session for its messages: one being resumed by hand (to reload its hooks) is back
    /// by then, and a session that wrote within it is left alone.
    public static let wakeGrace: Int64 = 90_000

    /// Sessions to reopen for the team-space messages waiting in their queue: not running, still in the index, idle
    /// for `grace`, with a message that calls for an answer (not `[info]`, `RoomInbox.wakeContext`) that arrived
    /// between `grace` and the delivery `window` ago.
    public static func wakeups(_ db: Database, now: Int64, grace: Int64 = wakeGrace) throws -> [Wakeup] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT i.id, i.session_id, i.author, i.room_id FROM room_inbox i
            JOIN sessions s ON s.id=i.session_id AND s.deleted_at IS NULL
            WHERE i.source='bus' AND i.delivered_at IS NULL AND substr(i.text, 1, ?) <> ?
              AND i.created_at BETWEEN ? AND ? AND coalesce(s.last_message_at, 0) <= ?
              AND NOT EXISTS(SELECT 1 FROM live_processes l WHERE l.session_id=i.session_id)
            ORDER BY i.id
            """, arguments: [RoomInbox.infoMarker.count, RoomInbox.infoMarker, now - window, now - grace, now - grace])
        var out: [Wakeup] = []
        for r in rows {
            let w = Wakeup(session: r["session_id"], newest: r["id"], author: r["author"], room: r["room_id"])
            if let i = out.firstIndex(where: { $0.session == w.session }) { out[i] = w } else { out.append(w) }
        }
        return out
    }

    /// Sessions following a thread, most reliable first: those on this Mac that wrote in it, from most recent to
    /// oldest, then the one that claimed it. Having written outranks the claim: a session that merely
    /// picked up a message does not follow the conversation another one is having.
    static func candidates(_ db: Database, bus: String, identity: String, thread: String) throws -> [String] {
        var out: [String] = []
        // Given by hand: that session first, whoever wrote in the thread.
        if let handed = try String.fetchOne(db, sql: """
            SELECT claimed_by FROM bus_threads WHERE bus_id=? AND thread=? AND handed_at IS NOT NULL
            """, arguments: [bus, thread]), !handed.isEmpty {
            out.append(handed)
        }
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

    /// Gives a thread to `session` by hand: it follows the thread from now on. The messages waiting in another
    /// session's queue move to it, and the addressed messages it never received since this Mac last wrote in the thread
    /// are copied to its queue, under `why`. Before that copy, a thread given after its holder had read the question
    /// reached its new session without the question (2026-12-12, #c2fc628a). Returns the number of messages moved or
    /// copied.
    @discardableResult
    public static func hand(_ db: Database, bus: String, identity: String, thread: String, to session: String,
                            why: String? = nil, now: Int64 = nowMs()) throws -> Int {
        try db.execute(sql: "INSERT OR IGNORE INTO bus_threads(bus_id, thread) VALUES(?, ?)", arguments: [bus, thread])
        try db.execute(sql: "UPDATE bus_threads SET claimed_by=?, handed_at=? WHERE bus_id=? AND thread=?",
                       arguments: [session, now, bus, thread])
        let room = "\(bus) #\(thread)"
        try db.execute(sql: """
            UPDATE OR IGNORE room_inbox SET session_id=?, route=NULL
            WHERE room_id=? AND source='bus' AND delivered_at IS NULL AND session_id<>?
            """, arguments: [session, room, session])
        let moved = db.changesCount
        // Copies left behind (already in the new holder's queue): delivered nowhere else.
        try db.execute(sql: "DELETE FROM room_inbox WHERE room_id=? AND source='bus' AND delivered_at IS NULL AND session_id<>?",
                       arguments: [room, session])
        var copied = 0
        for m in try unanswered(db, bus: bus, identity: identity, thread: thread) {
            let ref = "\(bus)/\(m["stream"] as String)/\(m["seq"] as Int64)"
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM room_inbox WHERE session_id=? AND ref=?", arguments: [session, ref]) != true
            else { continue }
            _ = try RoomInbox.post(db, room: room, session: session, author: name(of: m["sender"] ?? ""), text: m["text"] ?? "",
                                   now: m["ts"] ?? now, source: "bus", ref: ref,
                                   route: why ?? L("thread handed to you; this message had already reached another session."))
            copied += 1
        }
        return moved + copied
    }

    /// Addressed messages of a thread that came after this Mac last wrote in it, oldest first: the ones still waiting
    /// for an answer.
    static func unanswered(_ db: Database, bus: String, identity: String, thread: String) throws -> [Row] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT stream, seq, sender, recipient, ts, text FROM bus_messages WHERE bus_id=? AND thread=? ORDER BY ts, seq
            """, arguments: [bus, thread])
        let start = (rows.lastIndex { name(of: $0["sender"] ?? "") == identity }).map { $0 + 1 } ?? 0
        return rows[start...].filter { ($0["recipient"] as String?) == identity }
    }

    /// A thread whose holder was chosen before a citation inside a message named a session (`namedSession`), and the
    /// session its opening message cites. Seen on 2026-12-12: a peer agent answered thread #21780b38 from a new thread,
    /// #c2fc628a, citing it mid-sentence, and the word vote gave it to another session.
    public struct CitedHandover: Equatable, Sendable {
        public var thread: String
        public var from: String
        public var to: String
        public var why: String
    }

    /// Threads to give to the session their opening message cites: what the routing would decide now (`follows`), for
    /// threads routed before. Only while the opening message is within the delivery `window`, and only when the holder
    /// was chosen by the routing (not handed), nobody on this Mac wrote in the thread, and the holder wrote nothing to
    /// its author since: a session that answered keeps the conversation, rather than a second one answering again.
    public static func citedHandovers(_ db: Database, bus: String, identity: String, now: Int64 = nowMs()) throws -> [CitedHandover] {
        var out: [CitedHandover] = []
        for r in try Row.fetchAll(db, sql: """
            SELECT t.thread, t.claimed_by FROM bus_threads t
            WHERE t.bus_id=? AND t.claimed_by IS NOT NULL AND t.claimed_by<>'' AND t.handed_at IS NULL
              AND EXISTS(SELECT 1 FROM bus_messages m WHERE m.bus_id=t.bus_id AND m.thread=t.thread AND m.ts>=?)
            """, arguments: [bus, now - window]) {
            let thread: String = r["thread"], holder: String = r["claimed_by"]
            let msgs = try Row.fetchAll(db, sql: "SELECT sender, recipient, ts, text FROM bus_messages WHERE bus_id=? AND thread=? ORDER BY ts, seq",
                                        arguments: [bus, thread])
            guard !msgs.contains(where: { name(of: $0["sender"] ?? "") == identity }),
                  let opening = msgs.first, (opening["recipient"] as String?) == identity,
                  let at: Int64 = opening["ts"], at >= now - window,
                  let cited = try namedSession(db, text: opening["text"] ?? ""), cited != holder else { continue }
            // The holder may have answered the author from its own thread with them.
            let author = name(of: opening["sender"] ?? "")
            let answered = try String.fetchAll(db, sql: "SELECT sender FROM bus_messages WHERE bus_id=? AND recipient=? AND ts>=?",
                                               arguments: [bus, author, at])
                .contains { name(of: $0) == identity && tag(of: $0).map { holder.hasPrefix($0) } == true }
            guard !answered else { continue }
            out.append(CitedHandover(thread: thread, from: holder, to: cited, why: L(format:
                "thread handed to you because its first message cites #%@. It had first gone to session %@, chosen before such a citation counted: that session may have read it already.",
                String(cited.prefix(8)), try title(db, holder))))
        }
        return out
    }

    /// A session of the index, not deleted, that wrote within the delivery `window`: closed, it still owns its threads.
    static func activeWithinWindow(_ db: Database, _ id: String, now: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT 1 FROM sessions WHERE id=? AND deleted_at IS NULL AND last_message_at >= ?",
                          arguments: [id, now - window]) == true
    }

    static func live(_ db: Database, _ id: String) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT 1 FROM live_processes WHERE session_id=? LIMIT 1", arguments: [id]) == true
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
                             rivals: [BusElection.Rival]? = nil, now: Int64 = nowMs()) throws -> Int {
        let rows = try Row.fetchAll(db, sql: """
            SELECT m.stream, m.seq, m.sender, m.recipient, m.thread, m.ts, m.text, m.scope, t.claimed_by
            FROM bus_messages m LEFT JOIN bus_threads t ON t.bus_id=m.bus_id AND t.thread=m.thread
            WHERE m.bus_id=? AND m.ts>=? AND (m.recipient=? OR m.recipient='all') AND m.thread IS NOT NULL
            ORDER BY m.ts, m.seq
            """, arguments: [bus, now - window, identity])
        var posted = 0
        var held: [String: Route] = [:]
        for r in rows {
            let sender: String = r["sender"] ?? ""
            let thread: String = r["thread"]
            guard name(of: sender) != identity else { continue }
            let ref = "\(bus)/\(r["stream"] as String)/\(r["seq"] as Int64)"
            if try Bool.fetchOne(db, sql: "SELECT 1 FROM room_inbox WHERE session_id=? AND ref=?", arguments: [session, ref]) == true {
                continue
            }
            var note: String?
            if (r["recipient"] as String?) != "all" {
                // An addressed message goes to one session: once delivered, or waiting in the queue of a session that
                // is open or can be reopened, the others leave it without routing it again. Routed again at every
                // watch's poll, one message rewrote the same log line 80 times a minute for 6 hours and kept the
                // database busy (2026-11-30). Only a queue nobody can reopen (session gone from the index) is routed again.
                if try Bool.fetchOne(db, sql: """
                    SELECT 1 FROM room_inbox i WHERE i.ref=? AND (i.delivered_at IS NOT NULL
                        OR EXISTS(SELECT 1 FROM live_processes l WHERE l.session_id=i.session_id)
                        OR EXISTS(SELECT 1 FROM sessions s WHERE s.id=i.session_id AND s.deleted_at IS NULL)) LIMIT 1
                    """, arguments: [ref]) == true {
                    continue
                }
                // Another topic inside a followed thread: this message only goes elsewhere, the thread's holder is unchanged.
                if let part = try topicRoute(db, bus: bus, identity: identity, thread: thread, text: r["text"] ?? "",
                                             rivals: rivals, now: now) {
                    if part.session != session {
                        if part.queue, try Bool.fetchOne(db, sql: "SELECT 1 FROM room_inbox WHERE session_id=? AND ref=?",
                                                         arguments: [part.session, ref]) != true {
                            _ = try RoomInbox.post(db, room: "\(bus) #\(thread)", session: part.session, author: name(of: sender),
                                                   text: r["text"] ?? "", now: r["ts"] ?? now, source: "bus", ref: ref, route: part.why)
                        }
                        continue
                    }
                    _ = try RoomInbox.post(db, room: "\(bus) #\(thread)", session: session, author: name(of: sender),
                                           text: r["text"] ?? "", now: r["ts"] ?? now, source: "bus", ref: ref, route: part.why)
                    posted += 1
                    continue
                }
                let route: Route
                if let known = held[thread] {
                    route = known
                } else {
                    route = try follows(db, bus: bus, identity: identity, thread: thread, holder: r["claimed_by"], session: session,
                                        scopes: scopes, scope: r["scope"], text: r["text"] ?? "", rivals: rivals)
                    let holder: String?
                    switch route {
                    case .mine: holder = session
                    case .keptFor(let other, _): holder = other
                    case .notMine: holder = nil
                    }
                    if let holder { try setHolder(db, bus: bus, thread: thread, session: holder) }
                }
                switch route {
                case .notMine:
                    held[thread] = route
                    continue
                case .keptFor(let other, let why):
                    // The thread's holder is closed or asleep: the message waits in its queue, read when the daemon
                    // reopens it (`wakeups`) or when it is resumed by hand.
                    if try Bool.fetchOne(db, sql: "SELECT 1 FROM room_inbox WHERE session_id=? AND ref=?",
                                         arguments: [other, ref]) != true {
                        _ = try RoomInbox.post(db, room: "\(bus) #\(thread)", session: other, author: name(of: sender),
                                               text: r["text"] ?? "", now: r["ts"] ?? now, source: "bus", ref: ref, route: why)
                    }
                    held[thread] = .keptFor(other, nil)
                    continue
                case .mine(let why):
                    note = why
                    held[thread] = .mine(nil)
                }
            } else {
                // A broadcast in a thread a live session of this Mac follows goes to that session only: it is the
                // conversation's next message, and every other woken session could reply and take the thread over
                // (seen on 2026-11-29: a broadcast in a followed thread woke a second session, which replied).
                if let first = try follower(db, bus: bus, identity: identity, thread: thread),
                   first != session, try live(db, first) { continue }
                guard let scopes, inScope(r["scope"], scopes) else { continue }
            }
            _ = try RoomInbox.post(db, room: "\(bus) #\(thread)", session: session, author: name(of: sender),
                                   text: r["text"] ?? "", now: r["ts"] ?? now, source: "bus", ref: ref, route: note)
            posted += 1
        }
        return posted
    }

    /// Sessions of this Mac taking part in a thread: those following it (`candidates`, in that order), then those it
    /// delivered an addressed message to, most recent first. After a thread was given by hand, only what came after
    /// counts.
    public static func participants(_ db: Database, bus: String, identity: String, thread: String) throws -> [String] {
        var out = try candidates(db, bus: bus, identity: identity, thread: thread)
        let since = try Int64.fetchOne(db, sql: "SELECT handed_at FROM bus_threads WHERE bus_id=? AND thread=?",
                                       arguments: [bus, thread]) ?? 0
        for s in try String.fetchAll(db, sql: """
            SELECT i.session_id FROM room_inbox i
            JOIN bus_messages m ON i.ref = m.bus_id || '/' || m.stream || '/' || m.seq
            WHERE i.room_id=? AND i.source='bus' AND m.recipient != 'all' AND i.created_at >= ?
            GROUP BY i.session_id ORDER BY max(i.created_at) DESC
            """, arguments: ["\(bus) #\(thread)", since]) where !out.contains(s) {
            out.append(s)
        }
        return out
    }

    /// Another open session of this Mac takes part in the thread, while `session` does not: replying or acting from
    /// `session` would take the thread from it. nil when `session` takes part, or when no participant is open (a
    /// session that changed identifier after `/clear` keeps its process, so its old identifier is never "open").
    public static func followedElsewhere(_ db: Database, bus: String, identity: String, thread: String,
                                         session: String) throws -> String? {
        let parts = try participants(db, bus: bus, identity: identity, thread: thread)
        if parts.contains(where: { $0 == session || session.hasPrefix($0) || $0.hasPrefix(session) }) { return nil }
        return try parts.first { try live(db, $0) }
    }

    /// Words of a thread on the side of one session: the addressed messages delivered to it, the ones it sent, its title.
    static func threadWords(_ db: Database, bus: String, identity: String, thread: String, session: String) throws -> Set<String> {
        var texts = try String.fetchAll(db, sql: """
            SELECT m.text FROM room_inbox i
            JOIN bus_messages m ON i.ref = m.bus_id || '/' || m.stream || '/' || m.seq
            WHERE i.room_id=? AND i.source='bus' AND i.session_id=? AND m.recipient != 'all'
            """, arguments: ["\(bus) #\(thread)", session])
        for r in try Row.fetchAll(db, sql: "SELECT sender, text FROM bus_messages WHERE bus_id=? AND thread=?", arguments: [bus, thread]) {
            let sender: String = r["sender"] ?? ""
            guard name(of: sender) == identity, let tag = tag(of: sender), session.hasPrefix(tag) else { continue }
            texts.append(r["text"] ?? "")
        }
        texts.append(try String.fetchOne(db, sql: "SELECT coalesce(cc_custom_title, cc_ai_title, '') FROM sessions WHERE id=?",
                                         arguments: [session]) ?? "")
        return texts.reduce(into: Set<String>()) { $0.formUnion(BusElection.words($1)) }
    }

    /// A message of a followed thread that belongs to another topic than the thread's, and the session it goes to.
    /// A remote session writes all its messages in one thread (the thread is its identifier), whatever the topic: on
    /// 2026-11-30 a question on the team bus arrived in the thread of a map question, and its session got it.
    /// 1. The message names a channel (`agco bus topic`), all its words, that a session outside the thread holds, that no
    ///    session of the thread holds, and that the thread's conversation never mentioned: it goes to that session.
    /// 2. Several sessions take part in the thread: it goes to the one whose part of the conversation shares the most
    ///    words with it, counting only the words no other part has. The session following the thread keeps it unless
    ///    another part has more than twice its own words: a topic handed from one session to another is still one topic.
    /// nil: the thread's usual rule (`follows`). A message naming a session or the thread itself (`Re #xxxxxxxx`) keeps
    /// that rule too.
    /// `queue`: the session is not running (the follower, asleep or closed a moment ago), the message waits in its queue;
    /// otherwise it takes it on its next turn or through its watch.
    static func topicRoute(_ db: Database, bus: String, identity: String, thread: String, text: String,
                           rivals: [BusElection.Rival]?, now: Int64) throws -> (session: String, why: String, queue: Bool)? {
        guard let first = try follower(db, bus: bus, identity: identity, thread: thread),
              try namedSession(db, text: text) == nil else { return nil }
        // `Re #<thread>`: the sender answers this very thread, its topic is the thread's (2026-12-05: Victor's
        // "Re #6b7601bc … l'essai staging" went to the session holding the channel "essai-reveil").
        if BusThreads.openingCitations(text).contains(where: { thread.hasPrefix($0) || $0.hasPrefix(thread) }) { return nil }
        let words = BusElection.words(text).subtracting(BusElection.stopwords)
        guard !words.isEmpty else { return nil }
        // A channel is named when all its words appear: one common word of a two-word channel ("essai" of
        // "essai-reveil") is not its topic.
        let tokens = BusElection.channelWords(text)
        let rivals = rivals ?? []
        // Can it receive now (false), later from its queue (true), or not at all (nil)? The follower always competes,
        // closed or not: it is reopened for its messages. Left out, its part of the thread no longer counted, and any
        // open participant with a word of its own took the message.
        func reach(_ s: String) throws -> Bool? {
            if try live(db, s) { return false }
            if s == first { return true }
            if rivals.contains(where: { $0.session == s && $0.asleep }) { return true }
            if try activeWithinWindow(db, s, now: now) { return true }
            return nil
        }
        let parts = try participants(db, bus: bus, identity: identity, thread: thread)
        let firstWords = try threadWords(db, bus: bus, identity: identity, thread: thread, session: first)
        let heldInThread = Set(rivals.filter { parts.contains($0.session) }.flatMap(\.channels))
        for r in rivals.sorted(by: { $0.session < $1.session }) where !parts.contains(r.session) {
            for c in r.channels where !heldInThread.contains(c) {
                let cw = BusElection.channelWords(c)
                guard !cw.isEmpty, cw.isSubset(of: tokens), !cw.isDisjoint(with: words), cw.isDisjoint(with: firstWords), let queue = try reach(r.session) else { continue }
                var why = L(format: "this message arrived in thread #%@, which session %@ follows, but it names the channel “%@” you hold: it comes to you, and the rest of the thread stays with that session. Answer this topic only.",
                            thread, try title(db, first), c)
                if let wait = r.waiting[c] {
                    why += " " + L(format: "This topic waits for the user's decision (%@): report the message to the user, do not act on it.",
                                   wait.isEmpty ? L("no detail given") : wait)
                }
                AgtLog.shared.info("espace : fil #\(thread), message remis à \(r.session.prefix(8)) (canal \(c)), le fil reste à \(first.prefix(8))")
                return (r.session, why, queue)
            }
        }
        let reachable = try parts.compactMap { s in try reach(s).map { (session: s, queue: $0) } }
        guard reachable.count >= 2 else { return nil }
        let sides = try reachable.map { try threadWords(db, bus: bus, identity: identity, thread: thread, session: $0.session) }
        // Words only one part has: a word two parts share sets neither apart. Removing only the words common to every
        // part let a third participant lower the bar, and a topic handed from one session to another looked like two
        // topics: the session that handled the OCR the day before outscored the one following it, 13 words to 12, and
        // took Victor's go (2026-11-30).
        let own = sides.indices.map { i in
            sides.indices.filter { $0 != i }.reduce(sides[i]) { $0.subtracting(sides[$1]) }.intersection(words).sorted()
        }
        var best: (index: Int, shared: [String])?
        for (i, shared) in own.enumerated() where shared.count > (best?.shared.count ?? 0) { best = (i, shared) }
        guard let best, reachable[best.index].session != first else { return nil }
        // Taking a message from the session that follows the thread takes a clear margin: more than twice its own words.
        let held = reachable.firstIndex { $0.session == first }.map { own[$0].count } ?? 0
        guard best.shared.count > 2 * held else { return nil }
        let target = reachable[best.index]
        AgtLog.shared.info("espace : fil #\(thread), message remis à \(target.session.prefix(8)) (mots \(best.shared.joined(separator: ","))), le fil reste à \(first.prefix(8))")
        return (target.session,
                L(format: "this message continues the part of thread #%@ you handled (words in common: %@); the rest of the thread is followed by session %@.",
                  thread, best.shared.joined(separator: ", "), try title(db, first)),
                target.queue)
    }

    /// Where an addressed message goes, seen from the session asking. `why` is written above the message when the
    /// session gets a thread it did not follow (`RoomInbox.Pending.route`), once per thread.
    enum Route: Equatable {
        case mine(_ why: String?)
        /// To a session that is closed or asleep, rather than to the one asking: the message waits in its queue and the
        /// daemon reopens it (`wakeups`).
        case keptFor(_ session: String, _ why: String?)
        case notMine
    }

    /// Where this thread's messages go, seen from `session`. The thread comes before the scope:
    /// 1. the session following the thread (`follower`) receives it, whatever its scope;
    /// 2. closed or asleep, however long ago, it keeps the thread: its messages wait in its queue and the daemon reopens
    ///    it. No other session takes it over, not even one in the same folder: that fallback gave a topic to unrelated
    ///    sessions, twice in a row on 2026-11-29 and 2026-12-05 (a crawler question reached a DNS session);
    /// 3. a thread nobody follows keeps the old bus's rule: declared scope, a session that may hold it (`mayHold`),
    ///    and among the `rivals`, the elected one (`BusElection`), otherwise the first session to ask.
    static func follows(_ db: Database, bus: String, identity: String, thread: String, holder: String?, session: String,
                        scopes: Set<String>?, scope: String?, text: String = "",
                        rivals: [BusElection.Rival]? = nil) throws -> Route {
        if let first = try follower(db, bus: bus, identity: identity, thread: thread) {
            if first == session { return .mine(nil) }
            if try live(db, first) { return .notMine }
            return .keptFor(first, nil)
        }
        // Addressed to a session of this Mac by name (`Re #xxxxxxxx` at its opening, `agco bus send --to-session`).
        if let named = try namedSession(db, text: text) {
            if named == session { return .mine(L("new thread, addressed to you by name.")) }
            if try live(db, named) { return .notMine }
            return .keptFor(named, L("new thread, addressed to you by name, kept while you were asleep."))
        }
        guard let scopes, inScope(scope, scopes),
              try mayHold(db, bus: bus, identity: identity, thread: thread, holder: holder, session: session) else { return .notMine }
        guard let rivals else { return .mine(nil) }
        guard let (elected, reason) = BusElection.election(rivals, scope: scope, text: text) else { return .notMine }
        var why = routeNote(reason, scope: scope)
        if case .channel(let c) = reason, let wait = rivals.first(where: { $0.session == elected })?.waiting[c] {
            why += " " + L(format: "This topic waits for the user's decision (%@): report the message to the user, do not act on it.",
                           wait.isEmpty ? L("no detail given") : wait)
        }
        if elected == session { return .mine(why) }
        if rivals.contains(where: { $0.session == elected && $0.asleep }) {
            return .keptFor(elected, L(format: "kept for you while you were asleep: %@", why))
        }
        return .notMine
    }

    /// Session of this Mac a message names: at its opening (`Re #xxxxxxxx`, `[fil xxxxxxxx]`, `BusThreads.openingCitations`),
    /// otherwise by the one tag it cites (`BusThreads.soleCitation`).
    static func namedSession(_ db: Database, text: String) throws -> String? {
        let opening = BusThreads.openingCitations(text)
        // No anchor at the opening: a single citation further on still names the session it replies to.
        for tag in opening.isEmpty ? BusThreads.soleCitation(text).map { [$0] } ?? [] : opening {
            if let id = try String.fetchOne(db, sql: """
                SELECT id FROM sessions WHERE id LIKE ? || '%' ESCAPE '\\' AND deleted_at IS NULL ORDER BY last_message_at DESC LIMIT 1
                """, arguments: [likeLiteral(tag)]) { return id }
        }
        return nil
    }

    static func routeNote(_ reason: BusElection.Reason, scope: String?) -> String {
        switch reason {
        case .channel(let c): return L(format: "new thread, given to you because you listen to the channel “%@”.", c)
        case .words(let w):
            return L(format: "new thread, given to you because your title, folder or channels share these words with it: %@. If the topic belongs to another session, tell the user instead of taking it.",
                     w.joined(separator: ", "))
        case .scopeOnly:
            return L(format: "new thread, given to you only because your repository is in its scope (%@), with no word in common. If the topic belongs to another session, tell the user instead of taking it.",
                     scope ?? "")
        }
    }

    /// Title of a session for a routing note, its identifier when it has none.
    static func title(_ db: Database, _ id: String) throws -> String {
        let t = try String.fetchOne(db, sql: "SELECT coalesce(cc_custom_title, cc_ai_title) FROM sessions WHERE id=?", arguments: [id])
        return t.map { "“\($0)”, \(id.prefix(8))" } ?? String(id.prefix(8))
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
