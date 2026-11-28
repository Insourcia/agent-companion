import AgtCore
import AgtLifecycle
import AgtQuota
import Foundation
import GRDB

/// Session blocked by a limit: state for the detail card, move to an account with headroom,
/// wake-up scheduled at the reset. Everything starts from a click; a new turn cancels the wake-up.
extension Services {
    nonisolated(unsafe) static var limitTimer: DispatchSourceTimer?
    static let limitQueue = DispatchQueue(label: "agcod.limits")

    static func startLimits(_ d: Daemon) {
        let t = DispatchSource.makeTimerSource(queue: limitQueue)
        t.schedule(deadline: .now() + 30, repeating: 30)
        t.setEventHandler { runLimitWakeups(d) }
        t.resume()
        limitTimer = t
        registerLimitMethods(d)
    }

    // MARK: Lecture

    /// Last limit message of the main thread, reread from the transcript (the index does not keep `resetsAt`).
    /// The last three `<synthetic>` messages are enough: an API error may follow the limit.
    static func lastLimitHit(_ d: Daemon, session id: String) -> SessionLimit.Hit? {
        let rows = (try? d.db.read { db in
            try Row.fetchAll(db, sql: """
                SELECT m.byte_offset, c.transcript_path FROM messages m JOIN session_copies c ON c.id = m.copy_id
                WHERE m.session_id=? AND m.subagent_id IS NULL AND m.type='assistant' AND m.model='<synthetic>'
                ORDER BY m.ts DESC LIMIT 3
                """, arguments: [id])
        }) ?? []
        for r in rows {
            guard let path: String = r["transcript_path"], let off: Int64 = r["byte_offset"],
                  let line = readLine(path, at: off) else { continue }
            if let h = SessionLimit.parse(line) { return h }
        }
        return nil
    }

