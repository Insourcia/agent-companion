import AgtCore
import Foundation
import GRDB

/// Writes messages and threads (`bus_messages`, `bus_threads`). Only the daemon calls it.
public enum BusStore {
    /// This machine keeps only what concerns it: addressed to it, sent by it, or broadcast to everyone.
    public static func relevant(_ e: BusEnvelope, me: String) -> Bool {
        e.recipient == me || e.recipient == "all" || e.senderName == me
    }

    /// How long a subject, a held thread or a pending message still counts: the lifetime of the scripts' bindings
    /// (`threads/`, 7 days), doubled for named subjects.
    static let week: Int64 = 7 * 86_400_000

    /// Thread of a message.
    /// - Incoming, or broadcast to everyone: the thread is the sending session (`#xxxxxxxx`), as in the scripts' `threads/`.
    /// - Outgoing: the bus format does not say which thread a message replies to. The app takes, in order, whatever
    ///   says it most reliably:
    ///   1. the thread the app designated when sending (`hint`);
    ///   2. the peer's thread that the text cites at its opening (`citedThread`);
    ///   3. the thread where the peer named what the text names at its opening, a subject tag or a merge
    ///      request (`subjectThread`);
    ///   4. the thread of the last message from this peer that the sending session handled, or that it holds
    ///      (the scripts' claims and bindings: the `bus_reply_thread` computation);
    ///   5. the thread where it wrote to the peer within the week, unless that thread moved to another session;
    ///   6. otherwise a thread of its own, where its messages wait for a reply (`adoptPending`, `adoptAnswered`).
    ///
    ///   The binding the script writes right after sending then corrects course (`followBinding`), except for a
    ///   message filed by what it cites or names: the binding only knows "the last message received".
    ///
    /// Never "the last thread of this peer": that was guessing, and a session's first message on another
    /// subject landed in someone else's conversation (seen on 2026-11-26: five messages from four sessions
    /// in a thread that belonged to none of them). The scripts gave up the same guess on 2026-09-30.
    public static func thread(_ db: Database, bus: BusConfig, _ e: BusEnvelope, ts: Int64 = .max, hint: String? = nil,
                              receipts: BusReceipts = .none) throws -> (thread: String, remote: String) {
        if e.senderName != bus.identity || e.recipient == "all" {
            if e.senderName != bus.identity, e.recipient != "all",
               let t = try repliedThread(db, bus: bus, text: e.text, remote: e.senderName, senderTag: e.senderTag) {
                return (t, e.senderName)
            }
            return (e.senderTag ?? e.senderName, e.senderName)
        }
        let remote = e.recipient
        if let hint, !hint.isEmpty,
           try Bool.fetchOne(db, sql: "SELECT 1 FROM bus_threads WHERE bus_id=? AND thread=?", arguments: [bus.name, hint]) == true {
            return (hint, remote)
        }
        // Without a sending session, nothing tells two subjects apart: one thread per peer.
        guard let tag = e.senderTag else { return (remote, remote) }
        if let t = try citedThread(db, bus: bus, text: e.text, remote: remote, tag: tag) { return (t, remote) }
        if let t = try subjectThread(db, bus: bus, text: e.text, remote: remote, ts: ts) { return (t, remote) }
        // Having picked up a message does not hand over the conversation another session on this machine is having
        // in that thread: only a session that already wrote there, or that no other local session precedes there,
        // files its messages there without a designated thread. Without this rule, a session that had merely picked
        // up a message from a thread run by two others filed its messages on another subject there, and took the thread.
        func mayJoin(_ t: String) throws -> Bool { try wrote(db, bus: bus, thread: t, tag: tag, before: ts) || !(try othersWrote(db, bus: bus, thread: t, tag: tag, before: ts)) }
        let held = try heldThreads(db, bus: bus, remote: remote, tag: tag).filter { try mayJoin($0) }
        if let r = receipts.lastReceived(from: remote, by: tag, at: ts, held: Set(held)), try mayJoin(r.thread) { return (r.thread, remote) }
        if let t = held.first { return (t, remote) }
        if let t = try String.fetchOne(db, sql: """
            SELECT m.thread FROM bus_messages m JOIN bus_threads t ON t.bus_id = m.bus_id AND t.thread = m.thread
            WHERE m.bus_id=? AND m.recipient=? AND m.ts <= ? AND m.ts >= ? AND substr(m.sender, -?) = ?
              AND (t.claimed_by IS NULL OR substr(t.claimed_by, 1, ?) = ?)
            ORDER BY m.ts DESC, m.seq DESC LIMIT 1
            """, arguments: [bus.name, remote, ts, ts == .max ? 0 : ts - week, tag.count + 1, "#" + tag, tag.count, tag]) {
            return (t, remote)
        }
        return (ownThread(tag: tag, remote: remote), remote)
    }

