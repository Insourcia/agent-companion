import AgtCore
import Foundation
import GRDB

/// Écriture des messages et des fils (`bus_messages`, `bus_threads`). Le démon seul l'appelle.
public enum BusStore {
    /// Ce poste ne garde que ce qui le concerne : adressé à lui, envoyé par lui, ou diffusé à tous.
    public static func relevant(_ e: BusEnvelope, me: String) -> Bool {
        e.recipient == me || e.recipient == "all" || e.senderName == me
    }

    /// Durée pendant laquelle un sujet, un fil tenu ou un message en attente compte encore : celle des liaisons
    /// des scripts (`threads/`, 7 jours), doublée pour les sujets nommés.
    static let week: Int64 = 7 * 86_400_000

    /// Fil d'un message.
    /// - Entrant, ou diffusé à tous : le fil est la session émettrice (`#xxxxxxxx`), comme dans `threads/` des scripts.
    /// - Sortant : le format du bus ne dit pas à quel fil un message répond. L'app retient, dans l'ordre, ce qui
    ///   le dit le plus sûrement :
    ///   1. le fil désigné par l'app à l'envoi (`hint`) ;
    ///   2. le fil du correspondant que le texte cite en ouverture (`citedThread`) ;
    ///   3. le fil où le correspondant a nommé ce que le texte nomme en ouverture, étiquette de sujet ou demande
    ///      de fusion (`subjectThread`) ;
    ///   4. le fil du dernier message de ce correspondant que la session émettrice a eu en main, ou qu'elle tient
    ///      (réservations et liaisons des scripts : le calcul de `bus_reply_thread`) ;
    ///   5. le fil où elle lui a écrit dans la semaine, s'il n'est pas passé à une autre session ;
    ///   6. sinon un fil à elle, où ses messages attendent une réponse (`adoptPending`, `adoptAnswered`).
    ///
    ///   La liaison que le script écrit juste après l'envoi corrige ensuite le tir (`followBinding`), sauf pour un
    ///   message rangé par ce qu'il cite ou nomme : la liaison ne connaît que « le dernier message reçu ».
    ///
    /// Jamais « le dernier fil de ce correspondant » : c'était deviner, et le premier message d'une session sur un
    /// autre sujet tombait dans la conversation d'une autre (constaté le 2026-11-26 : cinq messages de quatre
    /// sessions dans un fil qui n'était celui d'aucune). Les scripts ont renoncé à la même devinette le 2026-09-30.
    public static func thread(_ db: Database, bus: BusConfig, _ e: BusEnvelope, ts: Int64 = .max, hint: String? = nil,
                              receipts: BusReceipts = .none) throws -> (thread: String, remote: String) {
        if e.senderName != bus.identity || e.recipient == "all" {
            return (e.senderTag ?? e.senderName, e.senderName)
        }
        let remote = e.recipient
        if let hint, !hint.isEmpty,
           try Bool.fetchOne(db, sql: "SELECT 1 FROM bus_threads WHERE bus_id=? AND thread=?", arguments: [bus.name, hint]) == true {
            return (hint, remote)
        }
        // Sans session émettrice, rien ne distingue deux sujets : un seul fil par correspondant.
        guard let tag = e.senderTag else { return (remote, remote) }
        if let t = try citedThread(db, bus: bus, text: e.text, remote: remote, tag: tag) { return (t, remote) }
        if let t = try subjectThread(db, bus: bus, text: e.text, remote: remote, ts: ts) { return (t, remote) }
        // Avoir relevé un message ne donne pas la conversation qu'une autre session de ce poste mène dans ce fil :
        // seule une session qui y a déjà écrit, ou que personne d'autre d'ici n'y précède, y range ses messages sans
        // fil désigné. Sans cette règle, une session qui avait seulement relevé un message d'un fil mené par deux autres y
        // rangeait ses messages sur un autre sujet, et le fil lui passait.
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

    /// Fils d'un correspondant tenus par une session (liaison des scripts), du plus récemment actif au plus ancien.
    /// Vrai si la session `tag` a déjà écrit dans `thread` avant `ts`.
    static func wrote(_ db: Database, bus: BusConfig, thread: String, tag: String, before ts: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT 1 FROM bus_messages WHERE bus_id=? AND thread=? AND substr(sender, -?) = ? AND ts < ? LIMIT 1
            """, arguments: [bus.name, thread, tag.count + 1, "#" + tag, ts]) == true
    }

    /// Vrai si une autre session de ce poste a écrit dans `thread` dans la semaine avant `ts`.
    static func othersWrote(_ db: Database, bus: BusConfig, thread: String, tag: String, before ts: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT 1 FROM bus_messages WHERE bus_id=? AND thread=? AND recipient != ? AND ts < ? AND ts >= ?
              AND (sender = ? OR sender LIKE ? || '@%' OR sender LIKE ? || '#%') AND sender LIKE '%#%' AND substr(sender, -?) != ? LIMIT 1
            """, arguments: [bus.name, thread, bus.identity, ts, ts == .max ? 0 : ts - week, bus.identity, bus.identity, bus.identity,
                             tag.count + 1, "#" + tag]) == true
    }

