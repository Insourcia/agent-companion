import AgtCore
import AgtLive
import AgtTools
import Foundation
import GRDB

/// Claude Code hooks (`agco hook <événement>`, `AgentHooks`) on the daemon side: the event is recorded right away
/// (the hook waits at most 300 ms), then the notification and the live session scan run on a separate queue.
/// Room messages delivered through UserPromptSubmit (`RoomInbox`). Installation of the `hooks` block in a
/// profile, on request only (`HookInstaller`).
extension Services {
    static let hookQueue = DispatchQueue(label: "agcod.hooks", qos: .userInitiated)
    /// Idle sessions whose watch is running: they can be elected for a new message (`BusElection`).
    static let busWatchers = BusWatchers()
    /// Sessions started for a bus thread (`bus.start`): the thread is handed to them on their first hook.
    static let busStarts = BusStarts()

    /// PID of the `claude` process that ran the hook: the live session carrying this identifier, otherwise the
    /// hook's first ancestor (`ppid`, walking up) that is a live session or a `claude` process.
    static func hookPID(sessionID: String, ppid: Int64?) -> Int64? {
        let live = Services.live?.snapshot() ?? []
        if let l = live.first(where: { $0.entry.sessionId == sessionID }) { return Int64(l.entry.pid) }
        guard var pid = ppid.map({ pid_t($0) }), pid > 1 else { return nil }
        let livePIDs = Set(live.map(\.entry.pid))
        let table = Dictionary(Processes.all().map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        for _ in 0..<8 {
            guard let p = table[pid] else { return nil }
            if livePIDs.contains(pid) || p.comm == "claude" || p.comm.hasPrefix("claude") { return Int64(pid) }
            guard p.ppid > 1 else { return nil }
            pid = p.ppid
        }
        return nil
    }

    static func registerHookMethods(_ d: Daemon) {
        let s = d.server
        s.register("hooks.event") { p in
            guard let p, let e = try? p.decode(HookEvent.self), !e.sessionID.isEmpty else { throw AgtError.invalid(L("unreadable hook event")) }
            let now = nowMs()
            let pid = hookPID(sessionID: e.sessionID, ppid: p["ppid"]?.intValue)
            var outcome = HookState.Outcome.none
            var state = HookState(sessionID: e.sessionID)
            var previous: [String] = []
            let watched = e.event == "Stop" && Services.live?.shownSession() == e.sessionID
            try d.db.write { db in
                var st = try HookState.fetchOne(db, key: e.sessionID) ?? HookState(sessionID: e.sessionID)
                if let dir = p["config_dir"]?.stringValue, !dir.isEmpty { st.configDir = normalizeCwd(dir) }
                if let pid { st.pid = pid }
                // `/clear`, a compaction or `/resume`: the same process carries a new identifier. The old one is no
                // longer waiting for anything, and its undelivered messages move to the new one, as the old bus's
                // `bus_record_session` did on any change of identifier: otherwise they wait for a session that
                // nobody will prompt again.
                if e.event == "SessionStart", let pid {
                    let olds = try String.fetchAll(db, sql: "SELECT session_id FROM session_hooks WHERE pid=? AND session_id<>?",
                                                   arguments: [pid, e.sessionID])
                    for old in olds {
                        if e.source == "clear" || e.source == "compact" || e.source == "resume" {
                            previous.append(old)
                            try db.execute(sql: "UPDATE room_inbox SET session_id=? WHERE session_id=? AND delivered_at IS NULL",
                                           arguments: [e.sessionID, old])
                            if st.focusedAt == nil {
                                st.focusedAt = try Int64.fetchOne(db, sql: "SELECT focused_at FROM session_hooks WHERE session_id=?", arguments: [old])
                            }
                            // A reply still owed follows a compaction or a resume; `/clear` means the user took over.
                            if e.source != "clear", st.owedFrom == nil,
                               let o = try Row.fetchOne(db, sql: "SELECT owed_from, owed_room, owed_at FROM session_hooks WHERE session_id=? AND owed_from IS NOT NULL",
                                                        arguments: [old]) {
                                st.owedFrom = o["owed_from"]; st.owedRoom = o["owed_room"]; st.owedAt = o["owed_at"]
                            }
                        }
                        try db.execute(sql: "UPDATE session_hooks SET pid=NULL, waiting_for=NULL, waiting_at=NULL, owed_from=NULL, owed_room=NULL, owed_at=NULL, updated_at=? WHERE session_id=?",
                                       arguments: [now, old])
                    }
                }
                outcome = st.apply(e, now: now)
                // The turn ended under the user's eyes: there is nothing left to read.
                if watched { st.focusedAt = now }
                try st.save(db)
                state = st
            }
            var out: [String: JSONValue] = ["ok": true]
            if !previous.isEmpty { moveChannels(d, from: previous, to: e.sessionID) }
            // First hook of a session started for a thread: the thread is its own from now on, before its first prompt
            // reads its queue.
            if let start = busStarts.take(e.sessionID, now: now) { handStartedThread(d, session: e.sessionID, start, now: now) }
            if e.event == "UserPromptSubmit" {
                busWatchers.left(e.sessionID)
                _ = try? d.db.write { try RoomInbox.dropHeadsUps($0, session: e.sessionID, now: now) }
                claimSpaceMessages(d, session: e.sessionID, cwd: e.cwd)
            }
            if e.event == "UserPromptSubmit",
               let ctx = try d.db.read({ try RoomInbox.context(RoomInbox.pending($0, session: e.sessionID)) }) {
                // Marked delivered only on acknowledgement (`rooms.inbox.ack`): a hook that could not write its
                // output will deliver them on the next turn rather than lose them.
                out["output"] = .string(RoomInbox.hookOutput(context: ctx.text))
                out["ids"] = .array(ctx.ids.map { .int($0) })
            }
            // The session went on (next turn, end of turn, a question): a permission request it left open is over.
            if ["Stop", "StopFailure", "UserPromptSubmit", "SessionStart", "PreToolUse"].contains(e.event),
               !permissionAsks.cancel(where: { $0.sessionID == e.sessionID }).isEmpty {
                d.server.notifyChanged(["permission_asks"])
            }
            hookQueue.async { afterHook(d, e, outcome, state) }
            return .object(out)
        }
        // Installation: preview (`agco` path: the one from relayed declarations, `agcoPath`), then write after confirmation (Settings, `agco hook install`).
        func trackedDir(_ p: JSONValue?) throws -> String {
            guard let dir = p?["config_dir"]?.stringValue, toolProfiles(d).contains(where: { $0.configDir == dir }) else {
                throw AgtError.invalid(L("config_dir of a tracked profile expected"))
            }
            return dir
        }
        // A team message that needs no answer: the user clears the owed reply without typing in the tab.
        s.register("hooks.dismiss_reply") { p in
            guard let id = p?["session"]?.stringValue, !id.isEmpty else { throw AgtError.invalid(L("session expected")) }
            let now = nowMs()
            try d.db.write { db in
                try db.execute(sql: """
                    UPDATE session_hooks SET owed_from=NULL, owed_room=NULL, owed_at=NULL,
                      waiting_for=CASE WHEN waiting_for LIKE ? THEN NULL ELSE waiting_for END,
                      waiting_at=CASE WHEN waiting_for LIKE ? THEN NULL ELSE waiting_at END,
                      updated_at=? WHERE session_id=?
                    """, arguments: [Waiting.busReplyPattern, Waiting.busReplyPattern, now, id])
            }
            d.server.notifyChanged(["session_hooks"])
            return .object(["ok": true])
        }
        s.register("hooks.status") { _ in
            .array(toolProfiles(d).map { prof in
                let missing = HookInstaller.missing(configDir: prof.configDir)
                return ["config_dir": .string(prof.configDir), "label": .string(prof.label),
                        "installed": .bool(missing.isEmpty), "missing": .array(missing.map(JSONValue.string))]
            })
        }
        s.register("hooks.install.preview") { p in
            let dir = try trackedDir(p)
            return try JSONValue.from(try toolsWrap { try HookInstaller.preview(configDir: dir, agco: agcoPath()) })
        }
        s.register("hooks.install.apply") { p in
            let dir = try trackedDir(p)
            let changes = try toolsWrap {
                try HookInstaller.install(configDir: dir, agco: agcoPath(), expected: p?["fingerprint"]?.stringValue)
            }
            AgtLog.shared.info("hooks d'Agent Companion installés dans \(dir)/settings.json (\(changes.filter { $0.status != .present }.count) changements)")
            d.server.notifyChanged(["settings"])
            return ["ok": true, "changes": try JSONValue.from(changes)]
        }
    }

    /// First team-space messages addressed to this Mac, and broadcasts: the session starting a turn, or an idle
    /// session's watch (`agco hook rewake`), claims them if its repository is in the right scope
    /// (`BusDelivery.claim`), before reading its queue. A thread nobody follows goes to the session elected among it
    /// and the idle sessions watching (`BusElection`): the others leave it, the elected one's watch takes it within
    /// seconds. The directory is the hook's, failing that the one the daemon knows for the session.
    static func claimSpaceMessages(_ d: Daemon, session sid: String, cwd given: String?) {
        guard let svc = Services.bus else { return }
        // A room's host only leads its room: a colleague's message it picked up held the room waiting for the user
        // (2026-12-18, a login-code request from a teammate landed in the host of a pitch room).
        guard (try? d.db.read({ try isRoomHost($0, sid) })) != true else { return }
        let configs = svc.activeConfigs().filter(\.isTeamChannel)
        guard !configs.isEmpty else { return }
        let cwd = given.flatMap { $0.isEmpty ? nil : $0 } ?? (try? sessionCwd(d, sid)) ?? nil
        let now = nowMs()
        let tuned = d.setting(BusChannels.settingKey, as: BusChannels.self) ?? BusChannels()
        let channels = tuned.channels(of: sid, now: now)
        let scopes = BusChannels.merge(BusDelivery.scopes(from: cwd), channels)
        do {
            let n = try d.db.write { db in
                let rivals = try busRivals(db, me: (sid, cwd), tuned: tuned, now: now)
                return try configs.reduce(0) { sum, c in
                    sum + (try BusDelivery.claim(db, bus: c.name, identity: c.identity, session: sid, scopes: scopes, rivals: rivals))
                }
            }
            if n > 0 {
                AgtLog.shared.info("espace : \(n) message(s) remis à la session \(sid.prefix(8))")
                d.server.notifyChanged(["room_inbox", "bus_threads"])
            }
        } catch {
            AgtLog.shared.error("espace : réservation des messages pour \(sid.prefix(8)) : \(error)")
        }
    }

    /// A session left alone for longer than this is no longer offered the threads nobody follows, although its watch
    /// still runs: waking it would reread a whole conversation for a message a later prompt can pick up. What is
    /// addressed to it (thread it holds, room, open items, limit reset) wakes it whatever its age.
    static let newThreadsWithin: Int64 = 12 * 3_600_000

    static func takesNewThreads(_ d: Daemon, _ sid: String) -> Bool {
        ((try? d.db.read { try HookState.lastEvent($0, session: sid) }) ?? nil).map { nowMs() - $0 < newThreadsWithin } ?? true
    }

    /// Hands the thread to the session started for it (`BusStart`), then removes its first prompt's file.
    static func handStartedThread(_ d: Daemon, session: String, _ p: BusStarts.Pending, now: Int64) {
        do {
            let queued = try d.db.write {
                try BusDelivery.handToStarted($0, bus: p.bus, identity: p.identity, thread: p.thread, to: session, carried: p.carried, now: now)
            }
            AgtLog.shared.info("space: thread #\(p.thread) handed to \(session.prefix(8)), the session opened for it (\(queued) later message(s) put in its queue)")
            d.server.notifyChanged(["bus_threads", "room_inbox"])
        } catch {
            AgtLog.shared.error("space: thread #\(p.thread) could not be handed to \(session.prefix(8)), the session opened for it: \(error)")
        }
        if let f = p.promptFile { try? FileManager.default.removeItem(atPath: f) }
    }

    /// The sessions that can take a new message now: `me` (the session asking, none when a message arrives), the idle
    /// sessions whose watch is running and whose process is alive, and the sessions tuned to a channel (asleep or busy,
    /// on their channel only). For each, its scopes, channels, title and folder (`BusElection.Rival`).
    /// True if the session leads a room (`rooms.animator_session_id`): it takes no team-bus message.
    static func isRoomHost(_ db: Database, _ sid: String) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT 1 FROM rooms WHERE animator_session_id=? LIMIT 1", arguments: [sid]) == true
    }

