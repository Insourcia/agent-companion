import AgtCore
import AgtIngest
import AgtLifecycle
import AgtLive
import AgtQuota
import Foundation
import GRDB

/// Milestone 2: live state, lifecycle, iTerm capture, restore, move, delete, move-project.
extension Services {
    nonisolated(unsafe) static var live: LiveService!
    nonisolated(unsafe) static var lifecycle: Lifecycle!
    nonisolated(unsafe) static var hibernation: Hibernation!
    nonisolated(unsafe) static var snapshots: Snapshots!
    nonisolated(unsafe) static var transfer: Transfer!
    nonisolated(unsafe) static var roomGuard: DispatchSourceTimer?

    static func startLifecycle(_ d: Daemon, ingest: IngestService) {
        let iterm = ITerm()
        let live = LiveService(db: d.db)
        live.excludedCwd = d.paths.llmRunsDir.normalizedPath
        live.openCodeDir = readsOpenCode ? OpenCode.dataDir() : nil
        live.purgeExcluded()
        let terminal = ITerm(kind: .terminal)
        live.iterm = iterm
        live.terminal = terminal
        live.onChange = { tables in
            // A session just stopped: a rename from before the "single name" rule can now
            // be written to Claude Code.
            let named = (try? d.db.write { try ClaudeName.flushPending($0) }) ?? []
            d.server.notifyChanged(named.isEmpty ? tables : tables + ["sessions", "text_fields"])
        }
        live.onConfigDirsSeen = { dirs in
            let known = ClaudeCodeSource.seenConfigDirs
            if !dirs.subtracting(known).isEmpty { ClaudeCodeSource.seenConfigDirs = known.union(dirs) }
        }
        let lc = Lifecycle(db: d.db, live: live, iterm: iterm, terminal: terminal)
        lc.preferred = { TerminalKind.resolve(d.setting("terminal.app", as: String.self)) }
        live.onWoke = { ids in for id in ids { lc.legacy.removeSleeping(id) } }
        lc.onChange = { d.server.notifyChanged($0) }
        lc.onNotify = { title, body, sid in
            var data: [String: JSONValue] = ["title": .string(title), "body": .string(body)]
            if let sid { data["session"] = .string(sid); data["action"] = "wake" }
            if d.server.hasSubscribers {
                d.server.broadcast(AgtEvent(event: "notify", data: .object(data)))
            } else {
                // Without the app to show it with its "Réveiller" button: plain notification.
                let s = "display notification \(Scripts.q(body)) with title \(Scripts.q(title))"
                DispatchQueue.global().async { _ = try? iterm.run(s) }
            }
        }
        let hib = Hibernation(lifecycle: lc)
        hib.observeLog = d.paths.supportDir.appendingPathComponent("hibernation-observe.jsonl")
        let snaps = Snapshots(lifecycle: lc)
        let tr = Transfer(lifecycle: lc, supportDir: d.paths.supportDir)
        tr.rescan = { ingest.scanNow { _ in } }
        Services.live = live; lifecycle = lc; hibernation = hib; snapshots = snaps; transfer = tr

        ingest.onRegistryChange = { live.refreshSoon() }
        // Closed iTerm tabs leave the live list as they close (iTerm keeps their process for Undo Close).
        let events = ITermSessionEvents(iterm: iterm)
        events.onLayout = { live.terminalLayoutChanged(present: $0) }
        events.onFocus = { toolbeltFocus.set($0) }
        events.onShown = { live.terminalShows($0); toolbelt?.shownChanged() }
        events.onTheme = { toolbeltFocus.set(theme: $0) }
        lc.activateITermSession = { events.activate(sessionID: $0) }
        if ProcessInfo.processInfo.environment["AGT_ITERM_EVENTS"] != "0" { events.start() }
        let liveInterval = Double(ProcessInfo.processInfo.environment["AGT_LIVE_INTERVAL"] ?? "") ?? 5
        live.start(interval: liveInterval)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            lc.importLegacySleeping()
            snaps.importLegacyLayouts()
        }
        hib.start()
        snaps.start()
        startRoomGuard(d, lc)
        registerLifecycleMethods(d)
        registerSwitchMethods(d)
        registerRestartMethods(d)
        registerEffortMethods(d)
        registerSetupMethods(d)
        startLeftovers(d)
        startScheduledWakes(d)
        registerRecapMethods(d)
    }

    static func ids(_ p: JSONValue?) throws -> [String] {
        var raw = p?["ids"]?.stringArray ?? []
        if let one = p?["id"]?.stringValue ?? p?["session"]?.stringValue { raw.append(one) }
        guard !raw.isEmpty else { throw AgtError.invalid(L("session expected (id or ids)")) }
        return raw
    }

    static func outcome(_ o: Lifecycle.ScriptOutcome) -> [String: JSONValue] {
        var r: [String: JSONValue] = ["ran": .bool(o.ran)]
        if let h = o.handoff { r["applescript"] = .string(h) }
        if let out = o.output { r["output"] = .string(out) }
        if let b = o.bundleID { r["terminal_bundle"] = .string(b) }
        return r
    }

    /// Cost of a room at API rates: the whole moderator, the participants since opening (their other work in the
    /// meantime counts too: this is an upper bound). Keys: names, "animatrice", "total".
    static func roomCost(_ db: Database, _ room: Room) throws -> [String: Double] {
        var c: [String: Double] = [:]
        var total = 0.0
        if let a = try UsageLedger.sessionCost(db, sessionID: room.animatorSessionID) { c["animator"] = a.cost; total += a.cost }
        let since = Date(timeIntervalSince1970: TimeInterval(room.createdAt))
        for p in room.participants {
            // A teammate's session: its cost is on their account, and they see it on their side.
            if p.remote != nil { continue }
            if p.answersByAsk {
                // Replies through `agco ask`: cost of its questions (the queried copy is not indexed).
                let x = try Double.fetchOne(db, sql: """
                    SELECT sum(cost_usd) FROM llm_runs WHERE task_type='question' AND session_id=? AND started_at >= ?
                    """, arguments: [p.sessionID, room.createdAt * 1000]) ?? 0
                c[p.name] = x; total += x
            } else if let x = try UsageLedger.sessionCost(db, sessionID: p.sessionID, since: since) { c[p.name] = x.cost; total += x.cost }
        }
        c["total"] = total
        return c
    }

    /// Room budget: every 20 s, the rooms from the last two days that are still open. At 80% of the budget, a
    /// notification; at the budget, the moderator is put to sleep (the room stops, the tab can be resumed).
    static func startRoomGuard(_ d: Daemon, _ lc: Lifecycle) {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 20, repeating: 20)
        t.setEventHandler {
            let since = Int64(Date().timeIntervalSince1970) - 2 * 86_400
            guard let rooms = try? d.db.read({ db in
                try Rooms.list(db).filter { $0.maxUSD != nil && $0.stoppedAt == nil && $0.createdAt >= since }
            }) else { return }
            for r in rooms {
                guard let max = r.maxUSD, let total = (try? d.db.read { try roomCost($0, r) })?["total"] else { continue }
                let now = Int64(Date().timeIntervalSince1970)
                let money = { (v: Double) in L(format: "$%.2f", v) }
                if total >= max {
                    _ = try? lc.stopRoom(r.id, reason: "budget", note: L(format: "room “%@”: budget of %@ reached", r.subject, money(max)))
                    closeRoomRemote(d, roomID: r.id)
                    let title = L(format: "Room stopped: “%@”", r.subject)
                    let body = L(format: "Budget reached: %@ of %@. The host session is asleep, with no summary.", money(total), money(max))
                    lc.onNotify(title, body, r.animatorSessionID)
                    mirrorToPhone(.messages, title: title, body: body)
                    d.server.notifyChanged(["rooms"])
                } else if total >= max * Rooms.warnShare, r.warnedAt == nil {
                    _ = try? d.db.write { db in try db.execute(sql: "UPDATE rooms SET warned_at=? WHERE id=?", arguments: [now, r.id]) }
                    let title = L(format: "Room “%@”", r.subject)
                    let body = L(format: "%lld%% of the budget: %@ of %@.", Int(Rooms.warnShare * 100), money(total), money(max))
                    lc.onNotify(title, body, nil)
                    mirrorToPhone(.messages, title: title, body: body)
                    d.server.notifyChanged(["rooms"])
                }
            }
        }
        t.resume()
        roomGuard = t
    }

    static func registerLifecycleMethods(_ d: Daemon) {
        registerDiagnostic(d)
        let s = d.server
        s.register("live.refresh") { _ in
            let l = live.refreshNow()
            return ["live": .int(Int64(l.count)), "iterm_tabs": .int(Int64(live.tabs().count)),
                    "iterm_permission": .string(lifecycle.iterm.permission(ask: false).rawValue)]
        }
        s.register("iterm.status") { p in
            let ask = p?["ask"]?.boolValue ?? false
            // `app`: iterm or terminal (default: iTerm). `preferred`: terminal for new tabs.
            let kind = p?["app"]?.stringValue.flatMap(TerminalKind.init(rawValue:)) ?? .iterm
            let drv = lifecycle.driver(kind)
            return ["running": .bool(drv.isRunning), "permission": .string(drv.permission(ask: ask).rawValue),
                    "installed": .bool(kind.isInstalled), "app": .string(kind.rawValue),
                    "preferred": .string(lifecycle.preferred().rawValue),
                    "setting": .string(d.setting("terminal.app", as: String.self) ?? "auto")]
        }
        s.register("sessions.open") { p in
            let id = try d.resolveSession(try ids(p)[0])
            if let to = p?["profile"]?.stringValue {
                return try resumeIn(d, session: id, profile: to, ask: p?["ask"]?.boolValue ?? false, localOK: p?["local_ok"]?.boolValue ?? false)
            }
            let r = try lifecycle.open(id, ask: p?["ask"]?.boolValue ?? false, localOK: p?["local_ok"]?.boolValue ?? false,
                                     reopenLost: true, asIs: p?["as_is"]?.boolValue ?? false)
            // "Aller à l'onglet": the finished turn is seen (hooks' "unread" state).
            if r.outcome.ran {
                _ = try? d.db.write { db in
                    try db.execute(sql: "UPDATE session_hooks SET focused_at=? WHERE session_id=?", arguments: [nowMs(), id])
                }
                d.server.notifyChanged(["session_hooks"])
            }
            var o = outcome(r.outcome); o["action"] = .string(r.action); o["session"] = .string(id)
            if let c = r.command { o["command"] = .string(c) }
            if let to = r.movedTo { o["moved_to"] = .string(to) }
            return .object(o)
        }
        // Rooms: discussion between open sessions, led by a moderator session (Rooms).
        func budget(_ p: JSONValue?) -> Double? {
            guard let v = p?["max_usd"] else { return Rooms.defaultBudget }
            if case .null = v { return nil }
            return v.doubleValue
        }
        s.register("rooms.draft") { p in
            let cols = colleagues(p)
            try checkColleagues(cols)
            let r = try lifecycle.draftRoom(try ids(p).map { try d.resolveSession($0) }, colleagues: cols,
                                            subject: p?["subject"]?.stringValue ?? "", maxRounds: Int(p?["rounds"]?.intValue ?? 3),
                                            maxUSD: budget(p), cwd: p?["cwd"]?.stringValue, hostProfile: p?["host_profile"]?.stringValue)
            // Profiles of the open participants, when there are several: the host runs under one of them.
            let profiles = try d.db.read { try ProfileRow.fetchAll($0) }
            return ["room": try JSONValue.from(r.room), "prompt": .string(r.prompt),
                    "profiles": .array(r.profiles.count < 2 ? [] : r.profiles.map { dir in
                        ["config_dir": .string(dir),
                         "label": .string(profiles.first { $0.configDir == dir }?.displayLabel ?? (dir as NSString).lastPathComponent)]
                    })]
        }
        s.register("rooms.open") { p in
            let cols = colleagues(p)
            try checkColleagues(cols)
            let r = try lifecycle.openRoom(try ids(p).map { try d.resolveSession($0) }, colleagues: cols,
                                           subject: p?["subject"]?.stringValue ?? "", maxRounds: Int(p?["rounds"]?.intValue ?? 3),
                                           maxUSD: budget(p), cwd: p?["cwd"]?.stringValue,
                                           hostProfile: p?["host_profile"]?.stringValue, prompt: p?["prompt"]?.stringValue,
                                           ask: p?["ask"]?.boolValue ?? false, localOK: p?["local_ok"]?.boolValue ?? false)
            var o = outcome(r.outcome); o["room"] = try JSONValue.from(r.room); o["command"] = .string(r.command)
            let failed = sendRoomInvitations(d, r.room)
            if !failed.isEmpty { o["failed_invitations"] = .array(failed.map { .string($0) }) }
            return .object(o)
        }
        s.register("rooms.stop") { p in
            guard let id = p?["id"]?.stringValue else { throw AgtError.invalid(L("room expected (id)")) }
            let r = try lifecycle.stopRoom(id, reason: "manual")
            if let room = try d.db.read({ try Rooms.find($0, id: id) }) { closeRoomRemote(d, roomID: room.id) }
            return ["stopped": .bool(true), "slept": .array(r.slept.map { .string($0) })]
        }
        s.register("rooms.list") { _ in
            .array(try d.db.read { try Rooms.list($0) }.map { try JSONValue.from($0) })
        }
        s.register("rooms.thread") { p in
            guard let id = p?["id"]?.stringValue else { throw AgtError.invalid(L("room expected (id)")) }
            guard let room = try d.db.read({ try Rooms.find($0, id: id) }) else { throw AgtError.notFound(L(format: "unknown room %@", id)) }
            let costs = try d.db.read { try roomCost($0, room) }
            let invites = try d.db.read { try RoomRemote.invites($0, room: room.id) }
            let copies = try d.db.read {
                try String.fetchAll($0, sql: "SELECT transcript_path FROM session_copies WHERE session_id=? AND is_subagent=0",
                                    arguments: [room.animatorSessionID])
            }
            return ["room": try JSONValue.from(room), "messages": try JSONValue.from(Rooms.thread(room, indexed: copies)),
                    "cost_usd": .object(costs.mapValues { .double($0) }), "invitations": .array(invites.map(inviteJSON))]
        }
        s.register("sessions.forget") { p in
            let id = try d.resolveSession(try ids(p)[0])
            let asleep = try d.db.read { db in try Bool.fetchOne(db, sql: "SELECT 1 FROM sleep_states WHERE session_id=?", arguments: [id]) } ?? false
            if asleep { lifecycle.clearSleep([id]) }
            return ["session": .string(id), "forgotten": .bool(asleep)]
        }
        s.register("sessions.wake") { p in
            let id = try d.resolveSession(try ids(p)[0])
            if let to = p?["profile"]?.stringValue {
                return try resumeIn(d, session: id, profile: to, ask: p?["ask"]?.boolValue ?? false, localOK: p?["local_ok"]?.boolValue ?? false)
            }
            let r = try lifecycle.wake(id, ask: p?["ask"]?.boolValue ?? false, localOK: p?["local_ok"]?.boolValue ?? false,
                                       asIs: p?["as_is"]?.boolValue ?? false)
            var o = outcome(r.outcome); o["action"] = .string(r.action); o["session"] = .string(id)
            if let c = r.command { o["command"] = .string(c) }
            if let to = r.movedTo { o["moved_to"] = .string(to) }
            return .object(o)
        }
        s.register("sessions.wake_here") { p in
            let id = try d.resolveSession(try ids(p)[0])
            let t = try lifecycle.wakeHere(id, asIs: p?["as_is"]?.boolValue ?? false)
            var o: [String: JSONValue] = ["session": .string(id), "config_dir": .string(t.configDir), "command": .string(t.resumeCommand)]
            if let c = t.cwd { o["cwd"] = .string(c) }
            if let m = t.model { o["model"] = .string(m) }
            if let e = t.effort { o["effort"] = .string(e) }
            return .object(o)
        }
        s.register("sessions.resume_command") { p in
            let id = try d.resolveSession(try ids(p)[0])
            let cmd = try d.db.read { try Queries.detail($0, id: id)?.resumeCommand } ?? lifecycle.target(id).resumeCommand
            return ["session": .string(id), "command": .string(cmd)]
        }
        // Hides a session's cache countdown in the app and the toolbelt, until its next request.
        s.register("caches.dismiss") { p in
            let id = try d.resolveSession(try ids(p)[0])
            let done = try d.db.write { try CacheDismissals.dismiss($0, sessionID: id) }
            if done { d.server.notifyChanged(["sessions"]) }
            return ["session": .string(id), "dismissed": .bool(done)]
        }
        s.register("sessions.sleep") { p in
            let list = try ids(p).map { try d.resolveSession($0) }
            let r = lifecycle.sleep(list, note: p?["note"]?.stringValue, force: p?["force"]?.boolValue ?? false,
                                    waitIdle: p?["wait_idle"]?.boolValue ?? false, localOK: p?["local_ok"]?.boolValue ?? false)
            return ["slept": .array(r.slept.map { .string($0) }), "freed_bytes": .int(r.freedBytes),
                    "wake_at": .object(r.wakeAt.mapValues { .int($0) }),
                    "scheduled": .array(r.scheduled.map { .string($0) }),
                    "skipped": .array(r.skipped.map { ["session": .string($0.0), "reason": .string($0.1)] }),
                    "applescripts": .array(r.handoffs.map { .string($0) })]
        }
        s.register("sessions.keep") { p in
            let list = try ids(p).map { try d.resolveSession($0) }
            try lifecycle.keep(list, on: p?["on"]?.boolValue ?? true)
            return ["sessions": .array(list.map { .string($0) }), "pinned": .bool(p?["on"]?.boolValue ?? true)]
        }
        /// `on: false` puts them back in the lists. An open session is put to sleep first; one that cannot be (busy) is
        /// left as it is and returned in `skipped`. Its planned wake-ups (end of
        /// a limit, scheduled by Claude Code) are dropped with it: a session put aside does not come back on its own.
        s.register("sessions.archive") { p in
            let list = try ids(p).map { try d.resolveSession($0) }
            guard p?["on"]?.boolValue ?? true else {
                try lifecycle.archive(list, on: false)
                return ["unarchived": .array(list.map { .string($0) })]
            }
            _ = live.refreshNow()
            let open = list.filter { live.live(sessionID: $0) != nil }
            let r = open.isEmpty ? Lifecycle.SleepResult() : lifecycle.sleep(open, note: nil, localOK: p?["local_ok"]?.boolValue ?? false)
            let left = Set(r.skipped.map(\.0))
            let done = list.filter { !left.contains($0) }
            for id in done { cancelWake(d, session: id); dropScheduledWake(d, session: id) }
            try lifecycle.archive(done, on: true)
            return ["archived": .array(done.map { .string($0) }), "slept": .array(r.slept.map { .string($0) }),
                    "freed_bytes": .int(r.freedBytes),
                    "skipped": .array(r.skipped.map { ["session": .string($0.0), "reason": .string($0.1)] }),
                    "applescripts": .array(r.handoffs.map { .string($0) })]
        }
        s.register("sessions.restore") { p in
            var o = Snapshots.RestoreOptions()
            o.typeOnly = p?["type_only"]?.boolValue ?? false
            o.dryRun = p?["dry_run"]?.boolValue ?? false
            o.all = p?["all"]?.boolValue ?? false
            o.current = p?["current"]?.boolValue ?? false
            o.snapshotID = p?["snapshot"]?.intValue
            o.localOK = p?["local_ok"]?.boolValue ?? false
            if let st = p?["stagger"]?.intValue { o.stagger = Int(st) }
            if let only = p?["only"]?.stringArray, p?["only"] != nil { o.only = Set(only) }
            return try JSONValue.from(try snapshots.restore(o))
        }
        s.register("iterm.capture") { _ in
            guard lifecycle.iterm.permission(ask: false) == .granted else {
                throw AgtError.refused(ITerm.Failure.notAllowed(lifecycle.iterm.permission(ask: false)).description)
            }
            let id = try snapshots.capture()
            return ["stored": id.map { .int($0) } ?? .null]
        }
        s.register("iterm.store_layout") { p in
            // Capture made by the client (CLI in iTerm) when the daemon lacks the permission.
            guard let out = p?["applescript_output"]?.stringValue else { throw AgtError.invalid(L("applescript_output expected")) }
            let l = Snapshots.layout(from: out, live: live.refreshNow(), boot: Snapshots.bootEpoch(), now: Int(Date().timeIntervalSince1970))
            let id = try snapshots.store(l)
            return ["stored": id.map { .int($0) } ?? .null, "panes": .int(Int64(l.panes.count)),
                    "claude": .int(Int64(l.panes.filter { $0.claude != nil }.count))]
        }
        s.register("sessions.move") { p in
            let id = try d.resolveSession(try ids(p)[0])
            guard let to = p?["to"]?.stringValue else { throw AgtError.invalid(L("target profile expected (to)")) }
            // A running session is put to sleep, moved and resumed in its tab, as from the app.
            if live.refreshNow().contains(where: { $0.entry.sessionId == id }) {
                return try relocate(d, session: id, to: to, localOK: p?["local_ok"]?.boolValue ?? false)
            }
            return try JSONValue.from(try transfer.move(id, to: to))
        }
        s.register("sessions.delete") { p in
            guard p?["confirm"]?.boolValue == true else { throw AgtError.invalid(L("confirmation expected (confirm: true)")) }
            let list = try ids(p).map { try d.resolveSession($0) }
            if list.count == 1 { return try JSONValue.from(try transfer.delete(list[0])) }
            var deleted: [String] = [], trashed: [String] = [], purged = 0, skipped: [JSONValue] = []
            for id in list {
                do {
                    let r = try transfer.delete(id)
                    deleted.append(id); trashed += r.trashed; purged += r.messages_purged
                } catch {
                    skipped.append(["session": .string(id), "reason": .string((error as? AgtError)?.message ?? "\(error)")])
                }
            }
            return ["deleted": .array(deleted.map { .string($0) }), "trashed": .array(trashed.map { .string($0) }),
                    "messages_purged": .int(Int64(purged)), "skipped": .array(skipped)]
        }
        s.register("projects.move") { p in
            guard let a = p?["from"]?.stringValue, let b = p?["to"]?.stringValue else { throw AgtError.invalid(L("from and to expected")) }
            return try JSONValue.from(try transfer.moveProject(from: a, to: b, dryRun: p?["dry_run"]?.boolValue ?? false))
        }
        /// Pass settings, with those the call overrides for a trial (threshold, rule, N, responsiveness).
        func overrides(_ p: JSONValue?) -> Hibernation.Settings {
            var o = hibernation.settings()
            if let h = p?["idle_hours"]?.doubleValue { o.idleHours = h; o.policy = Hibernation.Level.hoursPolicy }
            if let pol = p?["policy"]?.stringValue { o.policy = Hibernation.Level.policy(pol) }
            if let n = p?["keep_recent"]?.intValue { o.keepRecent = Int(n) }
            if let a = p?["adaptive"]?.boolValue { o.adaptive = a }
            if let v = p?["sensitivity"]?.stringValue, let sens = MemoryPressure.Sensitivity(parsing: v) { o.sensitivity = sens.rawValue }
            return o
        }
        s.register("hibernation.preview") { p in try JSONValue.from(hibernation.plan(overrides: overrides(p))) }
        /// Settings gauge: smoothed pressure, last reading and effect, without rereading the sessions (lightweight).
        s.register("hibernation.pressure") { p in
            let o = overrides(p)
            let (pressure, latest, fx) = hibernation.effect(o)
            let sens = MemoryPressure.Sensitivity(rawValue: o.sensitivity) ?? .normal
            var out: [String: JSONValue] = [
                "pressure": .double((pressure * 100).rounded() / 100), "macos_level": .int(Int64(latest.level)),
                "adaptive": .bool(o.adaptive), "sensitivity": .string(sens.rawValue),
                "calm_pct": .double(sens.calm), "full_pct": .double(sens.full),
                "threshold_h": .double(fx.thresholdHours), "keep_recent": .int(Int64(fx.keepRecent)),
                "interval_min": .double(fx.intervalMinutes), "budget_factor": .double(fx.budgetFactor),
            ]
            if let f = latest.freePct { out["free_pct"] = .int(Int64(f)) }
            if let level = Hibernation.Level(rawValue: o.policy) {
                out["budget_bytes"] = .int(Hibernation.budget(level, ram: Int64(ProcessInfo.processInfo.physicalMemory), factor: fx.budgetFactor))
            }
            return .object(out)
        }
        s.register("hibernation.report") { _ in try JSONValue.from(hibernation.report()) }
        s.register("hibernation.run") { p in
            // Immediate pass; the settings can be overridden for a trial (thresholds, N).
            try JSONValue.from(hibernation.tick(overrides: overrides(p)))
        }
    }
}