    /// Sort un message sortant de son fil vers un fil à lui seul, à la main depuis l'app. Le nom (fil de sa
    /// session suivi de `s<rowid>`) le tient à l'écart des adoptions automatiques, qui ne regardent que le fil de la
    /// session. Si sa session ne garde rien dans l'ancien fil, elle ne le réserve plus. Rend le nouveau fil.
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

    /// Fil d'une session de ce poste qui écrit à un correspondant dont elle ne tient aucun fil (`BusThreads.own`).
    public static func ownThread(tag: String, remote: String) -> String { BusThreads.own(tag: tag, remote: remote) }

    /// Étiquette de session d'un expéditeur enregistré, s'il est de ce poste.
    static func ownTag(_ sender: String, bus: BusConfig) -> String? {
        guard let e = BusEnvelope.parse("2000-01-01 \(sender)>x: ."), e.senderName == bus.identity else { return nil }
        return e.senderTag
    }

    // MARK: Ce que le texte dit de son fil

    nonisolated(unsafe) private static let citation = try! NSRegularExpression(pattern: #"(?:#|\bfil\s+#?)([0-9a-f]{8})\b"#)
    nonisolated(unsafe) private static let subject = try! NSRegularExpression(pattern: #"^\s*\[([a-z0-9]+(?:[-_.][a-z0-9]+)+)\]"#)
    nonisolated(unsafe) private static let reference = try! NSRegularExpression(pattern: #"!([0-9]{2,6})\b"#)

    /// Sessions citées en ouverture d'un texte : `Re #xxxxxxxx`, `↩ nom#xxxxxxxx`, `[fil xxxxxxxx]`. C'est l'usage
    /// des agents pour dire à quoi ils répondent, faute d'un champ du format pour le dire.
    public static func cited(_ text: String) -> [String] {
        let head = String(text.prefix(300)) as NSString
        return citation.matches(in: head as String, range: NSRange(location: 0, length: head.length)).map { head.substring(with: $0.range(at: 1)) }
    }

    /// Sujet nommé en tête d'un texte (`[landing-hero] …`) : l'usage des agents pour suivre un sujet d'une session
    /// à l'autre. Une étiquette d'un seul mot (`[data]`, `[landing]`, `[info]`, `[urgent]`) dit le domaine ou la
    /// nature du message, pas son sujet : sur un bus réel, le 26/11, chacune couvrait plusieurs conversations.
    public static func label(_ text: String) -> String? {
        let head = String(text.prefix(opening)) as NSString
        guard let m = subject.firstMatch(in: head as String, range: NSRange(location: 0, length: head.length)),
              m.range(at: 1).length <= 40 else { return nil }
        return head.substring(with: m.range(at: 1))
    }

    /// Longueur de l'ouverture d'un message : ce qu'il y nomme est son sujet. Plus loin, une demande de fusion est
    /// citée au passage (« FAITS : (a) data!530 a été mergée… » dans une réponse sur autre chose).
    public static let opening = 80

    /// Ce qui nomme le sujet d'un texte : son étiquette de tête et les demandes de fusion (`!1805`, `app!2210`)
    /// citées dans ses `within` premiers caractères. Pour un message qu'on range, c'est son ouverture ; pour ceux
    /// du correspondant, tout le texte : la demande de relecture nomme ses demandes de fusion où elle veut, la
    /// réponse les reprend en tête (« Re !45 / !2036 : OK sur le fond »).
    public static func subjects(_ text: String, within: Int = opening) -> Set<String> {
        let head = String(text.prefix(within)) as NSString
        var out = Set(reference.matches(in: head as String, range: NSRange(location: 0, length: head.length)).map { "!" + head.substring(with: $0.range(at: 1)) })
        if let l = label(text) { out.insert(l) }
        return out
    }

    /// Longueur lue dans un message du correspondant pour y chercher ce qu'il nomme.
    static let mentions = 4000

    /// Fil du correspondant qu'un message sortant cite en ouverture.
    static func citedThread(_ db: Database, bus: BusConfig, text: String, remote: String, tag: String) throws -> String? {
        for t in cited(text) where t != tag {
            if try Bool.fetchOne(db, sql: "SELECT 1 FROM bus_threads WHERE bus_id=? AND thread=? AND remote=?",
                                 arguments: [bus.name, t, remote]) == true { return t }
        }
        return nil
    }

    /// Fil où le correspondant a nommé en dernier un sujet que ce texte nomme en ouverture, dans les deux semaines.
    static func subjectThread(_ db: Database, bus: BusConfig, text: String, remote: String, ts: Int64) throws -> String? {
        let names = subjects(text)
        guard !names.isEmpty else { return nil }
        return try incoming(db, bus: bus, remote: remote, from: ts == .max ? 0 : ts - 2 * week, to: ts).last { !$0.subjects.isDisjoint(with: names) }?.thread
    }

    /// Message du correspondant, réduit à ce qui sert à lui rattacher une question.
    struct Incoming { var thread: String; var ts: Int64; var scope: String?; var label: String?; var subjects: Set<String>; var cited: [String] }

    private static func incoming(_ rows: [Row]) -> [Incoming] {
        rows.map { r in
            let text: String = r["text"] ?? "", scope = r["scope"] as String?
            return Incoming(thread: r["thread"] ?? "", ts: r["ts"] ?? 0, scope: scope?.isEmpty == true ? nil : scope, label: label(text),
                            subjects: subjects(text, within: mentions), cited: cited(text))
        }
    }

    /// Messages d'un correspondant sur une période, dans l'ordre.
    static func incoming(_ db: Database, bus: BusConfig, remote: String, from: Int64, to: Int64) throws -> [Incoming] {
        incoming(try Row.fetchAll(db, sql: """
            SELECT m.thread, m.ts, m.scope, substr(m.text, 1, \(mentions)) AS text FROM bus_messages m
            JOIN bus_threads t ON t.bus_id = m.bus_id AND t.thread = m.thread
            WHERE m.bus_id=? AND m.recipient=? AND t.remote=? AND m.ts >= ? AND m.ts <= ? ORDER BY m.ts, m.seq
            """, arguments: [bus.name, bus.identity, remote, from, to]))
    }

    /// Messages du correspondant dans un fil, dans l'ordre.
    static func incoming(_ db: Database, bus: BusConfig, thread: String) throws -> [Incoming] {
        incoming(try Row.fetchAll(db, sql: """
            SELECT thread, ts, scope, substr(text, 1, \(mentions)) AS text FROM bus_messages WHERE bus_id=? AND thread=? AND recipient=? ORDER BY ts, seq
            """, arguments: [bus.name, thread, bus.identity]))
    }

    /// Délai dans lequel un message du correspondant passe pour la réponse à une question que rien d'autre ne lui
    /// rattache. Mesuré sur un bus réel le 26/11 : les vraies réponses arrivaient en 2 à 12 minutes, et un message
    /// arrivé 45 minutes après ouvrait un autre sujet.
    static let answerDelay: Int64 = 30 * 60_000

    /// Premier message du correspondant qui peut répondre à un message envoyé à `ts` : arrivé dans la demi-heure
    /// (et avant `upTo`, quand on sait jusqu'où regarder), sans portée ni sujet nommé contraires. Deux portées ou
    /// deux sujets différents sont deux conversations.
    static func firstAnswer(_ incoming: [Incoming], ts: Int64, upTo: Int64 = .max, scope: String?, label: String?) -> Incoming? {
        func agree(_ a: String?, _ b: String?) -> Bool { a == nil || b == nil || a == b }
        let scope = scope?.isEmpty == true ? nil : scope
        let limit = min(upTo, ts > .max - answerDelay ? .max : ts + answerDelay)
        return incoming.first { $0.ts >= ts && $0.ts <= limit && agree($0.scope, scope) && agree($0.label, label) }
    }

    // MARK: Messages en attente

    /// Pourquoi des messages en attente rejoignent un fil.
    public enum Adoption: Sendable {
        /// Leur session écrit dans ce fil : suit ce à quoi le fil peut répondre.
        case joined
        /// Leur session vient de lier ce fil, à cette date : suit aussi l'envoi qui l'a lié (le script lie juste
        /// après avoir publié).
        case bound(at: Int64?)
        /// Le correspondant y cite leur session, à cette date : tout ce qu'elle lui avait écrit avant suit.
        case cited(at: Int64)
    }

    /// Les messages qu'une session a envoyés à un correspondant sans qu'aucun fil ne se désigne attendent dans le
    /// fil de cette session. Ils rejoignent `thread` s'il peut leur répondre (`firstAnswer`). Rend le nombre de
    /// messages déplacés.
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

    /// Messages envoyés à un correspondant et restés dans le fil de leur session, sur une période.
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

    /// Un message du correspondant arrive en nommant un sujet : les messages en attente qui nomment le même, de
    /// quelque session qu'ils viennent, sont sa question.
    @discardableResult
    static func adoptSubject(_ db: Database, bus: BusConfig, _ names: Set<String>, remote: String, into thread: String, at ts: Int64) throws -> Int {
        guard !names.isEmpty else { return 0 }
        let waiting = try pending(db, bus: bus, remote: remote, from: ts - 2 * week, to: ts).filter { !subjects($0.text).isDisjoint(with: names) }
        for p in waiting { try db.execute(sql: "UPDATE bus_messages SET thread=? WHERE rowid=?", arguments: [thread, p.rowid]) }
        for t in Set(waiting.map(\.thread)) { try rebuild(db, bus: bus, thread: t) }
        if !waiting.isEmpty { try rebuild(db, bus: bus, thread: thread) }
        return waiting.count
    }

    /// Fil où le correspondant a répondu à un message resté sans fil : parmi les fils que la session émettrice
    /// tient (liaison des scripts) et ceux dont elle a eu un message en main ensuite (réservation), celui où la
    /// première réponse possible est arrivée (`firstAnswer`).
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

    /// Passe périodique : un message resté dans le fil de sa session rejoint le fil où le correspondant lui a
    /// répondu, dès que cette session a eu la réponse en main. Les fichiers des scripts sont lus hors de toute
    /// transaction, et seulement s'il y a des messages en attente. Rend le nombre de messages déplacés.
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

    // MARK: Écriture

    /// Insère un message s'il est nouveau et pertinent. Rend le fil touché, ou nil.
    @discardableResult
    public static func insert(_ db: Database, bus: BusConfig, stream: String, seq: Int64, subject: String?,
                              ts: Int64, env e: BusEnvelope, hint: String? = nil, receipts: BusReceipts = .none) throws -> String? {
        guard relevant(e, me: bus.identity) else { return nil }
        if try Bool.fetchOne(db, sql: "SELECT 1 FROM bus_messages WHERE bus_id=? AND stream=? AND seq=?",
                             arguments: [bus.name, stream, seq]) == true { return nil }
        // Un journal ne date qu'au jour : tout ce que la session a reçu ce jour-là compte.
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
                // La session écrit dans un fil du correspondant : ce qu'elle lui avait envoyé avant, resté en attente, suit.
                if let tag = e.senderTag { try adoptPending(db, bus: bus, tag: tag, remote: remote, into: thread) }
            } else {
                // Le correspondant cite une session de ce poste, ou reprend un sujet nommé : ce qui attendait est la question.
                for tag in cited(e.text) { try adoptPending(db, bus: bus, tag: tag, remote: remote, into: thread, .cited(at: known)) }
                try adoptSubject(db, bus: bus, subjects(e.text, within: mentions), remote: remote, into: thread, at: known)
            }
        }
        return thread
    }

    /// Recalcule les agrégats d'un fil depuis ses messages : sujet et nature du premier message,
    /// dernière séquence, non-lus (messages reçus après la position de lecture).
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
                      AND m.ts > coalesce(bus_threads.last_read_seq, 0))
            WHERE bus_id=:bus AND thread=:thread
            """, arguments: ["subject": subject, "kind": first["kind"] as String?, "bus": bus.name, "thread": thread, "me": bus.identity])
    }

    /// `claimed_by` : la session que les scripts ont liée au fil (`threads/<fil>`, lu sans y écrire).
    /// L'espace d'équipe n'a pas de fichiers de liaison : ses réservations vivent en base (`BusDelivery.claim`), et
    /// relire des fichiers absents les effacerait.
    public static func refreshClaim(_ db: Database, bus: BusConfig, thread: String) throws {
        guard bus.espace == nil, let sid = claim(bus: bus, thread: thread) else { return }
        try db.execute(sql: "UPDATE bus_threads SET claimed_by=? WHERE bus_id=? AND thread=? AND coalesce(claimed_by,'') != coalesce(?, '')",
                       arguments: [sid, bus.name, thread, sid])
    }

    /// Session liée au fil par les scripts ; `nil` si le nom du fil n'est pas un nom de fichier sûr.
    static func claim(bus: BusConfig, thread: String) -> String?? {
        guard thread.range(of: "^[A-Za-z0-9]+$", options: .regularExpression) != nil else { return nil }
        let f = bus.dir.appendingPathComponent("threads").appendingPathComponent(thread)
        let sid = (try? String(contentsOf: f, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .some(sid?.isEmpty == true ? nil : sid)
    }

    /// Passe périodique : les fichiers sont lus hors de toute transaction, et l'écrivain n'est pris que si une
    /// liaison a changé (vécu le 23/11 : sous forte charge, la passe tenait l'écrivain plusieurs secondes).
    /// Rend vrai si une liaison a changé.
    @discardableResult
    public static func refreshClaims(_ db: DatabasePool, bus: BusConfig) throws -> Bool {
        guard bus.espace == nil else { return false }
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
                // La session qui vient de lier ce fil y retrouve ce qu'elle avait envoyé avant de le tenir.
                if let sid = c.sid, sid.count >= 8,
                   let remote = try String.fetchOne(db, sql: "SELECT remote FROM bus_threads WHERE bus_id=? AND thread=?", arguments: [bus.name, c.thread]) {
                    try adoptPending(db, bus: bus, tag: String(sid.prefix(8)), remote: remote, into: c.thread, .bound(at: c.at))
                }
            }
        }
        return true
    }

    /// Date de la liaison d'un fil par les scripts (dernière écriture de `threads/<fil>`).
    static func claimDate(bus: BusConfig, thread: String) -> Int64? {
        let f = bus.dir.appendingPathComponent("threads").appendingPathComponent(thread)
        return ((try? FileManager.default.attributesOfItem(atPath: f.path))?[.modificationDate] as? Date).map { Int64($0.timeIntervalSince1970 * 1000) }
    }

    /// Fil lié à une session par les scripts, et date de sa dernière liaison.
    struct Binding { var thread: String; var remote: String; var sid: String; var at: Int64 }

    /// Liaisons de `bus_threads` (lignes `thread, remote, claimed_by`), datées par leur fichier.
    static func bindings(_ rows: [Row], bus: BusConfig) -> [Binding] {
        rows.compactMap { r in
            guard let sid = r["claimed_by"] as String?, !sid.isEmpty, let at = claimDate(bus: bus, thread: r["thread"]) else { return nil }
            return Binding(thread: r["thread"], remote: r["remote"] ?? "", sid: sid, at: at)
        }
    }

    /// Liaisons que la session `tag` a écrites pour `remote` à la seconde d'un envoi daté `ts`, la plus proche
    /// d'abord. `agent-bus-say.sh` publie, puis réécrit `threads/<fil>` pour le fil qu'il a retenu (`--thread`, ou
    /// ce que la session avait reçu) : une liaison datée de l'envoi désigne donc le fil de ce message.
    static func boundAtSend(_ bindings: [Binding], tag: String, remote: String, ts: Int64) -> [String] {
        bindings.filter { $0.remote == remote && $0.sid.hasPrefix(tag) && $0.at >= ts - 1500 && $0.at <= ts + 3000 }
            .sorted { abs($0.at - ts) < abs($1.at - ts) }.map(\.thread)
    }

    /// Après un envoi : si le script a lié un autre fil que celui où l'app a rangé le message, le message le
    /// rejoint. Un message qui cite lui-même son fil n'en bouge pas. Rend le fil où le message a été remis.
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
        // Deux envois dans la même seconde lient deux fils : si le fil actuel en est un, rien ne dit mieux.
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

    /// Marque lu un fil (ou tous les fils d'un bus) jusqu'à son dernier message.
    public static func markRead(_ db: Database, bus: BusConfig, thread: String?) throws {
        let threads = try thread.map { [$0] } ?? String.fetchAll(db, sql: "SELECT thread FROM bus_threads WHERE bus_id=?", arguments: [bus.name])
        for t in threads {
            try db.execute(sql: """
                UPDATE bus_threads SET last_read_seq=(SELECT max(ts) FROM bus_messages WHERE bus_id=? AND thread=?), unread=0
                WHERE bus_id=? AND thread=?
                """, arguments: [bus.name, t, bus.name, t])
        }
    }

    /// Démarrage à froid : `inbox.log` et `sent.log`, lus sans y écrire. Rend le nombre de messages ajoutés.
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

    /// Le flux répond de nouveau : les copies lues dans les journaux laissent la place aux messages du flux.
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

    /// Message sortant à changer de fil.
    public struct Refile: Sendable, Equatable {
        /// Ce qui a désigné le nouveau fil.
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

    /// Ce qu'il faut déplacer pour défaire l'ancienne règle, qui rangeait un message sortant dans « le dernier fil
    /// de ce correspondant » quand sa session n'en tenait aucun. L'historique des liaisons n'existe plus (elles
    /// durent 7 jours et chaque envoi réécrit la sienne), et une réservation ancienne a pu changer de main : un
    /// message ne bouge donc que sur preuve.
    /// - Il cite un autre fil.
    /// - Le script a lié un autre fil à la seconde de son envoi, il est seul à cette seconde, et le correspondant
    ///   n'a pas nommé dans son fil actuel ce qu'il nomme en ouverture.
    /// - C'est un intrus : une même autre session a eu en main le message du fil qui le précède et celui qui le
    ///   suit, et rien ne relie la sienne à ce fil, ni réservation, ni liaison, ni citation, ni sujet nommé. Il va
    ///   là où quelque chose le désigne (réponse qui cite sa session, même sujet nommé, réponse arrivée dans la
    ///   demi-heure dans un fil qu'elle tient ou qu'elle a eue en main), sinon dans un fil à elle.
    ///
    /// Avant la plus ancienne réservation, rien ne prouve rien ; un bus sans réservation (bus local, espace) n'est
    /// pas touché.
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
        // Une liaison ne désigne un message que s'il est seul à cette seconde.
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
            // Le correspondant a nommé dans ce fil ce que le message nomme en ouverture : il y est à sa place.
            let named = all.contains { $0.thread == m.thread && near($0) && !$0.subjects.isDisjoint(with: names) }
            if !named, let t = boundAtSend(bound, tag: m.tag, remote: m.remote, ts: m.ts).first, pinned[m.tag + "|" + t]?.count == 1 { move(t, .bound); continue }
            let own = ownThread(tag: m.tag, remote: m.remote)
            guard !named, m.thread != own, m.thread != m.tag else { continue }
            // Intrus : la conversation du fil s'est poursuivie avec une même autre session de part et d'autre de ce
            // message, et rien ne relie la sienne à lui.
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

    /// Applique `refilePlan` et rend ce qui a été déplacé.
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

    /// Prochaine séquence à demander au flux (nil : jamais lu, on reprend sur 30 jours).
    public static func nextSeq(_ db: Database, bus: BusConfig) throws -> Int64? {
        try Int64.fetchOne(db, sql: "SELECT max(seq) FROM bus_messages WHERE bus_id=? AND stream=?", arguments: [bus.name, bus.stream]).map { $0 + 1 }
    }
}

public enum BusStoreError: Error, CustomStringConvertible {
    case notFound, notOutgoing
    public var description: String {
        switch self {
        case .notFound: "message introuvable"
        case .notOutgoing: "seul un message envoyé à un correspondant peut changer de fil"
        }
    }
}