    static func busRivals(_ db: Database, me: (session: String, cwd: String?)?, tuned: BusChannels,
                          now: Int64) throws -> [BusElection.Rival] {
        var who: [(session: String, cwd: String?)] = me.map { [$0] } ?? []
        for w in busWatchers.active(now: now) where w.session != me?.session {
            guard try Bool.fetchOne(db, sql: "SELECT 1 FROM live_processes WHERE session_id=? LIMIT 1",
                                    arguments: [w.session]) == true, try !isRoomHost(db, w.session),
                  try HookState.lastEvent(db, session: w.session).map({ now - $0 < newThreadsWithin }) ?? true else { continue }
            who.append(w)
        }
        // Sessions tuned to a channel and not watching: they keep their topic while asleep (process gone) or busy with a
        // turn (`BusElection`). Left out, a busy session lost its channel's messages to whichever session was idle.
        var asleep = Set<String>(), busy = Set<String>()
        for id in tuned.sessions.keys.sorted() where !who.contains(where: { $0.session == id }) {
            guard !tuned.channels(of: id, now: now).isEmpty,
                  try Bool.fetchOne(db, sql: "SELECT 1 FROM sessions WHERE id=? AND deleted_at IS NULL AND archived_at IS NULL", arguments: [id]) == true
            else { continue }
            who.append((id, nil))
            if try Bool.fetchOne(db, sql: "SELECT 1 FROM live_processes WHERE session_id=? LIMIT 1", arguments: [id]) == true {
                busy.insert(id)
            } else {
                asleep.insert(id)
            }
        }
        return try who.map { s in
            // The title the app shows (`Queries.summary`): renamed in the app, Claude Code's, then the app's generated one.
            let row = try Row.fetchOne(db, sql: """
                SELECT coalesce((SELECT user_value FROM text_fields WHERE session_id=s.id AND field='title'),
                                cc_custom_title, cc_ai_title,
                                (SELECT generated_value FROM text_fields WHERE session_id=s.id AND field='title')) AS title,
                       first_prompt, coalesce(last_message_at, 0) AS at,
                       coalesce((SELECT cwd FROM live_processes WHERE session_id=s.id LIMIT 1), s.cwd, p.cwd) AS cwd
                FROM sessions s LEFT JOIN projects p ON p.id=s.project_id WHERE s.id=?
                """, arguments: [s.session])
            let known: String? = row?["cwd"]
            let at: Int64 = row?["at"] ?? 0
            let cwd = s.cwd.flatMap { $0.isEmpty ? nil : $0 } ?? known
            let channels = tuned.channels(of: s.session, now: now)
            return BusElection.Rival(session: s.session, scopes: BusChannels.merge(BusDelivery.scopes(from: cwd), channels),
                                     channels: channels,
                                     about: BusElection.about(title: row?["title"], firstPrompt: row?["first_prompt"], cwd: cwd),
                                     lastActive: at,
                                     asleep: asleep.contains(s.session),
                                     waiting: channels.reduce(into: [:]) { out, c in
                                         if let t = tuned.topic(of: s.session, channel: c, now: now), t.state == .waiting {
                                             out[c] = t.note ?? ""
                                         }
                                     },
                                     busy: busy.contains(s.session))
        }
    }

