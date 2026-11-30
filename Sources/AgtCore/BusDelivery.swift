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

    /// Gives a thread to `session` by hand: it follows the thread from now on, and the messages not yet delivered to
    /// the previous holder move to it. Returns the number of messages moved.
    @discardableResult
    public static func hand(_ db: Database, bus: String, thread: String, to session: String, now: Int64 = nowMs()) throws -> Int {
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
        return moved
    }

    /// A session of the index, not deleted, that wrote within the delivery `window`: closed, it still owns its threads.
    static func activeWithinWindow(_ db: Database, _ id: String, now: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT 1 FROM sessions WHERE id=? AND deleted_at IS NULL AND last_message_at >= ?",
                          arguments: [id, now - window]) == true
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
                // An addressed message goes to one session: once delivered, or waiting in an open session's queue, the
                // others leave it without routing it again. Routed again at every watch's poll, one message rewrote the
                // same log line 80 times a minute for 6 hours and kept the database busy (2026-11-30). A message waiting
                // for a closed session stays open to the session that takes the thread over.
                if try Bool.fetchOne(db, sql: """
                    SELECT 1 FROM room_inbox i WHERE i.ref=? AND (i.delivered_at IS NOT NULL
                        OR EXISTS(SELECT 1 FROM live_processes l WHERE l.session_id=i.session_id)) LIMIT 1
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
                                        scopes: scopes, scope: r["scope"], cwd: cwd, text: r["text"] ?? "", rivals: rivals, now: now)
                    let holder: String?
                    switch route {
                    case .mine: holder = session
                    case .keptFor(let other, _): holder = other
                    case .notMine: holder = nil
                    }
                    if let holder {
                        try db.execute(sql: "UPDATE bus_threads SET claimed_by=? WHERE bus_id=? AND thread=?",
                                       arguments: [holder, bus, thread])
                    }
                }
                switch route {
                case .notMine:
                    held[thread] = route
                    continue
                case .keptFor(let other, let why):
                    // The thread's holder sleeps: the message waits in its queue, read when it is resumed.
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
                if let first = try candidates(db, bus: bus, identity: identity, thread: thread).first,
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
    /// 1. The message names a channel (`agco bus topic`) that a session outside the thread holds, that no session of the
    ///    thread holds, and that the thread's conversation never mentioned: it goes to that session.
    /// 2. Several sessions take part in the thread: it goes to the one whose part of the conversation shares the most
    ///    words with it, counting only the words no other part has. The session following the thread keeps it unless
    ///    another part has more than twice its own words: a topic handed from one session to another is still one topic.
    /// nil: the thread's usual rule (`follows`). A message naming a session (`Re #xxxxxxxx`) keeps that rule too.
    /// `queue`: the session is asleep or closed a moment ago, the message waits in its queue; otherwise it takes it on
    /// its next turn or through its watch.
    static func topicRoute(_ db: Database, bus: String, identity: String, thread: String, text: String,
                           rivals: [BusElection.Rival]?, now: Int64) throws -> (session: String, why: String, queue: Bool)? {
        guard let first = try candidates(db, bus: bus, identity: identity, thread: thread).first,
              try namedSession(db, text: text) == nil else { return nil }
        let words = BusElection.words(text).subtracting(BusElection.stopwords)
        guard !words.isEmpty else { return nil }
        let rivals = rivals ?? []
        // Can it receive now (false), later from its queue (true), or not at all (nil)?
        func reach(_ s: String) throws -> Bool? {
            if try live(db, s) { return false }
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
                guard !cw.isDisjoint(with: words), cw.isDisjoint(with: firstWords), let queue = try reach(r.session) else { continue }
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
        /// To a sleeping session tuned to the topic, rather than to the one asking.
        case keptFor(_ session: String, _ why: String?)
        case notMine
    }

    /// Where this thread's messages go, seen from `session`. The thread comes before the scope:
    /// 1. the session following the thread (`candidates`, the first one) receives it, whatever its scope;
    /// 2. if that one is closed but tuned to a channel and among the `rivals`, or wrote within the delivery `window`,
    ///    its messages wait for it; otherwise only a session in the same folder takes it over, warned that the topic
    ///    was another session's (unknown folder: like a thread nobody follows);
    /// 3. a thread nobody follows keeps the old bus's rule: declared scope, a session that may hold it (`mayHold`),
    ///    and among the `rivals`, the elected one (`BusElection`), otherwise the first session to ask.
    static func follows(_ db: Database, bus: String, identity: String, thread: String, holder: String?, session: String,
                        scopes: Set<String>?, scope: String?, cwd: String?, text: String = "",
                        rivals: [BusElection.Rival]? = nil, now: Int64 = nowMs()) throws -> Route {
        if let first = try candidates(db, bus: bus, identity: identity, thread: thread).first {
            if first == session { return .mine(nil) }
            if try live(db, first) { return .notMine }
            if rivals?.contains(where: { $0.session == first && $0.asleep }) == true { return .keptFor(first, nil) }
            // Closed a moment ago (resumed to reload its hooks, quit for the evening): the thread stays with it and its
            // messages wait for its return. Giving them to another session of the same folder handed a conversation to an
            // unrelated session (seen on 2026-11-29: a message meant for the session following the thread reached a
            // study session open in the same folder while the first one was being resumed).
            if try activeWithinWindow(db, first, now: now) { return .keptFor(first, nil) }
            // Unknown folder (session missing from the index): nothing restricts, the unfollowed-thread rule applies.
            if let theirs = try self.cwd(db, first).map({ ($0 as NSString).standardizingPath }) {
                guard let cwd, (cwd as NSString).standardizingPath == theirs else { return .notMine }
                AgtLog.shared.info("espace : fil #\(thread) remis à \(session.prefix(8)) (même dossier), sa session \(first.prefix(8)) est fermée")
                return .mine(L(format: "the session that followed this thread (%@) is closed, the message comes to you because you work in the same folder. Do not take over its topic without the user's agreement.",
                               try title(db, first)))
            }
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

    /// Session of this Mac named at the opening of a message (`Re #xxxxxxxx`, `[fil xxxxxxxx]`, `BusThreads.openingCitations`).
    static func namedSession(_ db: Database, text: String) throws -> String? {
        for tag in BusThreads.openingCitations(text) {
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
