import AgtCore
import AgtIngest
import AgtLifecycle
import AgtLive
import AgtQuota
import Foundation
import GRDB

/// Jalon 2 : état vivant, cycle de vie, capture iTerm, restauration, move, delete, move-project.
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
        live.purgeExcluded()
        let terminal = ITerm(kind: .terminal)
        live.iterm = iterm
        live.terminal = terminal
        live.onChange = { tables in
            // Une session vient de s'arrêter : un renommage d'avant la règle « un seul nom » peut maintenant
            // être écrit dans Claude Code.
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
                // Sans app pour l'afficher avec son bouton « Réveiller » : notification simple.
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
    }

    static func ids(_ p: JSONValue?) throws -> [String] {
        var raw = p?["ids"]?.stringArray ?? []
        if let one = p?["id"]?.stringValue ?? p?["session"]?.stringValue { raw.append(one) }
        guard !raw.isEmpty else { throw AgtError.invalid("session attendue (id ou ids)") }
        return raw
    }

    static func outcome(_ o: Lifecycle.ScriptOutcome) -> [String: JSONValue] {
        var r: [String: JSONValue] = ["ran": .bool(o.ran)]
        if let h = o.handoff { r["applescript"] = .string(h) }
        if let out = o.output { r["output"] = .string(out) }
        if let b = o.bundleID { r["terminal_bundle"] = .string(b) }
        return r
    }

    /// Coût d'une salle au tarif API : l'animatrice entière, les participantes depuis l'ouverture (leurs autres
    /// travaux dans l'intervalle y entrent aussi : c'est une borne haute). Clés : noms, « animatrice », « total ».
    static func roomCost(_ db: Database, _ room: Room) throws -> [String: Double] {
        var c: [String: Double] = [:]
        var total = 0.0
        if let a = try UsageLedger.sessionCost(db, sessionID: room.animatorSessionID) { c["animatrice"] = a.cost; total += a.cost }
        let since = Date(timeIntervalSince1970: TimeInterval(room.createdAt))
        for p in room.participants {
            // Session d'un collègue : son coût est sur son compte, et il le voit chez lui.
            if p.remote != nil { continue }
            if p.answersByAsk {
                // Réponses par `agco demander` : coût de ses questions (la copie interrogée n'est pas indexée).
                let x = try Double.fetchOne(db, sql: """
                    SELECT sum(cost_usd) FROM llm_runs WHERE task_type='question' AND session_id=? AND started_at >= ?
                    """, arguments: [p.sessionID, room.createdAt * 1000]) ?? 0
                c[p.name] = x; total += x
            } else if let x = try UsageLedger.sessionCost(db, sessionID: p.sessionID, since: since) { c[p.name] = x.cost; total += x.cost }
        }
        c["total"] = total
        return c
    }

    /// Budget des salles : toutes les 20 s, les salles des deux derniers jours encore ouvertes. À 80 % du budget,
    /// une notification ; au budget, l'animatrice est endormie (la salle s'arrête, l'onglet se reprend).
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
                let money = { (v: Double) in L(format: "%.2f $", v) }
                if total >= max {
                    _ = try? lc.stopRoom(r.id, reason: "budget", note: "salle « \(r.subject) » : budget de \(money(max)) atteint")
                    closeRoomRemote(d, roomID: r.id)
                    lc.onNotify(L(format: "Salle arrêtée : « %@ »", r.subject),
                                L(format: "Budget atteint : %@ pour %@. L'animatrice est endormie, sans synthèse.", money(total), money(max)), r.animatorSessionID)
                    d.server.notifyChanged(["rooms"])
                } else if total >= max * Rooms.warnShare, r.warnedAt == nil {
                    _ = try? d.db.write { db in try db.execute(sql: "UPDATE rooms SET warned_at=? WHERE id=?", arguments: [now, r.id]) }
                    lc.onNotify(L(format: "Salle « %@ »", r.subject),
                                L(format: "%lld %% du budget : %@ sur %@.", Int(Rooms.warnShare * 100), money(total), money(max)), nil)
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
            // `app` : iterm ou terminal (défaut : iTerm). `preferred` : terminal des nouveaux onglets.
            let kind = p?["app"]?.stringValue.flatMap(TerminalKind.init(rawValue:)) ?? .iterm
            let drv = lifecycle.driver(kind)
            return ["running": .bool(drv.isRunning), "permission": .string(drv.permission(ask: ask).rawValue),
                    "installed": .bool(kind.isInstalled), "app": .string(kind.rawValue),
                    "preferred": .string(lifecycle.preferred().rawValue),
                    "setting": .string(d.setting("terminal.app", as: String.self) ?? "auto")]
        }
        s.register("sessions.open") { p in
            let id = try d.resolveSession(try ids(p)[0])
            let r = try lifecycle.open(id, ask: p?["ask"]?.boolValue ?? false, localOK: p?["local_ok"]?.boolValue ?? false)
            // « Aller à l'onglet » : le tour fini est vu (état « non lu » des hooks).
            if r.outcome.ran {
                _ = try? d.db.write { db in
                    try db.execute(sql: "UPDATE session_hooks SET focused_at=? WHERE session_id=?", arguments: [nowMs(), id])
                }
                d.server.notifyChanged(["session_hooks"])
            }
            var o = outcome(r.outcome); o["action"] = .string(r.action); o["session"] = .string(id)
            if let c = r.command { o["command"] = .string(c) }
            return .object(o)
        }
        // Salles : discussion entre sessions ouvertes, menée par une session animatrice (Rooms).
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
                                            maxUSD: budget(p), cwd: p?["cwd"]?.stringValue)
            return ["room": try JSONValue.from(r.room), "prompt": .string(r.prompt)]
        }
        s.register("rooms.open") { p in
            let cols = colleagues(p)
            try checkColleagues(cols)
            let r = try lifecycle.openRoom(try ids(p).map { try d.resolveSession($0) }, colleagues: cols,
                                           subject: p?["subject"]?.stringValue ?? "", maxRounds: Int(p?["rounds"]?.intValue ?? 3),
                                           maxUSD: budget(p), cwd: p?["cwd"]?.stringValue, prompt: p?["prompt"]?.stringValue,
                                           ask: p?["ask"]?.boolValue ?? false, localOK: p?["local_ok"]?.boolValue ?? false)
            var o = outcome(r.outcome); o["room"] = try JSONValue.from(r.room); o["command"] = .string(r.command)
            let failed = sendRoomInvitations(d, r.room)
            if !failed.isEmpty { o["invitations_echouees"] = .array(failed.map { .string($0) }) }
            return .object(o)
        }
        s.register("rooms.stop") { p in
            guard let id = p?["id"]?.stringValue else { throw AgtError.invalid("salle attendue (id)") }
            let r = try lifecycle.stopRoom(id, reason: "manuel")
            if let room = try d.db.read({ try Rooms.find($0, id: id) }) { closeRoomRemote(d, roomID: room.id) }
            return ["stopped": .bool(true), "slept": .array(r.slept.map { .string($0) })]
        }
        s.register("rooms.list") { _ in
            .array(try d.db.read { try Rooms.list($0) }.map { try JSONValue.from($0) })
        }
        s.register("rooms.thread") { p in
            guard let id = p?["id"]?.stringValue else { throw AgtError.invalid("salle attendue (id)") }
            guard let room = try d.db.read({ try Rooms.find($0, id: id) }) else { throw AgtError.notFound("salle \(id) inconnue") }
            let costs = try d.db.read { try roomCost($0, room) }
            let invites = try d.db.read { try RoomRemote.invites($0, room: room.id) }
            return ["room": try JSONValue.from(room), "messages": try JSONValue.from(Rooms.thread(room)),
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
            let r = try lifecycle.wake(id, ask: p?["ask"]?.boolValue ?? false, localOK: p?["local_ok"]?.boolValue ?? false)
            var o = outcome(r.outcome); o["action"] = .string(r.action); o["session"] = .string(id)
            if let c = r.command { o["command"] = .string(c) }
            return .object(o)
        }
        s.register("sessions.wake_here") { p in
            let id = try d.resolveSession(try ids(p)[0])
            let t = try lifecycle.wakeHere(id)
            var o: [String: JSONValue] = ["session": .string(id), "config_dir": .string(t.configDir), "command": .string(t.resumeCommand)]
            if let c = t.cwd { o["cwd"] = .string(c) }
            return .object(o)
        }
        s.register("sessions.resume_command") { p in
            let id = try d.resolveSession(try ids(p)[0])
            return ["session": .string(id), "command": .string(try lifecycle.target(id).resumeCommand)]
        }
        s.register("sessions.sleep") { p in
            let list = try ids(p).map { try d.resolveSession($0) }
            let r = lifecycle.sleep(list, note: p?["note"]?.stringValue, force: p?["force"]?.boolValue ?? false,
                                    waitIdle: p?["wait_idle"]?.boolValue ?? false, localOK: p?["local_ok"]?.boolValue ?? false)
            return ["slept": .array(r.slept.map { .string($0) }), "freed_bytes": .int(r.freedBytes),
                    "scheduled": .array(r.scheduled.map { .string($0) }),
                    "skipped": .array(r.skipped.map { ["session": .string($0.0), "reason": .string($0.1)] }),
                    "applescripts": .array(r.handoffs.map { .string($0) })]
        }
        s.register("sessions.keep") { p in
            let list = try ids(p).map { try d.resolveSession($0) }
            try lifecycle.keep(list, on: p?["on"]?.boolValue ?? true)
            return ["sessions": .array(list.map { .string($0) }), "pinned": .bool(p?["on"]?.boolValue ?? true)]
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
            // Capture faite par le client (CLI dans iTerm) quand le démon n'a pas l'autorisation.
            guard let out = p?["applescript_output"]?.stringValue else { throw AgtError.invalid("applescript_output attendu") }
            let l = Snapshots.layout(from: out, live: live.refreshNow(), boot: Snapshots.bootEpoch(), now: Int(Date().timeIntervalSince1970))
            let id = try snapshots.store(l)
            return ["stored": id.map { .int($0) } ?? .null, "panes": .int(Int64(l.panes.count)),
                    "claude": .int(Int64(l.panes.filter { $0.claude != nil }.count))]
        }
        s.register("sessions.move") { p in
            let id = try d.resolveSession(try ids(p)[0])
            guard let to = p?["to"]?.stringValue else { throw AgtError.invalid("profil cible attendu (to)") }
            return try JSONValue.from(try transfer.move(id, to: to))
        }
        s.register("sessions.delete") { p in
            guard p?["confirm"]?.boolValue == true else { throw AgtError.invalid("confirmation attendue (confirm: true)") }
            let id = try d.resolveSession(try ids(p)[0])
            return try JSONValue.from(try transfer.delete(id))
        }
        s.register("projects.move") { p in
            guard let a = p?["from"]?.stringValue, let b = p?["to"]?.stringValue else { throw AgtError.invalid("from et to attendus") }
            return try JSONValue.from(try transfer.moveProject(from: a, to: b, dryRun: p?["dry_run"]?.boolValue ?? false))
        }
        /// Réglages de la passe, avec ceux que l'appel force pour un essai (seuil, règle, N, réactivité).
        func overrides(_ p: JSONValue?) -> Hibernation.Settings {
            var o = hibernation.settings()
            if let h = p?["idle_hours"]?.doubleValue { o.idleHours = h; o.policy = "heures" }
            if let pol = p?["policy"]?.stringValue { o.policy = pol }
            if let n = p?["keep_recent"]?.intValue { o.keepRecent = Int(n) }
            if let a = p?["adaptive"]?.boolValue { o.adaptive = a }
            if let v = p?["sensitivity"]?.stringValue, MemoryPressure.Sensitivity(rawValue: v) != nil { o.sensitivity = v }
            return o
        }
        s.register("hibernation.preview") { p in try JSONValue.from(hibernation.plan(overrides: overrides(p))) }
        /// Jauge des Réglages : pression lissée, dernier relevé et effet, sans relire les sessions (léger).
        s.register("hibernation.pressure") { p in
            let o = overrides(p)
            let (pressure, latest, fx) = hibernation.effect(o)
            let sens = MemoryPressure.Sensitivity(rawValue: o.sensitivity) ?? .normale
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
            // Passe immédiate ; les réglages peuvent être forcés pour un essai (seuils, N).
            try JSONValue.from(hibernation.tick(overrides: overrides(p)))
        }
    }
}