    /// Threads of a peer held by a session (script binding), from most recently active to oldest.
    /// True if session `tag` already wrote in `thread` before `ts`.
    static func wrote(_ db: Database, bus: BusConfig, thread: String, tag: String, before ts: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT 1 FROM bus_messages WHERE bus_id=? AND thread=? AND substr(sender, -?) = ? AND ts < ? LIMIT 1
            """, arguments: [bus.name, thread, tag.count + 1, "#" + tag, ts]) == true
    }

    /// True if another session on this machine wrote in `thread` within the week before `ts`.
    static func othersWrote(_ db: Database, bus: BusConfig, thread: String, tag: String, before ts: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT 1 FROM bus_messages WHERE bus_id=? AND thread=? AND recipient != ? AND ts < ? AND ts >= ?
              AND (sender = ? OR sender LIKE ? || '@%' OR sender LIKE ? || '#%') AND sender LIKE '%#%' AND substr(sender, -?) != ? LIMIT 1
            """, arguments: [bus.name, thread, bus.identity, ts, ts == .max ? 0 : ts - week, bus.identity, bus.identity, bus.identity,
                             tag.count + 1, "#" + tag]) == true
    }

    /// Moves an outgoing message out of its thread into a thread of its own, by hand from the app. The name (its
    /// session's thread followed by `s<rowid>`) keeps it out of automatic adoptions, which only look at the
    /// session's thread. If its session keeps nothing in the old thread, it no longer claims it. Returns the new thread.
    @discardableResult
    public static func detach(_ db: Database, bus: BusConfig, stream: String, seq: Int64) throws -> String {
        guard let m = try Row.fetchOne(db, sql: "SELECT rowid, sender, recipient, thread FROM bus_messages WHERE bus_id=? AND stream=? AND seq=?",
                                       arguments: [bus.name, stream, seq]) else { throw BusStoreError.notFound }
        let sender: String = m["sender"] ?? "", remote: String = m["recipient"] ?? "", from: String = m["thread"] ?? ""
        guard remote != "all", let tag = ownTag(sender, bus: bus) else { throw BusStoreError.notOutgoing }
        let to = ownThread(tag: tag, remote: remote) + "s\(m["rowid"] as Int64)"
        try db.execute(sql: "UPDATE bus_messages SET thread=? WHERE rowid=?", arguments: [to, m["rowid"] as Int64])
        try db.execute(sql: "INSERT INTO bus_threads(bus_id, thread, remote, last_read_seq) VALUES(?,?,?,0) ON CONFLICT(bus_id, thread) DO NOTHING",
                       arguments: [bus.name, to, remote])
        if try !wrote(db, bus: bus, thread: from, tag: tag, before: .max) {
            try db.execute(sql: "UPDATE bus_threads SET claimed_by=NULL WHERE bus_id=? AND thread=? AND substr(claimed_by, 1, ?) = ?",
                           arguments: [bus.name, from, tag.count, tag])
        }
        try rebuild(db, bus: bus, thread: from)
        try rebuild(db, bus: bus, thread: to)
        try markRead(db, bus: bus, thread: to)
        return to
    }

    static func heldThreads(_ db: Database, bus: BusConfig, remote: String, tag: String) throws -> [String] {
        try Row.fetchAll(db, sql: """
            SELECT thread, claimed_by FROM bus_threads WHERE bus_id=? AND remote=? AND claimed_by IS NOT NULL ORDER BY updated_at DESC
            """, arguments: [bus.name, remote])
            .filter { ($0["claimed_by"] as String).hasPrefix(tag) }.map { $0["thread"] as String }
    }

    /// Thread of a session on this machine writing to a peer it holds no thread with (`BusThreads.own`).
    public static func ownThread(tag: String, remote: String) -> String { BusThreads.own(tag: tag, remote: remote) }

    /// Session tag of a registered sender, if it is on this machine.
    static func ownTag(_ sender: String, bus: BusConfig) -> String? {
        guard let e = BusEnvelope.parse("2000-01-01 \(sender)>x: ."), e.senderName == bus.identity else { return nil }
        return e.senderTag
    }

    // MARK: What the text says about its thread

    nonisolated(unsafe) private static let subject = try! NSRegularExpression(pattern: #"^\s*\[([a-z0-9]+(?:[-_.][a-z0-9]+)+)\]"#)
    nonisolated(unsafe) private static let reference = try! NSRegularExpression(pattern: #"!([0-9]{2,6})\b"#)

    /// Sessions cited at the opening of a text (`BusThreads.openingCitations`).
    public static func cited(_ text: String) -> [String] { BusThreads.openingCitations(text) }

    /// Subject named at the head of a text (`[landing-hero] …`): how agents follow a subject from one session
    /// to another. A one-word tag (`[data]`, `[landing]`, `[info]`, `[urgent]`) gives the domain or the
    /// kind of message, not its subject: on a real bus, on 11/26, each one covered several conversations.
    public static func label(_ text: String) -> String? {
        let head = String(text.prefix(opening)) as NSString
        guard let m = subject.firstMatch(in: head as String, range: NSRange(location: 0, length: head.length)),
              m.range(at: 1).length <= 40 else { return nil }
        return head.substring(with: m.range(at: 1))
    }

    /// Length of a message's opening: what it names there is its subject. Further in, a merge request is
    /// mentioned in passing ("FAITS : (a) data!530 a été mergée…" in a reply about something else).
    public static let opening = 80

    /// What names the subject of a text: its head tag and the merge requests (`!1805`, `app!2210`) cited in
    /// its first `within` characters. For a message being filed, that is its opening; for the peer's messages,
    /// the whole text: a review request names its merge requests anywhere, and the reply repeats them at the
    /// head ("Re !45 / !2036 : OK sur le fond").
    public static func subjects(_ text: String, within: Int = opening) -> Set<String> {
        let head = String(text.prefix(within)) as NSString
        var out = Set(reference.matches(in: head as String, range: NSRange(location: 0, length: head.length)).map { "!" + head.substring(with: $0.range(at: 1)) })
        if let l = label(text) { out.insert(l) }
        return out
    }

    /// Length read from a peer's message when looking for what it names.
    static let mentions = 4000

    /// The peer's thread that an outgoing message cites at its opening.
    /// Thread an incoming message replies to, when its opening cites the session that opened it (`Re #xxxxxxxx`,
    /// `BusThreads.citingThread`): a thread a session of this Mac opened with the peer, or another of the peer's
    /// sessions' threads. Without it, a reply is filed in the thread of the session that sent it.
    static func repliedThread(_ db: Database, bus: BusConfig, text: String, remote: String, senderTag: String?) throws -> String? {
        for t in cited(text) where t != senderTag {
            for candidate in [BusThreads.own(tag: t, remote: remote), t] {
                if try Bool.fetchOne(db, sql: "SELECT 1 FROM bus_threads WHERE bus_id=? AND thread=? AND remote=?",
                                     arguments: [bus.name, candidate, remote]) == true { return candidate }
            }
        }
        return nil
    }

    static func citedThread(_ db: Database, bus: BusConfig, text: String, remote: String, tag: String) throws -> String? {
        for t in cited(text) where t != tag {
            if try Bool.fetchOne(db, sql: "SELECT 1 FROM bus_threads WHERE bus_id=? AND thread=? AND remote=?",
                                 arguments: [bus.name, t, remote]) == true { return t }
        }
        return nil
    }

    /// Thread where the peer last named a subject this text names at its opening, within two weeks.
    static func subjectThread(_ db: Database, bus: BusConfig, text: String, remote: String, ts: Int64) throws -> String? {
        let names = subjects(text)
        guard !names.isEmpty else { return nil }
        return try incoming(db, bus: bus, remote: remote, from: ts == .max ? 0 : ts - 2 * week, to: ts).last { !$0.subjects.isDisjoint(with: names) }?.thread
    }

    /// A peer's message, reduced to what is needed to attach a question to it.
    struct Incoming { var thread: String; var ts: Int64; var scope: String?; var label: String?; var subjects: Set<String>; var cited: [String] }

    private static func incoming(_ rows: [Row]) -> [Incoming] {
        rows.map { r in
            let text: String = r["text"] ?? "", scope = r["scope"] as String?
            return Incoming(thread: r["thread"] ?? "", ts: r["ts"] ?? 0, scope: scope?.isEmpty == true ? nil : scope, label: label(text),
                            subjects: subjects(text, within: mentions), cited: cited(text))
        }
    }

    /// A peer's messages over a period, in order.
    static func incoming(_ db: Database, bus: BusConfig, remote: String, from: Int64, to: Int64) throws -> [Incoming] {
        incoming(try Row.fetchAll(db, sql: """
            SELECT m.thread, m.ts, m.scope, substr(m.text, 1, \(mentions)) AS text FROM bus_messages m
            JOIN bus_threads t ON t.bus_id = m.bus_id AND t.thread = m.thread
            WHERE m.bus_id=? AND m.recipient=? AND t.remote=? AND m.ts >= ? AND m.ts <= ? ORDER BY m.ts, m.seq
            """, arguments: [bus.name, bus.identity, remote, from, to]))
    }

    /// The peer's messages in a thread, in order.
    static func incoming(_ db: Database, bus: BusConfig, thread: String) throws -> [Incoming] {
        incoming(try Row.fetchAll(db, sql: """
            SELECT thread, ts, scope, substr(text, 1, \(mentions)) AS text FROM bus_messages WHERE bus_id=? AND thread=? AND recipient=? ORDER BY ts, seq
            """, arguments: [bus.name, thread, bus.identity]))
    }

    /// Delay within which a peer's message counts as the reply to a question nothing else attaches it to.
    /// Measured on a real bus on 11/26: actual replies arrived within 2 to 12 minutes, and a message that
    /// arrived 45 minutes later opened another subject.
    static let answerDelay: Int64 = 30 * 60_000

    /// First message from the peer that can answer a message sent at `ts`: arrived within half an hour
    /// (and before `upTo`, when we know how far to look), with no conflicting scope or named subject. Two scopes or
    /// two different subjects are two conversations.
    static func firstAnswer(_ incoming: [Incoming], ts: Int64, upTo: Int64 = .max, scope: String?, label: String?) -> Incoming? {
        func agree(_ a: String?, _ b: String?) -> Bool { a == nil || b == nil || a == b }
        let scope = scope?.isEmpty == true ? nil : scope
        let limit = min(upTo, ts > .max - answerDelay ? .max : ts + answerDelay)
        return incoming.first { $0.ts >= ts && $0.ts <= limit && agree($0.scope, scope) && agree($0.label, label) }
    }

    // MARK: Messages en attente

    /// Why pending messages join a thread.
    public enum Adoption: Sendable {
        /// Their session writes in this thread: follows what the thread can answer.
        case joined
        /// Their session just bound this thread, at this date: the send that bound it follows too (the script binds
        /// right after publishing).
        case bound(at: Int64?)
        /// The peer cites their session there, at this date: everything it had written to the peer before follows.
        case cited(at: Int64)
    }

    /// Messages a session sent to a peer without any thread designating itself wait in that session's
    /// thread. They join `thread` if it can answer them (`firstAnswer`). Returns the number of
    /// messages moved.
    @discardableResult
    public static func adoptPending(_ db: Database, bus: BusConfig, tag: String, remote: String, into thread: String,
                                    _ why: Adoption = .joined) throws -> Int {
        let own = ownThread(tag: tag, remote: remote)
        guard own != thread else { return 0 }
        let pending = try Row.fetchAll(db, sql: """
            SELECT rowid, ts, scope, substr(text, 1, 80) AS text FROM bus_messages WHERE bus_id=? AND thread=? ORDER BY ts, seq
            """, arguments: [bus.name, own])
        guard !pending.isEmpty else { return 0 }
        let replies = try incoming(db, bus: bus, thread: thread)
        var moved = 0
        for m in pending {
            let ts: Int64 = m["ts"] ?? 0
            let answered = { firstAnswer(replies, ts: ts, scope: m["scope"], label: label(m["text"] ?? "")) != nil }
            let follows: Bool
            switch why {
            case .joined: follows = answered()
            case .bound(let at): follows = at.map { ts >= $0 - 120_000 } ?? false || answered()
            case .cited(let at): follows = ts <= at
            }
            guard follows else { continue }
            try db.execute(sql: "UPDATE bus_messages SET thread=? WHERE rowid=?", arguments: [thread, m["rowid"] as Int64])
            moved += 1
        }
        if moved > 0 {
            try rebuild(db, bus: bus, thread: own)
            try rebuild(db, bus: bus, thread: thread)
        }
        return moved
    }

    /// Messages sent to a peer that stayed in their session's thread, over a period.
    static func pending(_ db: Database, bus: BusConfig, remote: String? = nil, from: Int64, to: Int64 = .max) throws
        -> [(rowid: Int64, tag: String, remote: String, thread: String, ts: Int64, scope: String?, text: String)] {
        try Row.fetchAll(db, sql: """
            SELECT rowid, sender, recipient, thread, ts, scope, substr(text, 1, 300) AS text FROM bus_messages
            WHERE bus_id=? AND ts >= ? AND ts <= ? AND recipient != 'all' AND recipient != ? AND (? IS NULL OR recipient = ?) ORDER BY ts, seq
            """, arguments: [bus.name, from, to, bus.identity, remote, remote])
            .compactMap { r in
                let remote: String = r["recipient"] ?? "", thread: String = r["thread"] ?? ""
                guard let tag = ownTag(r["sender"] ?? "", bus: bus), thread == ownThread(tag: tag, remote: remote) else { return nil }
                return (r["rowid"], tag, remote, thread, r["ts"] ?? 0, r["scope"], r["text"] ?? "")
            }
    }

    /// A peer's message arrives naming a subject: pending messages naming the same one, whichever session
    /// they come from, are its question.
    @discardableResult
    static func adoptSubject(_ db: Database, bus: BusConfig, _ names: Set<String>, remote: String, into thread: String, at ts: Int64) throws -> Int {
        guard !names.isEmpty else { return 0 }
        let waiting = try pending(db, bus: bus, remote: remote, from: ts - 2 * week, to: ts).filter { !subjects($0.text).isDisjoint(with: names) }
        for p in waiting { try db.execute(sql: "UPDATE bus_messages SET thread=? WHERE rowid=?", arguments: [thread, p.rowid]) }
        for t in Set(waiting.map(\.thread)) { try rebuild(db, bus: bus, thread: t) }
        if !waiting.isEmpty { try rebuild(db, bus: bus, thread: thread) }
        return waiting.count
    }

    /// Thread where the peer replied to a message left without a thread: among the threads the sending session
    /// holds (script binding) and those it later handled a message from (claim), the one where the
    /// first possible reply arrived (`firstAnswer`).
    static func answeredThread(_ db: Database, bus: BusConfig, receipts: BusReceipts, tag: String, remote: String,
                               ts: Int64, scope: String?, label: String?) throws -> String? {
        var candidates = try heldThreads(db, bus: bus, remote: remote, tag: tag).map { (thread: $0, upTo: Int64.max) }
        candidates += receipts.receivedLater(from: remote, by: tag, after: ts).map { ($0.thread, $0.at + BusReceipts.slack) }
        var best: Incoming?
        for c in candidates {
            guard let a = firstAnswer(try incoming(db, bus: bus, thread: c.thread), ts: ts, upTo: c.upTo, scope: scope, label: label),
                  a.ts < (best?.ts ?? .max) else { continue }
            best = a
        }
        return best?.thread
    }

    /// Periodic pass: a message left in its session's thread joins the thread where the peer replied to it,
    /// as soon as that session has handled the reply. The scripts' files are read outside any
    /// transaction, and only if there are pending messages. Returns the number of messages moved.
    @discardableResult
    public static func adoptAnswered(_ db: DatabasePool, bus: BusConfig, since: Int64) throws -> Int {
        let waiting = try db.read { try pending($0, bus: bus, from: since) }
        guard !waiting.isEmpty else { return 0 }
        let receipts = BusReceipts.read(bus)
        return try db.write { db in
            var touched = Set<String>(), moved = 0
            for p in waiting {
                guard let to = try answeredThread(db, bus: bus, receipts: receipts, tag: p.tag, remote: p.remote, ts: p.ts,
                                                  scope: p.scope, label: label(p.text)) else { continue }
                try db.execute(sql: "UPDATE bus_messages SET thread=? WHERE rowid=? AND thread=?", arguments: [to, p.rowid, p.thread])
                touched.formUnion([p.thread, to])
                moved += 1
            }
            for t in touched { try rebuild(db, bus: bus, thread: t) }
            return moved
        }
    }

    // MARK: Writing

    /// Inserts a message if it is new and relevant. Returns the thread touched, or nil.
    @discardableResult
    public static func insert(_ db: Database, bus: BusConfig, stream: String, seq: Int64, subject: String?,
                              ts: Int64, env e: BusEnvelope, hint: String? = nil, receipts: BusReceipts = .none) throws -> String? {
        guard relevant(e, me: bus.identity) else { return nil }
        if try Bool.fetchOne(db, sql: "SELECT 1 FROM bus_messages WHERE bus_id=? AND stream=? AND seq=?",
                             arguments: [bus.name, stream, seq]) == true { return nil }
        // A log only has day precision: everything the session received that day counts.
        let known = stream.hasSuffix(".log") ? ts + 86_399_999 : ts
        let (thread, remote) = try self.thread(db, bus: bus, e, ts: known, hint: hint, receipts: receipts)
        try db.execute(sql: """
            INSERT INTO bus_messages(bus_id, stream, seq, subject, sender, recipient, thread, kind, ts, text, scope)
            VALUES(?,?,?,?,?,?,?,?,?,?,?)
            """, arguments: [bus.name, stream, seq, subject, e.sender, e.recipient, thread, e.kind, ts, e.text, e.scope])
        try db.execute(sql: "INSERT INTO bus_fts(rowid, text) VALUES(?, ?)", arguments: [db.lastInsertedRowID, e.text])
        try db.execute(sql: """
            INSERT INTO bus_threads(bus_id, thread, remote, last_read_seq) VALUES(?,?,?,0)
            ON CONFLICT(bus_id, thread) DO NOTHING
            """, arguments: [bus.name, thread, remote])
        try refreshClaim(db, bus: bus, thread: thread)
        try rebuild(db, bus: bus, thread: thread)
        if e.recipient != "all" {
            if e.senderName == bus.identity {
                // The session writes in one of the peer's threads: what it had sent before, still pending, follows.
                if let tag = e.senderTag { try adoptPending(db, bus: bus, tag: tag, remote: remote, into: thread) }
            } else {
                // The peer cites a session on this machine, or picks up a named subject: what was pending is the question.
                for tag in cited(e.text) { try adoptPending(db, bus: bus, tag: tag, remote: remote, into: thread, .cited(at: known)) }
                try adoptSubject(db, bus: bus, subjects(e.text, within: mentions), remote: remote, into: thread, at: known)
            }
        }
        return thread
    }

    /// `column` names this Mac (`me`, `me@host`, `me#tag`), as an SQL condition.
    static func mine(_ column: String) -> String {
        "(\(column) = :me OR \(column) LIKE :me || '@%' OR \(column) LIKE :me || '#%')"
    }

    /// Messages of the `bus_threads` row being updated that wait for this Mac's reply: addressed to it (a broadcast to
    /// all does not wait for one), later than both its last message in the thread and the date the user closed the
    /// thread without replying, and that no session of this Mac picked up. Reading the thread does not count: the menu
    /// bar bubble reminds of a message until it is dealt with (2026-12-13). A message delivered to a session in one of
    /// its turns (`room_inbox`, team channels) is dealt with by that session: the bubble is for what needs the user,
    /// a message no session took (2026-12-16). A message that calls for no reply (`[info]`) never waits: it wakes no
    /// session, so it stayed in the queue and kept the bubble lit until the thread was closed by hand (2026-12-29).
    static let awaitingSQL = """
        (SELECT count(*) FROM bus_messages m WHERE m.bus_id=bus_threads.bus_id AND m.thread=bus_threads.thread
           AND \(mine("m.recipient")) AND NOT \(mine("m.sender")) AND NOT \(RoomInbox.callsForNoReplySQL("m.text"))
           AND m.ts > max(coalesce(bus_threads.dismissed_upto, 0),
                          coalesce((SELECT max(o.ts) FROM bus_messages o
                                    WHERE o.bus_id=bus_threads.bus_id AND o.thread=bus_threads.thread AND \(mine("o.sender"))), 0))
           AND NOT EXISTS(SELECT 1 FROM room_inbox i WHERE i.source='bus' AND i.delivered_at IS NOT NULL
                          AND i.ref = \(inboxRef("m"))))
        """

    /// `room_inbox.ref` of a bus message (`BusDelivery.claim`): `<bus>/<stream>/<seq>`, as an SQL expression.
    static func inboxRef(_ m: String) -> String { "\(m).bus_id || '/' || \(m).stream || '/' || \(m).seq" }

    /// Recomputes `awaiting` for the threads of the bus messages behind these `room_inbox` refs: a session just took
    /// them, or they went back to its queue. Returns the number of threads whose count changed.
    @discardableResult
    public static func refreshAwaiting(_ db: Database, bus: BusConfig, refs: [String]) throws -> Int {
        var threads = Set<String>()
        for ref in refs {
            // `<bus>/<stream>/<seq>`: the bus name comes first and may be anything, the last two parts are fixed.
            let parts = ref.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count >= 3, let seq = Int64(parts[parts.count - 1]),
                  parts.dropLast(2).joined(separator: "/") == bus.name else { continue }
            if let t = try String.fetchOne(db, sql: "SELECT thread FROM bus_messages WHERE bus_id=? AND stream=? AND seq=?",
                                           arguments: [bus.name, String(parts[parts.count - 2]), seq]) {
                threads.insert(t)
            }
        }
        var changed = 0
        for t in threads {
            try db.execute(sql: "UPDATE bus_threads SET awaiting=\(awaitingSQL) WHERE bus_id=:bus AND thread=:thread AND awaiting IS NOT \(awaitingSQL)",
                           arguments: ["bus": bus.name, "thread": t, "me": bus.identity])
            changed += db.changesCount
        }
        return changed
    }

    /// Recomputes `awaiting` for every thread of a bus: threads from before the column, or before a rule change.
    public static func recountAwaiting(_ db: Database, bus: BusConfig) throws {
        try db.execute(sql: "UPDATE bus_threads SET awaiting=\(awaitingSQL) WHERE bus_id=:bus", arguments: ["bus": bus.name, "me": bus.identity])
    }

    /// Closes a thread without replying, up to its last message: it no longer waits for a reply until a new message
    /// comes. `upto` puts back a previous date (`nil`: reopens it). Returns the previous date.
    @discardableResult
    public static func dismiss(_ db: Database, bus: BusConfig, thread: String, upto: Int64?? = .none) throws -> Int64? {
        guard let row = try Row.fetchOne(db, sql: "SELECT dismissed_upto FROM bus_threads WHERE bus_id=? AND thread=?",
                                         arguments: [bus.name, thread]) else { throw BusStoreError.threadNotFound }
        let previous: Int64? = row["dismissed_upto"]
        let date: Int64? = try upto ?? Int64.fetchOne(db, sql: "SELECT max(ts) FROM bus_messages WHERE bus_id=? AND thread=?",
                                                       arguments: [bus.name, thread])
        // Two statements: a SET expression reads the row as it was before the UPDATE.
        try db.execute(sql: "UPDATE bus_threads SET dismissed_upto=? WHERE bus_id=? AND thread=?", arguments: [date, bus.name, thread])
        try db.execute(sql: "UPDATE bus_threads SET awaiting=\(awaitingSQL) WHERE bus_id=:bus AND thread=:thread",
                       arguments: ["bus": bus.name, "thread": thread, "me": bus.identity])
        return previous
    }

    /// Recomputes a thread's aggregates from its messages: subject and kind of the first message,
    /// last sequence, unread count (messages received after the read position), messages waiting for a reply.
    public static func rebuild(_ db: Database, bus: BusConfig, thread: String) throws {
        guard let first = try Row.fetchOne(db, sql: """
            SELECT text, kind FROM bus_messages WHERE bus_id=? AND thread=? ORDER BY ts, seq LIMIT 1
            """, arguments: [bus.name, thread]) else {
            try db.execute(sql: "DELETE FROM bus_threads WHERE bus_id=? AND thread=?", arguments: [bus.name, thread])
            return
        }
        let text: String = first["text"] ?? ""
        let subject = String((text.split(separator: "\n").first.map(String.init) ?? text).prefix(120))
        try db.execute(sql: """
            UPDATE bus_threads SET subject=:subject, kind=:kind,
              last_seq=(SELECT max(seq) FROM bus_messages WHERE bus_id=:bus AND thread=:thread AND stream NOT LIKE '%.log'),
              updated_at=(SELECT max(ts) FROM bus_messages WHERE bus_id=:bus AND thread=:thread),
              unread=(SELECT count(*) FROM bus_messages m WHERE m.bus_id=:bus AND m.thread=:thread
                      AND NOT (m.sender = :me OR m.sender LIKE :me || '@%' OR m.sender LIKE :me || '#%')
                      AND m.ts > coalesce(bus_threads.last_read_seq, 0)),
              awaiting=\(awaitingSQL)
            WHERE bus_id=:bus AND thread=:thread
            """, arguments: ["subject": subject, "kind": first["kind"] as String?, "bus": bus.name, "thread": thread, "me": bus.identity])
    }

    /// `claimed_by`: the session the scripts bound to the thread (`threads/<fil>`, read without writing to it).
    /// The team space has no binding files: its claims live in the database (`BusDelivery.claim`), and
    /// re-reading missing files would erase them.
    public static func refreshClaim(_ db: Database, bus: BusConfig, thread: String) throws {
        guard !bus.isTeamChannel, let sid = claim(bus: bus, thread: thread) else { return }
        try db.execute(sql: "UPDATE bus_threads SET claimed_by=? WHERE bus_id=? AND thread=? AND coalesce(claimed_by,'') != coalesce(?, '')",
                       arguments: [sid, bus.name, thread, sid])
    }

    /// Session bound to the thread by the scripts; `nil` if the thread name is not a safe file name.
    static func claim(bus: BusConfig, thread: String) -> String?? {
        guard thread.range(of: "^[A-Za-z0-9]+$", options: .regularExpression) != nil else { return nil }
        let f = bus.dir.appendingPathComponent("threads").appendingPathComponent(thread)
        let sid = (try? String(contentsOf: f, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .some(sid?.isEmpty == true ? nil : sid)
    }

    /// Periodic pass: files are read outside any transaction, and the writer is only taken if a
    /// binding changed (seen on 11/23: under heavy load, the pass held the writer for several seconds).
    /// Returns true if a binding changed.
    @discardableResult
    public static func refreshClaims(_ db: DatabasePool, bus: BusConfig) throws -> Bool {
        guard !bus.isTeamChannel else { return false }
        let rows = try db.read { db in
            try Row.fetchAll(db, sql: "SELECT thread, claimed_by FROM bus_threads WHERE bus_id=?", arguments: [bus.name])
        }
        var changed: [(thread: String, sid: String?, at: Int64?)] = []
        for r in rows {
            let t: String = r["thread"]
            guard let sid = claim(bus: bus, thread: t), sid != (r["claimed_by"] as String?) else { continue }
            changed.append((t, sid, sid == nil ? nil : claimDate(bus: bus, thread: t)))
        }
        guard !changed.isEmpty else { return false }
        try db.write { db in
            for c in changed {
                try db.execute(sql: "UPDATE bus_threads SET claimed_by=? WHERE bus_id=? AND thread=?", arguments: [c.sid, bus.name, c.thread])
                // The session that just bound this thread finds there what it had sent before holding it.
                if let sid = c.sid, sid.count >= 8,
                   let remote = try String.fetchOne(db, sql: "SELECT remote FROM bus_threads WHERE bus_id=? AND thread=?", arguments: [bus.name, c.thread]) {
                    try adoptPending(db, bus: bus, tag: String(sid.prefix(8)), remote: remote, into: c.thread, .bound(at: c.at))
                }
            }
        }
        return true
    }

    /// Date the scripts bound a thread (last write of `threads/<fil>`).
    static func claimDate(bus: BusConfig, thread: String) -> Int64? {
        let f = bus.dir.appendingPathComponent("threads").appendingPathComponent(thread)
        return ((try? FileManager.default.attributesOfItem(atPath: f.path))?[.modificationDate] as? Date).map { Int64($0.timeIntervalSince1970 * 1000) }
    }

    /// Thread bound to a session by the scripts, and the date of its last binding.
    struct Binding { var thread: String; var remote: String; var sid: String; var at: Int64 }

    /// `bus_threads` bindings (`thread, remote, claimed_by` rows), dated by their file.
    static func bindings(_ rows: [Row], bus: BusConfig) -> [Binding] {
        rows.compactMap { r in
            guard let sid = r["claimed_by"] as String?, !sid.isEmpty, let at = claimDate(bus: bus, thread: r["thread"]) else { return nil }
            return Binding(thread: r["thread"], remote: r["remote"] ?? "", sid: sid, at: at)
        }
    }

    /// Bindings that session `tag` wrote for `remote` within the second of a send dated `ts`, closest
    /// first. `agent-bus-say.sh` publishes, then rewrites `threads/<fil>` for the thread it chose (`--thread`, or
    /// what the session had received): a binding dated at the send therefore designates this message's thread.
    static func boundAtSend(_ bindings: [Binding], tag: String, remote: String, ts: Int64) -> [String] {
        bindings.filter { $0.remote == remote && $0.sid.hasPrefix(tag) && $0.at >= ts - 1500 && $0.at <= ts + 3000 }
            .sorted { abs($0.at - ts) < abs($1.at - ts) }.map(\.thread)
    }

    /// After a send: if the script bound a different thread than the one the app filed the message in, the message
    /// joins it. A message that cites its own thread does not move. Returns the thread the message ended up in.
    @discardableResult
    public static func followBinding(_ db: DatabasePool, bus: BusConfig, stream: String, seq: Int64) throws -> String? {
        let found = try db.read { db -> (m: Row, threads: [Row])? in
            guard let m = try Row.fetchOne(db, sql: """
                SELECT rowid, sender, recipient, thread, ts, text FROM bus_messages WHERE bus_id=? AND stream=? AND seq=?
                """, arguments: [bus.name, stream, seq]) else { return nil }
            let remote: String = m["recipient"] ?? ""
            let text: String = m["text"] ?? ""
            guard let tag = ownTag(m["sender"] ?? "", bus: bus), remote != "all",
                  try citedThread(db, bus: bus, text: text, remote: remote, tag: tag) == nil,
                  try subjectThread(db, bus: bus, text: text, remote: remote, ts: m["ts"] ?? 0) != (m["thread"] as String?) else { return nil }
            return (m, try Row.fetchAll(db, sql: """
                SELECT thread, remote, claimed_by FROM bus_threads WHERE bus_id=? AND remote=? AND claimed_by IS NOT NULL
                """, arguments: [bus.name, remote]))
        }
        guard let found, let tag = ownTag(found.m["sender"] ?? "", bus: bus) else { return nil }
        let current: String = found.m["thread"] ?? "", remote: String = found.m["recipient"] ?? ""
        // Two sends within the same second bind two threads: if the current thread is one of them, nothing says better.
        let candidates = boundAtSend(bindings(found.threads, bus: bus), tag: tag, remote: remote, ts: found.m["ts"] ?? 0)
        guard let target = candidates.first, !candidates.contains(current) else { return nil }
        try db.write { db in
            try db.execute(sql: "UPDATE bus_messages SET thread=? WHERE rowid=? AND thread=?", arguments: [target, found.m["rowid"] as Int64, current])
            try rebuild(db, bus: bus, thread: current)
            try rebuild(db, bus: bus, thread: target)
            try adoptPending(db, bus: bus, tag: tag, remote: remote, into: target)
        }
        return target
    }

    /// Marks a thread (or every thread of a bus) read up to its last message.
    public static func markRead(_ db: Database, bus: BusConfig, thread: String?) throws {
        let threads = try thread.map { [$0] } ?? String.fetchAll(db, sql: "SELECT thread FROM bus_threads WHERE bus_id=?", arguments: [bus.name])
        for t in threads {
            try db.execute(sql: """
                UPDATE bus_threads SET last_read_seq=(SELECT max(ts) FROM bus_messages WHERE bus_id=? AND thread=?), unread=0
                WHERE bus_id=? AND thread=?
                """, arguments: [bus.name, t, bus.name, t])
        }
    }

    /// Cold start: `inbox.log` and `sent.log`, read without writing to them. Returns the number of messages added.
    public static func importLogs(_ db: Database, bus: BusConfig) throws -> Int {
        var n = 0
        let receipts = BusReceipts.read(bus)
        for file in ["inbox.log", "sent.log"] {
            for (line, env) in BusLogReader.read(bus.dir.appendingPathComponent(file)) {
                if try insert(db, bus: bus, stream: file, seq: Int64(line), subject: nil, ts: BusLogReader.timestamp(env), env: env,
                              receipts: receipts) != nil { n += 1 }
            }
        }
        return n
    }

    /// The stream responds again: copies read from the logs give way to the stream's messages.
    public static func dropLogRows(_ db: Database, bus: BusConfig) throws {
        let rows = try Row.fetchAll(db, sql: "SELECT rowid, text, thread FROM bus_messages WHERE bus_id=? AND stream LIKE '%.log'", arguments: [bus.name])
        guard !rows.isEmpty else { return }
        for r in rows {
            try db.execute(sql: "INSERT INTO bus_fts(bus_fts, rowid, text) VALUES('delete', ?, ?)", arguments: [r["rowid"] as Int64, r["text"] as String? ?? ""])
        }
        try db.execute(sql: "DELETE FROM bus_messages WHERE bus_id=? AND stream LIKE '%.log'", arguments: [bus.name])
        for t in Set(rows.compactMap { $0["thread"] as String? }) { try rebuild(db, bus: bus, thread: t) }
    }

    // MARK: Reclassement

    /// Outgoing message to move to another thread.
    public struct Refile: Sendable, Equatable {
        /// What designated the new thread.
        public enum Reason: String, Sendable {
            case cited = "il cite ce fil"
            case bound = "le script a lié ce fil à son envoi"
            case subject = "même sujet nommé"
            case answered = "réponse que sa session a reçue"
            case unfiled = "aucun fil ne se désigne"
        }
        public var rowid: Int64
        public var seq: Int64
        public var sender: String
        public var remote: String
        public var from: String
        public var to: String
        public var why: Reason
    }

    /// What to move to undo the old rule, which filed an outgoing message in "the last thread of this peer"
    /// when its session held none. The binding history no longer exists (bindings last 7 days and each send
    /// rewrites its own), and an old claim may have changed hands: a message therefore only moves on
    /// evidence.
    /// - It cites another thread.
    /// - The script bound another thread within the second of its send, it is alone in that second, and the peer
    ///   has not named in its current thread what the message names at its opening.
    /// - It is an intruder: the same other session handled the thread's message before it and the one
    ///   after it, and nothing links its own session to this thread: no claim, binding, citation or named subject.
    ///   It goes where something designates it (a reply citing its session, the same named subject, a reply arriving
    ///   within half an hour in a thread its session holds or has handled), otherwise into a thread of its own.
    ///
    /// Before the oldest claim, nothing proves anything; a bus without claims (local bus, space) is
    /// left untouched.
    public static func refilePlan(_ db: Database, bus: BusConfig, receipts: BusReceipts) throws -> [Refile] {
        guard let start = receipts.firstReceipt else { return [] }
        let threads = try Row.fetchAll(db, sql: "SELECT thread, remote, claimed_by FROM bus_threads WHERE bus_id=?", arguments: [bus.name])
        let holder = Dictionary(threads.compactMap { r in (r["claimed_by"] as String?).map { (r["thread"] as String, $0) } }, uniquingKeysWith: { a, _ in a })
        let bound = bindings(threads, bus: bus)
        struct Sent { var rowid: Int64; var seq: Int64; var sender: String; var tag: String; var remote: String; var thread: String
                      var ts: Int64; var scope: String?; var text: String }
        let sent = try Row.fetchAll(db, sql: """
            SELECT rowid, seq, sender, recipient, thread, ts, scope, substr(text, 1, 300) AS text FROM bus_messages
            WHERE bus_id=? AND ts >= ? AND recipient != 'all' AND recipient != ? ORDER BY ts, seq
            """, arguments: [bus.name, start, bus.identity])
            .compactMap { r -> Sent? in
                let sender: String = r["sender"] ?? ""
                guard let tag = ownTag(sender, bus: bus) else { return nil }
                return Sent(rowid: r["rowid"], seq: r["seq"] ?? 0, sender: sender, tag: tag, remote: r["recipient"] ?? "", thread: r["thread"] ?? "",
                            ts: r["ts"] ?? 0, scope: r["scope"], text: r["text"] ?? "")
            }
        // A binding only designates a message if it is alone in that second.
        var pinned: [String: [Int64]] = [:]
        for m in sent {
            if let t = boundAtSend(bound, tag: m.tag, remote: m.remote, ts: m.ts).first { pinned[m.tag + "|" + t, default: []].append(m.rowid) }
        }
        var replies: [String: [Incoming]] = [:]
        var plan: [Refile] = []
        for m in sent {
            func move(_ to: String, _ why: Refile.Reason) {
                if to != m.thread { plan.append(Refile(rowid: m.rowid, seq: m.seq, sender: m.sender, remote: m.remote, from: m.thread, to: to, why: why)) }
            }
            if let t = try citedThread(db, bus: bus, text: m.text, remote: m.remote, tag: m.tag) { move(t, .cited); continue }
            if replies[m.remote] == nil { replies[m.remote] = try incoming(db, bus: bus, remote: m.remote, from: start - 2 * week, to: .max) }
            let all = replies[m.remote] ?? [], label = label(m.text), names = subjects(m.text)
            func near(_ r: Incoming) -> Bool { abs(r.ts - m.ts) <= 2 * week }
            // The peer named in this thread what the message names at its opening: it belongs here.
            let named = all.contains { $0.thread == m.thread && near($0) && !$0.subjects.isDisjoint(with: names) }
            if !named, let t = boundAtSend(bound, tag: m.tag, remote: m.remote, ts: m.ts).first, pinned[m.tag + "|" + t]?.count == 1 { move(t, .bound); continue }
            let own = ownThread(tag: m.tag, remote: m.remote)
            guard !named, m.thread != own, m.thread != m.tag else { continue }
            // Intruder: the thread's conversation went on with the same other session on both sides of this
            // message, and nothing links its own session to it.
            let claims = receipts.lines.filter { $0.thread == m.thread && $0.session != nil }
            let before = claims.last { ($0.at ?? $0.ts) <= m.ts + BusReceipts.slack }?.session.map { String($0.prefix(8)) }
            let after = claims.first { ($0.at ?? $0.ts) > m.ts + BusReceipts.slack }?.session.map { String($0.prefix(8)) }
            let linked = claims.contains { $0.session?.hasPrefix(m.tag) == true }
                || holder[m.thread]?.hasPrefix(m.tag) == true
                || all.contains { $0.thread == m.thread && $0.cited.contains(m.tag) }
            guard let before, before == after, !linked else { continue }
            if let t = all.first(where: { $0.ts >= m.ts && near($0) && $0.cited.contains(m.tag) })?.thread {
                move(t, .answered)
            } else if let t = all.filter({ near($0) && !$0.subjects.isDisjoint(with: names) }).min(by: { abs($0.ts - m.ts) < abs($1.ts - m.ts) })?.thread {
                move(t, .subject)
            } else if let t = try answeredThread(db, bus: bus, receipts: receipts, tag: m.tag, remote: m.remote, ts: m.ts, scope: m.scope, label: label) {
                move(t, .answered)
            } else {
                move(own, .unfiled)
            }
        }
        return plan
    }

    /// Applies `refilePlan` and returns what was moved.
    @discardableResult
    public static func refile(_ db: Database, bus: BusConfig, receipts: BusReceipts) throws -> [Refile] {
        let plan = try refilePlan(db, bus: bus, receipts: receipts)
        guard !plan.isEmpty else { return [] }
        for m in plan {
            try db.execute(sql: "UPDATE bus_messages SET thread=? WHERE rowid=?", arguments: [m.to, m.rowid])
            try db.execute(sql: """
                INSERT INTO bus_threads(bus_id, thread, remote, last_read_seq) VALUES(?,?,?,0)
                ON CONFLICT(bus_id, thread) DO NOTHING
                """, arguments: [bus.name, m.to, m.remote])
        }
        for t in Set(plan.flatMap { [$0.from, $0.to] }) { try rebuild(db, bus: bus, thread: t) }
        return plan
    }

    /// Next sequence to request from the stream (nil: never read, resume over 30 days).
    public static func nextSeq(_ db: Database, bus: BusConfig) throws -> Int64? {
        try Int64.fetchOne(db, sql: "SELECT max(seq) FROM bus_messages WHERE bus_id=? AND stream=?", arguments: [bus.name, bus.stream]).map { $0 + 1 }
    }
}

public enum BusStoreError: Error, CustomStringConvertible {
    case notFound, notOutgoing, threadNotFound
    public var description: String {
        switch self {
        case .notFound: L("message not found")
        case .threadNotFound: L("thread not found")
        case .notOutgoing: L("only a message sent to a correspondent can change thread")
        }
    }
}
