import AgtCore
import AgtLifecycle
import AgtQuota
import AgtTools
import Foundation
import GRDB

/// Session blocked by a limit: state for the detail card, move to an account with headroom,
/// wake-up scheduled at the reset. Everything starts from a click, except the opt-in automatic resume
/// (`LimitWake.autoKey`); a new turn cancels the wake-up.
extension Services {
    nonisolated(unsafe) static var limitTimer: DispatchSourceTimer?
    static let limitQueue = DispatchQueue(label: "agcod.limits")

    static func startLimits(_ d: Daemon) {
        let t = DispatchSource.makeTimerSource(queue: limitQueue)
        t.schedule(deadline: .now() + 30, repeating: 30)
        t.setEventHandler { runLimitWakeups(d); remindLimitResets(d) }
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
        try? saveSetting(d, LimitWake.key, plans)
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
        if let b = SessionLimit.block(hit: lastLimitHit(d, session: id), lastPromptAt: lastPromptAt(d, session: id),
                                      windows: active ? mine?.windows ?? [] : [], readAt: active ? mine?.readAt : nil, now: now) {
            var x: [String: JSONValue] = ["resets_at": .int(b.resetsAt), "source": .string(b.source.rawValue)]
            if let w = b.window { x["window"] = .string(w) }
            o["blocked"] = .object(x)
        } else if live.live(sessionID: id) != nil,
                  let n = nearLimitJSON(d, session: id, profileID: t.profileID, current: current, now: now) {
            // Not stopped yet, but the account is about to be: the card says so and offers the move before the limit.
            o["near"] = n
        } else {
            return .object(o)
        }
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

    /// Moves a session to another profile in one gesture (limit card, "Move to…" on a running session): put to
    /// sleep if it is running and idle, copied to the target profile, then resumed in a new tab on that profile.
    /// The scheduled wake-up is cancelled.
    static func relocate(_ d: Daemon, session id: String, to ref: String, localOK: Bool) throws -> JSONValue {
        _ = live.refreshNow()
        if live.live(sessionID: id) != nil {
            // Running: the bulk-switch path, which resumes the session in its own tab instead of a new one.
            let dest = try transfer.profile(ref)
            let r = try transfer.moveRunning(id, to: dest, localOK: localOK)
            cancelWake(d, session: id)
            AgtLog.shared.info("session \(id.prefix(8)) déplacée vers \(dest.displayLabel) : \(r.outcome?.rawValue ?? "?")")
            var out: [String: JSONValue] = ["ok": true, "to": .string(dest.displayLabel), "action": "copie",
                                            "outcome": .string(r.outcome?.rawValue ?? "")]
            if let c = try? lifecycle.target(id).resumeCommand { out["resume_command"] = .string(c) }
            return .object(out)
        }
        let m = try transfer.move(id, to: ref)
        cancelWake(d, session: id)
        let o = try lifecycle.newTab(command: m.resume_command, ask: true, localOK: localOK)
        lifecycle.clearSleep([id])
        AgtLog.shared.info("session \(id.prefix(8)) déplacée vers \(m.to) et reprise")
        var out = outcome(o)
        out["to"] = .string(m.to); out["action"] = .string(m.action); out["resume_command"] = .string(m.resume_command)
        return .object(out)
    }

    /// Resumes a session in the chosen profile (`sessions.open` and `sessions.wake` with `profile`). Running: focused
    /// if it already runs there, otherwise moved and resumed (`relocate`). Otherwise the profile's copy is first
    /// brought up to date when it is missing or behind (`Transfer.move`: copy, catch-up or merge), then resumed there.
    static func resumeIn(_ d: Daemon, session id: String, profile ref: String, ask: Bool, localOK: Bool) throws -> JSONValue {
        let dest = try transfer.profile(ref)
        _ = live.refreshNow()
        if let l = live.live(sessionID: id), l.profileID != dest.id {
            return try relocate(d, session: id, to: dest.configDir, localOK: localOK)
        }
        var copyAction: String?
        if live.live(sessionID: id) == nil {
            let state = try d.db.read { db in
                try String.fetchOne(db, sql: """
                    SELECT state FROM session_copies WHERE session_id=? AND profile_id=? AND is_subagent=0 AND state IS NOT 'gone'
                    ORDER BY uuid_count DESC LIMIT 1
                    """, arguments: [id, dest.id])
            }
            if state != "identical" { copyAction = try transfer.move(id, to: dest.configDir).action }
        }
        let r = try lifecycle.wake(id, configDir: dest.configDir, ask: ask, localOK: localOK)
        AgtLog.shared.info("session \(id.prefix(8)) reprise dans \(dest.displayLabel)\(copyAction.map { " (\($0))" } ?? "")")
        var o = outcome(r.outcome)
        o["action"] = .string(r.action); o["session"] = .string(id); o["to"] = .string(dest.displayLabel)
        if let c = r.command { o["command"] = .string(c) }
        if let copyAction { o["copy_action"] = .string(copyAction) }
        return .object(o)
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

    /// Only from outside the wake-up queue (it takes it). An automatic plan cancelled here is remembered, so the
    /// next pass does not schedule it again for the same limit message.
    static func cancelWake(_ d: Daemon, session id: String) {
        limitQueue.sync {
            let plans = wakePlans(d)
            guard plans.contains(where: { $0.session == id }) else { return }
            let keys = plans.filter { $0.session == id && $0.auto == true }.compactMap { p in
                p.hitAt.map { LimitWake.dismissKey(session: id, hitAt: $0) }
            }
            if !keys.isEmpty {
                let kept = (d.setting(LimitWake.dismissedKey, as: [String].self) ?? []) + keys
                try? saveSetting(d, LimitWake.dismissedKey, Array(kept.suffix(LimitWake.dismissedKept)))
            }
            saveWakePlans(d, plans.filter { $0.session != id })
        }
    }

    static func autoResumeEnabled(_ d: Daemon) -> Bool { d.setting(LimitWake.autoKey, as: Bool.self) ?? false }

    /// Automatic resume, on the wake-up queue: a plan for every running or sleeping session that a limit stopped
    /// mid-task. Neither is put to sleep: a running one is asked to carry on in its own tab.
    static func scheduleAutoResumes(_ d: Daemon) {
        let asleep = (try? d.db.read { try String.fetchAll($0, sql: "SELECT session_id FROM sleep_states WHERE session_id NOT IN (SELECT id FROM sessions WHERE archived_at IS NOT NULL)") }) ?? []
        var hits: [String: SessionLimit.Hit] = [:]
        var prompts: [String: Int64] = [:]
        for id in Set(live.snapshot().map(\.entry.sessionId) + asleep) {
            guard let h = lastLimitHit(d, session: id) else { continue }
            hits[id] = h
            prompts[id] = lastPromptAt(d, session: id)
        }
        guard !hits.isEmpty else { return }
        let plans = wakePlans(d)
        let dismissed = Set(d.setting(LimitWake.dismissedKey, as: [String].self) ?? [])
        let new = LimitWake.autoPlans(hits: hits, lastPrompts: prompts, planned: Set(plans.map(\.session)), dismissed: dismissed, now: nowMs())
        guard !new.isEmpty else { return }
        saveWakePlans(d, plans + new)
        for p in new { AgtLog.shared.info("reprise automatique de \(p.session.prefix(8)) prévue à \(hhmm(p.at)) (limite atteinte)") }
    }

    static func hhmm(_ ms: Int64) -> String { QuotaText.format(Date(timeIntervalSince1970: Double(ms) / 1000), "HH:mm") }

    /// Every 30 s, on the wake-up queue: wake-ups that are due, cancelled by a user turn, or dropped as too old.
    static func runLimitWakeups(_ d: Daemon) {
        runLimitGuard(d)
        if autoResumeEnabled(d) { scheduleAutoResumes(d) }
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

    /// At the reset. A session the limit stopped mid-task, with no prompt since, is asked to carry on: the request goes
    /// through its inbox, which its watch (`agco hook rewake`) turns into a turn, in the running tab or right
    /// after the reopening. Without a watch to deliver it, the session is only reopened, or the user notified.
    static func fireWake(_ d: Daemon, _ p: LimitWake.Plan) {
        let target = try? lifecycle.target(p.session)
        let title = target?.title ?? String(p.session.prefix(8))
        let resume = LimitWake.interrupted(hit: lastLimitHit(d, session: p.session), lastPromptAt: lastPromptAt(d, session: p.session))
        _ = live.refreshNow()
        if live.live(sessionID: p.session) != nil {
            if resume, busWatchers.active().contains(where: { $0.session == p.session }), queueResume(d, p) {
                AgtLog.shared.info("réveil programmé de \(p.session.prefix(8)) : reprise demandée dans son onglet")
                notifyResume(L(format: "%@ resumed", title), L("The limit has reset: the session was asked to pick up where it stopped."), nil)
            } else {
                // Already reopened, or never put to sleep, and nothing to deliver the request: just notify.
                notifyResume(L(format: "%@ can resume", title), L("The limit has reset."), nil)
            }
            return
        }
        let asleep = (try? d.db.read { try Bool.fetchOne($0, sql: "SELECT 1 FROM sleep_states WHERE session_id=?", arguments: [p.session]) }) ?? nil
        if p.auto == true, asleep != true {
            // Closed by the user since the limit: the automatic resume does not reopen it.
            AgtLog.shared.info("reprise automatique de \(p.session.prefix(8)) abandonnée : session fermée")
            return
        }
        let watched = target.map { !HookInstaller.missing(configDir: $0.configDir).contains("SessionStart (rewake)") } ?? false
        let queued = resume && watched && queueResume(d, p)
        do {
            _ = try lifecycle.wake(p.session, ask: false, localOK: false)
            AgtLog.shared.info("réveil programmé de \(p.session.prefix(8)) : rouverte\(queued ? ", reprise demandée" : "")")
            notifyResume(L(format: "%@ woken up", title),
                               queued ? L("The limit has reset: the session resumed in a new tab and picks up where it stopped.")
                                      : L("The limit has reset: the session resumed in a new tab."), nil)
        } catch {
            if queued { dropResume(d, p) }
            AgtLog.shared.info("réveil programmé de \(p.session.prefix(8)) impossible : \(error)")
            notifyResume(L(format: "%@ can resume", title),
                               L(format: "The limit has reset, but the session could not be reopened: %@", "\(error)"), p.session)
        }
    }

    /// A session resumed, woken up or ready to resume: shown on the Mac, and mirrored to the phone (ntfy).
    static func notifyResume(_ title: String, _ body: String, _ session: String?) {
        lifecycle.onNotify(title, body, session)
        mirrorToPhone(.resume, title: title, body: body)
    }

    /// One request per plan (`ref`), however many times the plan fires.
    static func resumeRef(_ p: LimitWake.Plan) -> String { "\(RoomInbox.limitSource)@\(p.hitAt ?? p.at)" }

    static func queueResume(_ d: Daemon, _ p: LimitWake.Plan) -> Bool {
        let ok = (try? d.db.write { db in
            try RoomInbox.post(db, room: RoomInbox.limitSource, session: p.session, author: "Agent Companion",
                               text: RoomInbox.limitResume, source: RoomInbox.limitSource, ref: resumeRef(p))
        }) != nil
        if ok { d.server.notifyChanged(["room_inbox"]) }
        return ok
    }

    static func dropResume(_ d: Daemon, _ p: LimitWake.Plan) {
        _ = try? d.db.write { db in
            try db.execute(sql: "DELETE FROM room_inbox WHERE session_id=? AND ref=? AND delivered_at IS NULL", arguments: [p.session, resumeRef(p)])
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
