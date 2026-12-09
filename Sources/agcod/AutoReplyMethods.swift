import AgtBus
import AgtCore
import Foundation
import GRDB

/// Bus auto-replies (`BusAutoReply`): a message received on a thread gets a reply drafted by the thread's session,
/// without waking it. In draft mode, the reply waits in the Threads view; for an on-call session, it is sent on its
/// own.
extension Services {
    /// One question at a time: two messages in quick succession do not start two copies of the same session.
    static let autoReplyQueue = DispatchQueue(label: "agcod.bus.autoreply", qos: .utility)

    static func notify(_ d: Daemon, title: String, body: String, bus: String, thread: String) {
        mirrorToPhone(.messages, title: title, body: String(body.prefix(240)))
        if d.server.hasSubscribers {
            d.server.broadcast(AgtEvent(event: "notify", data: [
                "title": .string(title), "body": .string(String(body.prefix(240))), "action": "bus",
                "bus": .string(bus), "thread": .string(thread),
            ]))
        } else {
            // "--": without it, a title or body starting with "-e" is read by osascript as a script line.
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", "on run argv", "-e", "display notification (item 2 of argv) with title (item 1 of argv)", "-e", "end run",
                           "--", title, String(body.prefix(240))]
            try? p.run()
        }
    }

    /// Upper bound on the cost of the next question to this session: almost nothing if its copy is cached.
    static func nextAskUSD(_ d: Daemon, id: String) -> Double {
        let warm = (try? d.db.read { try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM ask_forks WHERE session_id=? AND last_used_at > ?)",
                                                        arguments: [id, nowMs() - SessionAsk.forkReuseMs]) }) ?? false
        return warm ? 0.05 : (estimateUSD(d, id: id) ?? SessionAsk.defaultMaxUSD)
    }

    /// Called for each message addressed to this machine. Does nothing if the thread's session has no mode.
    static func autoReply(_ d: Daemon, _ svc: BusService, _ c: BusConfig, _ thread: String, _ env: BusEnvelope) {
        guard let id = try? resolveThreadSession(d, c, thread),
              var mode = try? d.db.read({ try BusAutoReply.mode($0, session: id) }), mode != .off else { return }
        // Outside the team space, the sender is just text in the message: anyone on the bus can write it. An
        // on-call session sends nothing there on its own, it prepares a draft.
        if !c.isTeamChannel, mode == .direct { mode = .draft }
        autoReplyQueue.async { runAutoReply(d, svc, c, thread, env, session: id, mode: mode) }
    }

    static func runAutoReply(_ d: Daemon, _ svc: BusService, _ c: BusConfig, _ thread: String, _ env: BusEnvelope,
                             session id: String, mode: BusAutoReply.Mode) {
        let sender = env.senderName
        let seq = (try? d.db.read { try Int64.fetchOne($0, sql: """
            SELECT seq FROM bus_messages WHERE bus_id=? AND thread=? AND sender=? ORDER BY ts DESC, seq DESC LIMIT 1
            """, arguments: [c.name, thread, env.sender]) }) ?? 0
        if (try? d.db.read({ try Bool.fetchOne($0, sql: "SELECT 1 FROM bus_autoreplies WHERE bus_id=? AND thread=? AND msg_seq=?",
                                                 arguments: [c.name, thread, seq]) })) == true { return }

        func insert(_ status: String, failure: String? = nil) -> Int64? {
            try? d.db.write { db -> Int64 in
                try db.execute(sql: """
                    INSERT INTO bus_autoreplies(bus_id, thread, sender, session_id, mode, msg_seq, status, failure, created_at)
                    VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [c.name, thread, sender, id, mode.rawValue, seq, status, failure, nowMs()])
                return db.lastInsertedRowID
            }
        }
        func skip(_ why: String, tell: Bool) {
            _ = insert(BusAutoReply.Status.skipped, failure: why)
            AgtLog.shared.info("bus \(c.name) #\(thread) : pas de réponse automatique (\(why))")
            if tell { notify(d, title: L(format: "Auto-reply paused: %@", sender), body: why, bus: c.name, thread: thread) }
            d.server.notifyChanged(["bus_autoreplies"])
        }

        if let why = BusAutoReply.refusal(kind: env.kind, text: env.text, recipient: env.recipient, me: c.identity) {
            return skip(why, tell: false)
        }
        let recent = (try? d.db.read { try BusAutoReply.recentOnThread($0, bus: c.name, thread: thread) }) ?? 0
        if recent >= BusAutoReply.maxPerThreadPerHour {
            return skip(L(format: "%lld auto-replies on this thread within the hour: the rest waits until you take over", recent), tell: true)
        }
        let cap = (try? d.db.read { try BusAutoReply.dailyCap($0) }) ?? BusAutoReply.defaultDailyUSD
        let spent = (try? d.db.read { try BusAutoReply.spentToday($0, sender: sender) }) ?? 0
        let next = nextAskUSD(d, id: id)
        if spent + next > cap {
            return skip(L(format: "daily cap for %@: $%.2f spent, up to $%.2f more, cap $%.2f", sender, spent, next, cap), tell: true)
        }

        guard let row = insert(BusAutoReply.Status.running) else { return }
        d.server.notifyChanged(["bus_autoreplies"])
        func finish(_ status: String, draft: String? = nil, failure: String? = nil, cost: Double? = nil) {
            _ = try? d.db.write { db in
                try db.execute(sql: "UPDATE bus_autoreplies SET status=?, draft=?, failure=?, cost_usd=?, done_at=? WHERE id=?",
                               arguments: [status, draft, failure, cost, nowMs(), row])
            }
            d.server.notifyChanged(["bus_autoreplies"])
        }

        let msgs = ((try? d.db.read { db in
            try Row.fetchAll(db, sql: "SELECT sender, text FROM bus_messages WHERE bus_id=? AND thread=? ORDER BY ts, seq", arguments: [c.name, thread])
        }) ?? []).map { (sender: ($0["sender"] as String?) ?? "?", text: ($0["text"] as String?) ?? "") }
        let question = SessionAsk.busDraftQuestion(thread: msgs, me: c.identity, remote: sender)
        let answer: JSONValue
        do {
            answer = try askSession(d, id: id, question: question, maxUSD: nil)
        } catch {
            finish(BusAutoReply.Status.failed, failure: "\(error)")
            notify(d, title: L(format: "Auto-reply failed: %@", sender), body: "\(error)", bus: c.name, thread: thread)
            return
        }
        let draft = Outbound.clean(answer["answer"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cost = answer["cost_usd"]?.doubleValue
        guard !draft.isEmpty else {
            finish(BusAutoReply.Status.failed, failure: L("empty answer"), cost: cost)
            return
        }
        let name = (try? d.db.read { try String.fetchOne($0, sql: "SELECT coalesce(nullif(cc_custom_title, ''), nullif(cc_ai_title, ''), id) FROM sessions WHERE id=?", arguments: [id]) }) ?? id

        switch mode {
        case .off:
            return
        case .draft:
            finish(BusAutoReply.Status.draft, draft: draft, cost: cost)
            let title = !c.isTeamChannel ? L(format: "Draft ready (unverified sender): reply to %@", sender)
                                        : L(format: "Draft ready: reply to %@", sender)
            notify(d, title: title, body: draft, bus: c.name, thread: thread)
        case .direct:
            let text = BusAutoReply.header(session: String(name.prefix(60))) + "\n\n" + draft
            do {
                let where_ = try sessionCwd(d, id).map { (id: id, cwd: $0) }
                _ = try svc.send(bus: c.name, to: sender, text: text, scope: env.scope, thread: thread, file: nil, session: where_)
                finish(BusAutoReply.Status.sent, draft: draft, cost: cost)
                notify(d, title: L(format: "Auto-reply sent to %@", sender), body: draft, bus: c.name, thread: thread)
            } catch {
                // Sending failed: the reply stays as a draft, to be sent by hand.
                finish(BusAutoReply.Status.draft, draft: draft, failure: L(format: "send: %@", "\(error)"), cost: cost)
                notify(d, title: L(format: "Auto-send refused: draft for %@", sender), body: "\(error)", bus: c.name, thread: thread)
            }
        }
    }

    static func registerAutoReplyMethods(_ d: Daemon, _ svc: BusService) {
        let s = d.server
        // A reply in progress when the daemon stopped will never finish.
        _ = try? d.db.write { try $0.execute(sql: "UPDATE bus_autoreplies SET status=?, failure=? WHERE status=?",
                                             arguments: [BusAutoReply.Status.failed, L("daemon stopped while drafting"), BusAutoReply.Status.running]) }
        s.register("bus.autoreply.status") { _ in
            try d.db.read { db in
                let modes = try BusAutoReply.modes(db)
                let today = BusAutoReply.dayStart(nowMs())
                let spent = try Row.fetchAll(db, sql: """
                    SELECT sender, sum(cost_usd) AS usd, count(*) AS n FROM bus_autoreplies
                    WHERE created_at >= ? AND status != ? GROUP BY sender ORDER BY usd DESC
                    """, arguments: [today, BusAutoReply.Status.skipped])
                let recent = try Row.fetchAll(db, sql: """
                    SELECT a.*, coalesce(nullif(s.cc_custom_title, ''), s.cc_ai_title) AS title FROM bus_autoreplies a LEFT JOIN sessions s ON s.id=a.session_id
                    ORDER BY a.created_at DESC LIMIT 20
                    """)
                return [
                    "modes": .object(modes.mapValues { .string($0.rawValue) }),
                    "daily_usd": .double(try BusAutoReply.dailyCap(db)),
                    "today": .array(spent.map { r in
                        ["sender": .string(r["sender"] ?? ""), "usd": .double(r["usd"] ?? 0), "count": .int(r["n"] ?? 0)]
                    }),
                    "recent": .array(recent.map { r in
                        var o: [String: JSONValue] = [
                            "id": .int(r["id"]), "bus": .string(r["bus_id"]), "thread": .string(r["thread"]), "sender": .string(r["sender"]),
                            "session": .string(r["session_id"]), "mode": .string(r["mode"]), "status": .string(r["status"]),
                            "created_at": .int(r["created_at"]),
                        ]
                        if let t = r["title"] as String? { o["title"] = .string(t) }
                        if let c = r["cost_usd"] as Double? { o["cost_usd"] = .double(c) }
                        if let f = r["failure"] as String? { o["failure"] = .string(f) }
                        return .object(o)
                    }),
                ]
            }
        }
        s.register("bus.autoreply.set") { p in
            let id = try d.resolveSession(p?["id"]?.stringValue ?? "")
            guard let raw = p?["mode"]?.stringValue, let mode = BusAutoReply.Mode(rawValue: raw) else {
                throw AgtError.invalid(L("mode expected: off, draft or direct"))
            }
            try d.db.write { try BusAutoReply.setMode($0, session: id, mode) }
            d.server.notifyChanged(["settings"])
            AgtLog.shared.info("bus : réponses automatiques de \(id.prefix(8)) → \(mode.rawValue)")
            return ["ok": true, "session": .string(id), "mode": .string(mode.rawValue)]
        }
        s.register("bus.autoreply.cap") { p in
            guard let usd = p?["usd"]?.doubleValue, BusAutoReply.capRange.contains(usd) else {
                throw AgtError.invalid(L(format: "cap expected between $%@ and $%@", "\(BusAutoReply.capRange.lowerBound)", "\(BusAutoReply.capRange.upperBound)"))
            }
            try setSetting(d, BusAutoReply.capKey, .double(usd))
            return ["ok": true, "daily_usd": .double(usd)]
        }
        /// Draft taken into the reply field, or dismissed.
        s.register("bus.autoreply.mark") { p in
            guard let row = p?["id"]?.intValue, let st = p?["status"]?.stringValue,
                  [BusAutoReply.Status.used, BusAutoReply.Status.dismissed].contains(st) else { throw AgtError.invalid(L("id and status (used, dismissed) expected")) }
            try d.db.write { try $0.execute(sql: "UPDATE bus_autoreplies SET status=? WHERE id=? AND status=?",
                                            arguments: [st, row, BusAutoReply.Status.draft]) }
            d.server.notifyChanged(["bus_autoreplies"])
            return ["ok": true]
        }
    }
}