    /// One line of the file starting at `offset`, 256 KB at most.
    static func readLine(_ path: String, at offset: Int64) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        guard (try? h.seek(toOffset: UInt64(max(0, offset)))) != nil, let data = try? h.read(upToCount: 256 * 1024) else { return nil }
        let line = data.firstIndex(of: 0x0A).map { data[..<$0] } ?? data[...]
        return String(decoding: line, as: UTF8.self)
    }

    /// Last user prompt in the main thread (ms): neither injected context nor tool result.
    static func lastPromptAt(_ d: Daemon, session id: String) -> Int64? {
        (try? d.db.read { db in
            try Int64.fetchOne(db, sql: """
                SELECT max(ts) FROM messages WHERE session_id=? AND subagent_id IS NULL AND type='user' AND is_meta=0 AND text IS NOT NULL
                """, arguments: [id])
        }) ?? nil
    }

    static func wakePlans(_ d: Daemon) -> [LimitWake.Plan] { d.setting(LimitWake.key, as: [LimitWake.Plan].self) ?? [] }

    static func saveWakePlans(_ d: Daemon, _ plans: [LimitWake.Plan]) {
        let raw = String(decoding: (try? JSONEncoder().encode(plans)) ?? Data("[]".utf8), as: UTF8.self)
        try? d.db.write { db in
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                           arguments: [LimitWake.key, raw])
        }
        d.server.notifyChanged(["settings"])
    }

    /// Detail card state: block, target profile for the move, scheduled wake-up.
    static func limitState(_ d: Daemon, session id: String) throws -> JSONValue {
        let t = try lifecycle.target(id)
        let now = nowMs()
        let current = try d.db.read { try QuotaQueries.current($0, now: now) }
        let mine = current.first { $0.profileID == t.profileID }
        var o: [String: JSONValue] = ["session": .string(id), "profile": .string(t.profileLabel)]
        if let w = wakePlans(d).first(where: { $0.session == id }) { o["wake_at"] = .int(w.at) }
        // The exhausted account only blocks sessions that are running or asleep: a session stopped for days is
        // waiting for nothing, and offering it a wake-up would reopen it for no reason.
        let asleep = (try? d.db.read { try Bool.fetchOne($0, sql: "SELECT 1 FROM sleep_states WHERE session_id=?", arguments: [id]) }) ?? nil
        let active = live.live(sessionID: id) != nil || asleep == true
        guard let b = SessionLimit.block(hit: lastLimitHit(d, session: id), lastPromptAt: lastPromptAt(d, session: id),
                                         windows: active ? mine?.windows ?? [] : [], readAt: active ? mine?.readAt : nil, now: now)
        else { return .object(o) }
        var x: [String: JSONValue] = ["resets_at": .int(b.resetsAt), "source": .string(b.source.rawValue)]
        if let w = b.window { x["window"] = .string(w) }
        o["blocked"] = .object(x)
        let profiles = quotaProfiles(d)
        let accounts = Dictionary(profiles.compactMap { p in p.accountUUID.map { (p.id, $0) } }, uniquingKeysWith: { a, _ in a })
        if let m = SessionLimit.moveTarget(from: t.profileID, candidates: profiles.map(\.id), current: current, accounts: accounts, now: now),
           let p = profiles.first(where: { $0.id == m.profileID }) {
            o["move_to"] = ["profile_id": .int(p.id), "label": .string(p.label), "config_dir": .string(p.configDir),
                            "headroom": .double(m.headroom.rounded())]
        }
        return .object(o)
    }

    // MARK: Gestes

    /// Moves a blocked session: put to sleep if it is running (a blocked session is idle), copied to the target
    /// profile, then resumed in a new tab on that profile. The scheduled wake-up is cancelled.
    static func relocate(_ d: Daemon, session id: String, to ref: String, localOK: Bool) throws -> JSONValue {
        _ = live.refreshNow()
        if live.live(sessionID: id) != nil {
            let r = lifecycle.sleep([id], note: L("moved to an account with room left"))
            if let why = r.skipped.first(where: { $0.0 == id })?.1 { throw AgtError.refused(L(format: "session not put to sleep: %@", why)) }
        }
        let m = try transfer.move(id, to: ref)
        cancelWake(d, session: id)
        let o = try lifecycle.newTab(command: m.resume_command, ask: true, localOK: localOK)
        lifecycle.clearSleep([id])
        AgtLog.shared.info("session \(id.prefix(8)) déplacée vers \(m.to) (limite atteinte) et reprise")
        var out = outcome(o)
        out["to"] = .string(m.to); out["action"] = .string(m.action); out["resume_command"] = .string(m.resume_command)
        return .object(out)
    }

    /// Wake-up at the reset. A running session is put to sleep first (it has nothing to do until then and frees
    /// its memory); if it cannot be (busy), the wake-up only notifies at the scheduled time.
    static func scheduleWake(_ d: Daemon, session id: String, resetsAt: Int64) -> JSONValue {
        let now = nowMs()
        let plan = LimitWake.Plan(session: id, at: max(resetsAt, now) + LimitWake.delayMs, createdAt: now)
        // Read then rewritten on the wake-up queue, like the 30 s pass: neither overwrites the other.
        limitQueue.sync { saveWakePlans(d, wakePlans(d).filter { $0.session != id } + [plan]) }
        _ = live.refreshNow()
        var slept = false
        if live.live(sessionID: id) != nil {
            slept = lifecycle.sleep([id], note: L(format: "wake-up set for %@ (limit reached)", hhmm(plan.at))).slept.contains(id)
        }
        AgtLog.shared.info("réveil de \(id.prefix(8)) prévu à \(hhmm(plan.at))\(slept ? ", endormie d'ici là" : "")")
        return ["session": .string(id), "wake_at": .int(plan.at), "slept": .bool(slept)]
    }

    /// Only from outside the wake-up queue (it takes it).
    static func cancelWake(_ d: Daemon, session id: String) {
        limitQueue.sync {
            let plans = wakePlans(d)
            if plans.contains(where: { $0.session == id }) { saveWakePlans(d, plans.filter { $0.session != id }) }
        }
    }

    static func hhmm(_ ms: Int64) -> String { QuotaText.format(Date(timeIntervalSince1970: Double(ms) / 1000), "HH:mm") }

    /// Every 30 s, on the wake-up queue: wake-ups that are due, cancelled by a user turn, or dropped as too old.
    static func runLimitWakeups(_ d: Daemon) {
        let plans = wakePlans(d)
        guard !plans.isEmpty else { return }
        let now = nowMs()
        var keep: [LimitWake.Plan] = []
        for p in plans {
            switch LimitWake.decide(p, lastPromptAt: lastPromptAt(d, session: p.session), now: now) {
            case .wait: keep.append(p)
            case .cancel: AgtLog.shared.info("réveil de \(p.session.prefix(8)) annulé : nouveau tour ou réveil trop ancien")
            case .fire: fireWake(d, p)
            }
        }
        if keep.count != plans.count { saveWakePlans(d, keep) }
    }

    static func fireWake(_ d: Daemon, _ p: LimitWake.Plan) {
        let title = (try? lifecycle.target(p.session))?.title ?? String(p.session.prefix(8))
        _ = live.refreshNow()
        if live.live(sessionID: p.session) != nil {
            // Already reopened, or never put to sleep: nothing to reopen, just notify.
            lifecycle.onNotify(L(format: "%@ can resume", title), L("The limit has reset."), nil)
            return
        }
        do {
            _ = try lifecycle.wake(p.session, ask: false, localOK: false)
            AgtLog.shared.info("réveil programmé de \(p.session.prefix(8)) : rouverte")
            lifecycle.onNotify(L(format: "%@ woken up", title), L("The limit has reset: the session resumed in a new tab."), nil)
        } catch {
            AgtLog.shared.info("réveil programmé de \(p.session.prefix(8)) impossible : \(error)")
            lifecycle.onNotify(L(format: "%@ can resume", title),
                               L(format: "The limit has reset, but the session could not be reopened: %@", "\(error)"), p.session)
        }
    }

    static func registerLimitMethods(_ d: Daemon) {
        let s = d.server
        s.register("sessions.limit") { p in
            try limitState(d, session: try d.resolveSession(try ids(p)[0]))
        }
        s.register("sessions.limit.wake") { p in
            let id = try d.resolveSession(try ids(p)[0])
            if p?["cancel"]?.boolValue == true {
                cancelWake(d, session: id)
                return ["session": .string(id), "cancelled": true]
            }
            guard let blocked = try limitState(d, session: id)["blocked"], let r = blocked["resets_at"]?.intValue else {
                throw AgtError.refused(L("the session is not blocked by a limit"))
            }
            return scheduleWake(d, session: id, resetsAt: r)
        }
        s.register("sessions.relocate") { p in
            let id = try d.resolveSession(try ids(p)[0])
            guard let to = p?["to"]?.stringValue else { throw AgtError.invalid(L("target profile expected (to)")) }
            return try relocate(d, session: id, to: to, localOK: p?["local_ok"]?.boolValue ?? false)
        }
    }
}