    /// `/clear`, a compaction or `/resume`: the channels of the process's previous identifier go to the new one
    /// (`agco bus tune`), otherwise the session stops hearing them without having asked to.
    static func moveChannels(_ d: Daemon, from olds: [String], to sid: String) {
        guard var tuned = d.setting(BusChannels.settingKey, as: BusChannels.self) else { return }
        guard tuned.move(from: olds, to: sid, now: nowMs()) else { return }
        do {
            try Services.setSetting(d, BusChannels.settingKey, try JSONValue.from(tuned))
            AgtLog.shared.info("espace : canaux repris par la session \(sid.prefix(8))")
        } catch {
            AgtLog.shared.error("espace : reprise des canaux pour \(sid.prefix(8)) : \(error)")
        }
    }

    /// Follow-up of an event, outside the hook's time limit: live session scan, notification.
    static func afterHook(_ d: Daemon, _ e: HookEvent, _ outcome: HookState.Outcome, _ state: HookState) {
        d.server.notifyChanged(["session_hooks"])
        switch outcome {
        case .waiting, .cleared, .started, .failed, .turnEnded: Services.live?.refreshSoon()
        default: break
        }
        notifyHook(d, e, outcome, state)
        if e.event == "Stop" { offerMove(d, session: e.sessionID) }
    }
}
