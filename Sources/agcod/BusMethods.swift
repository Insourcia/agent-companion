import AgtBus
import AgtCore
import Foundation
import GRDB

/// Daemon `bus.*` methods (spec §8) and notifications for messages addressed to this machine.
extension Services {
    nonisolated(unsafe) static var bus: BusService!

    /// Space teams whose bus is turned off (`bus.space.off` setting).
    static let spaceOffKey = "bus.space.off"
    /// Bus `agco bus` uses when several are active (`agco bus use`).
    static let busDefaultKey = "bus.default"

    static func startBus(_ d: Daemon) {
        let helpers = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        let svc = BusService(db: d.db, supportDir: d.paths.supportDir, helpersDir: helpers)
        bus = svc
        svc.enabledBuses = { Set(d.setting("bus.enabled", as: [String].self) ?? []) }
        svc.localEnabled = { d.setting("bus.local.enabled", as: Bool.self) ?? false }
        svc.localPort = { d.setting("bus.local.port", as: Int.self) ?? 4250 }
        let hub = SpaceBuses(d)
        spaceBuses = hub
        svc.spaceConfigs = { hub.configs() }
        svc.spaceChannel = { hub.channel(for: $0) }
        svc.spaceOff = { Set(d.setting(spaceOffKey, as: [String].self) ?? []) }
        svc.peerConfigs = { peerBuses?.configs() ?? [] }
        svc.peerChannel = { peerBuses?.channel(for: $0) }
        svc.peerState = { peerBuses?.state($0) ?? ("injoignable", L("peer to peer unavailable")) }
        svc.peerSend = { c, m, devices in
            guard let b = peerBuses else { throw AgtError.refused(L("peer to peer unavailable")) }
            return try b.send(c, m, devices)
        }
        svc.onChange = { d.server.notifyChanged($0) }
        svc.onIncoming = { c, thread, env, ts, ref in
            // Room message between teammates: handled separately, with no regular notification or auto-reply.
            let room = roomIncoming(d, c, thread, env, sentAt: ts)
            publishBusMessage(c, thread: thread, env, room: room)
            if room { return }
            deliverToSession(d, c, thread, env, sentAt: ts, ref: ref)
            notifyIncoming(d, c, thread, env)
            autoReply(d, svc, c, thread, env)
        }
        svc.start()
        registerBusMethods(d, svc)
        registerAutoReplyMethods(d, svc)
        startTeam(d, bus: svc)
        registerSpaceMethods(d, natsPath: svc.natsPath)
        registerKitMethods(d, natsPath: svc.natsPath)
        registerSendMethods(d, svc)
        registerRoomRemoteMethods(d, svc)
        hub.afterRefresh = { checkKitUpdates(d, natsPath: svc.natsPath) }
        hub.start()
        let arrivals = SpaceArrivals(d)
        spaceArrivals = arrivals
        arrivals.start()
        startBusWakeups(d)
    }

    /// Direct message from the team space, delivered as soon as it arrives to the session that follows its thread: the
    /// one it was handed to, the one on this Mac that wrote to it (the sender's session label), or the one that claimed
    /// it; or to the session of another topic inside the thread (`BusDelivery.arrival`). Open, the session gets it from
    /// its watch or on its next turn (`RoomInbox`, source "bus"); closed or asleep, the message waits in its queue and
    /// the session is reopened (`runBusWakeups`). Nobody follows the thread: nothing is guessed here, the first turn of
    /// a session in the right scope will claim it (`BusDelivery.claim`). A session in auto-reply mode does not get it:
    /// it would reply twice. The legacy bus has its own delivery scripts: only the space goes through here.
    static func deliverToSession(_ d: Daemon, _ c: BusConfig, _ thread: String, _ env: BusEnvelope, sentAt: Int64, ref: String) {
        guard c.isTeamChannel, env.recipient == c.identity else { return }
        let now = nowMs()
        let tuned = d.setting(BusChannels.settingKey, as: BusChannels.self) ?? BusChannels()
        let posted = try? d.db.write { db -> Bool in
            let rivals = try busRivals(db, me: nil, tuned: tuned, now: now)
            guard let to = try BusDelivery.arrival(db, bus: c.name, identity: c.identity, thread: thread, text: env.text,
                                                   rivals: rivals, now: now),
                  try BusAutoReply.mode(db, session: to.session) == .off,
                  try Bool.fetchOne(db, sql: "SELECT 1 FROM room_inbox WHERE ref=?", arguments: [ref]) != true
            else { return false }
            _ = try RoomInbox.post(db, room: "\(c.name) #\(thread)", session: to.session, author: env.senderName, text: env.text,
                                   now: sentAt, source: "bus", ref: ref, route: to.why)
            return true
        }
        if posted == true { d.server.notifyChanged(["room_inbox"]) }
    }

    static func notifyIncoming(_ d: Daemon, _ c: BusConfig, _ thread: String, _ env: BusEnvelope) {
        let title = "\(env.sender) → \(env.recipient)\(env.scope.map { " [\($0)]" } ?? "")"
        notify(d, title: title, body: env.text, bus: c.name, thread: thread)
    }

    static func setSetting(_ d: Daemon, _ key: String, _ value: JSONValue) throws {
        let data = try JSONEncoder.agtLine.encode(value)
        try d.db.write { db in
            try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                           arguments: [key, String(decoding: data, as: UTF8.self)])
        }
        d.server.notifyChanged(["settings"])
    }

    /// Session to open for a thread, chosen like `agco bus where` (`BusWhere`): the first open one among the reliable
    /// traces (claim, receipt, reply), otherwise the first of them, otherwise a session in the correspondent's
    /// repository, preferably an open one.
    static func resolveThreadSession(_ d: Daemon, _ c: BusConfig, _ thread: String) throws -> String {
        try d.db.read { db in
            if let handed = try String.fetchOne(db, sql: """
                SELECT claimed_by FROM bus_threads WHERE bus_id=? AND thread=? AND handed_at IS NOT NULL
                """, arguments: [c.name, thread]), !handed.isEmpty { return handed }
            let cands = try BusWhere.candidates(db, bus: c.name, identity: c.identity, thread: thread)
            let proven = cands.filter(\.proven)
            if let s = proven.first(where: \.live) ?? proven.first { return s.session }
            if let s = cands.first(where: \.live) ?? cands.first { return s.session }
            throw AgtError.notFound(L(format: "no session attached to thread #%@: no claim, no receipt, no reply, no project from the correspondent's repository (agco bus where %@ for the brief)",
                                         thread, thread))
        }
    }

    static func sessionCwd(_ d: Daemon, _ id: String) throws -> String? {
        try d.db.read { db in
            try String.fetchOne(db, sql: """
                SELECT coalesce((SELECT cwd FROM live_processes WHERE session_id=s.id LIMIT 1), p.cwd)
                FROM sessions s LEFT JOIN projects p ON p.id=s.project_id WHERE s.id=?
                """, arguments: [id])
        }
    }

    static func registerBusMethods(_ d: Daemon, _ svc: BusService) {
        let s = d.server
        s.register("bus.status") { _ in
            let st = svc.currentStates()
            let team = svc.teamConfigs()
            let space = svc.spaceConfigs()
            let peers = svc.peerConfigs()
            return [
                "buses": .array(st.map { b in
                    var o: [String: JSONValue] = ["bus": .string(b.bus), "local": .bool(b.local), "enabled": .bool(b.enabled),
                                                  "status": .string(b.status), "url": .string(b.url), "identity": .string(b.identity)]
                    if let det = b.detail { o["detail"] = .string(det) }
                    if let c = team.first(where: { $0.name == b.bus }) ?? (b.local ? svc.localConfig() : nil) {
                        // The local bus publishes by itself when the scripts are missing (`BusService.send`): only
                        // a team bus needs them.
                        if !b.local { o["scripts"] = .bool(svc.script("agent-bus-say.sh", for: c) != nil) }
                        o["label"] = .string(c.label)
                    }
                    if let c = space.first(where: { $0.name == b.bus }), let e = c.space {
                        o["label"] = .string(c.label)
                        o["space"] = ["server": .string(e.server), "team": .string(e.team), "name": .string(e.teamName)]
                    }
                    if let c = peers.first(where: { $0.name == b.bus }), let e = c.peer {
                        o["label"] = .string(c.label)
                        o["peer"] = ["team": .string(e.team), "name": .string(e.teamName)]
                    }
                    return .object(o)
                }),
                "team_home": .string(svc.teamHome.path),
                "default": d.setting(busDefaultKey, as: String.self).map { .string($0) } ?? .null,
                "team_found": .bool(!team.isEmpty),
                "local_enabled": .bool(d.setting("bus.local.enabled", as: Bool.self) ?? false),
                "nats": .string(svc.natsPath), "nats_server": .string(svc.natsServerPath),
            ]
        }
        s.register("bus.enable") { p in
            guard let name = p?["bus"]?.stringValue, let on = p?["enabled"]?.boolValue else { throw AgtError.invalid(L("bus and enabled expected")) }
            if name == "local" {
                try setSetting(d, "bus.local.enabled", .bool(on))
                if let port = p?["port"]?.intValue { try setSetting(d, "bus.local.port", .int(port)) }
            } else if (svc.spaceConfigs() + svc.peerConfigs()).contains(where: { $0.name == name }) {
                var off = Set(d.setting(spaceOffKey, as: [String].self) ?? [])
                if on { off.remove(name) } else { off.insert(name) }
                try setSetting(d, spaceOffKey, .array(off.sorted().map { .string($0) }))
            } else {
                guard svc.teamConfigs().contains(where: { $0.name == name }) else { throw AgtError.notFound(L(format: "bus %@ missing from %@/buses", name, svc.teamHome.path)) }
                var set = Set(d.setting("bus.enabled", as: [String].self) ?? [])
                if on { set.insert(name) } else { set.remove(name) }
                try setSetting(d, "bus.enabled", .array(set.sorted().map { .string($0) }))
            }
            svc.refresh()
            return ["ok": true, "bus": .string(name), "enabled": .bool(on)]
        }
        // Default bus of `agco bus` when several are active: the way to move from the space team to the peer-to-peer
        // one without turning the space off. Empty: no default.
        // Channels of a session (`agco bus tune`): added with `channels`, all removed with `forget`, read with neither.
        // Without `session`: every session's channels.
        s.register("bus.tune") { p in
            let now = nowMs()
            var all = d.setting(BusChannels.settingKey, as: BusChannels.self) ?? BusChannels()
            guard let raw = p?["session"]?.stringValue, !raw.isEmpty else {
                all.prune(now: now)
                return ["sessions": .object(all.sessions.mapValues { .array($0.channels.map { .string($0) }) })]
            }
            let sid = (try? d.resolveSession(raw)) ?? raw
            let add = (p?["channels"]?.arrayValue ?? []).compactMap(\.stringValue)
            if let bad = add.first(where: { !BusChannels.valid($0) }) {
                throw AgtError.invalid(L(format: "invalid channel %@: letters, digits, . _ - only, and not all", bad))
            }
            if p?["forget"]?.boolValue == true {
                all.forget(session: sid)
            } else if !add.isEmpty {
                all.tune(session: sid, channels: add, now: now)
            } else {
                return ["session": .string(sid), "channels": .array(all.channels(of: sid, now: now).map { .string($0) })]
            }
            try setSetting(d, BusChannels.settingKey, try JSONValue.from(all))
            return ["session": .string(sid), "channels": .array(all.channels(of: sid, now: now).map { .string($0) })]
        }
        /// State of a topic a session holds through a channel (`agco bus topic`): in progress, waiting for the
        /// user's decision, or done (the channel is released).
        s.register("bus.topic") { p in
            let now = nowMs()
            guard let raw = p?["session"]?.stringValue, let channel = p?["channel"]?.stringValue,
                  let state = p?["state"]?.stringValue else { throw AgtError.invalid(L("session, channel and state expected")) }
            guard BusChannels.valid(channel) else {
                throw AgtError.invalid(L(format: "invalid channel %@: letters, digits, . _ - only, and not all", channel))
            }
            let sid = (try? d.resolveSession(raw)) ?? raw
            var all = d.setting(BusChannels.settingKey, as: BusChannels.self) ?? BusChannels()
            switch state {
            case "done": all.release(session: sid, channel: channel, now: now)
            case "waiting": all.setTopic(session: sid, channel: channel, state: .waiting, note: p?["note"]?.stringValue, now: now)
            case "active": all.setTopic(session: sid, channel: channel, state: .active, note: p?["note"]?.stringValue, now: now)
            default: throw AgtError.invalid(L(format: "unknown state %@: active, waiting or done", state))
            }
            try setSetting(d, BusChannels.settingKey, try JSONValue.from(all))
            return ["session": .string(sid), "channels": .array(all.channels(of: sid, now: now).map { .string($0) })]
        }
        /// Every topic held through a channel, with its session, state and what it waits for (`agco bus topics`).
        s.register("bus.topics") { _ in
            let now = nowMs()
            var all = d.setting(BusChannels.settingKey, as: BusChannels.self) ?? BusChannels()
            all.prune(now: now)
            var out: [JSONValue] = []
            for (sid, e) in all.sessions.sorted(by: { $0.key < $1.key }) {
                let row = try d.db.read { db in
                    try Row.fetchOne(db, sql: """
                        SELECT coalesce(cc_custom_title, cc_ai_title, '') AS title,
                               EXISTS(SELECT 1 FROM live_processes WHERE session_id=s.id) AS live
                        FROM sessions s WHERE s.id=?
                        """, arguments: [sid])
                }
                for c in e.channels {
                    let t = e.topics?[c]
                    var o: [String: JSONValue] = ["session": .string(sid), "title": .string(row?["title"] ?? ""),
                                                  "live": .bool(row?["live"] ?? false), "channel": .string(c),
                                                  "state": .string(t?.state.rawValue ?? "active"),
                                                  "expires_at": .int(e.updated + BusChannels.ttl)]
                    if let n = t?.note { o["note"] = .string(n) }
                    out.append(.object(o))
                }
            }
            return ["topics": .array(out)]
        }
        s.register("bus.use") { p in
            let name = p?["bus"]?.stringValue ?? ""
            if name.isEmpty {
                try d.db.write { try $0.execute(sql: "DELETE FROM settings WHERE key=?", arguments: [busDefaultKey]) }
                d.server.notifyChanged(["settings"])
                return ["ok": true, "default": .null]
            }
            _ = try svc.config(name)
            try setSetting(d, busDefaultKey, .string(name))
            return ["ok": true, "default": .string(name)]
        }
        s.register("bus.queue") { p in
            guard let name = p?["bus"]?.stringValue else { throw AgtError.invalid(L("bus expected")) }
            let c = try svc.config(name)
            guard c.peer != nil, let b = peerBuses else { return ["items": .array([])] }
            return try b.queue(c)
        }
        s.register("bus.read") { p in
            guard let name = p?["bus"]?.stringValue else { throw AgtError.invalid(L("bus expected")) }
            let c = try svc.config(name)
            try d.db.write { try BusStore.markRead($0, bus: c, thread: p?["thread"]?.stringValue) }
            d.server.notifyChanged(["bus_threads"])
            return ["ok": true]
        }
        /// Closes a thread without replying ("Close without replying"): the menu bar bubble no longer reminds of it until
        /// a new message comes. `upto` puts back the date returned by an earlier call (`null`: reopens the thread).
        s.register("bus.dismiss") { p in
            guard let name = p?["bus"]?.stringValue, let thread = p?["thread"]?.stringValue else { throw AgtError.invalid(L("bus and thread expected")) }
            let c = try svc.config(name)
            let upto: Int64?? = p?["upto"].map(\.intValue)
            let previous = try d.db.write { try BusStore.dismiss($0, bus: c, thread: thread, upto: upto) }
            d.server.notifyChanged(["bus_threads"])
            return ["ok": true, "previous": previous.map { .int($0) } ?? .null]
        }
        s.register("bus.detach") { p in
            guard let name = p?["bus"]?.stringValue, let stream = p?["stream"]?.stringValue, let seq = p?["seq"]?.intValue
            else { throw AgtError.invalid(L("bus, stream and seq expected")) }
            let c = try svc.config(name)
            let to = try d.db.write { try BusStore.detach($0, bus: c, stream: stream, seq: Int64(seq)) }
            d.server.notifyChanged(["bus_messages", "bus_threads"])
            return ["thread": .string(to)]
        }
        s.register("bus.resolve") { p in
            guard let name = p?["bus"]?.stringValue, let thread = p?["thread"]?.stringValue else { throw AgtError.invalid(L("bus and thread expected")) }
            return ["session": .string(try resolveThreadSession(d, try svc.config(name), thread))]
        }
        /// Gives a thread to a session by hand ("Give to…", `agco bus hand`): it follows the thread from now on.
        s.register("bus.hand") { p in
            guard let name = p?["bus"]?.stringValue, let thread = p?["thread"]?.stringValue,
                  let raw = p?["session"]?.stringValue else { throw AgtError.invalid(L("bus, thread and session expected")) }
            let c = try svc.config(name)
            let sid = try d.resolveSession(raw)
            let moved = try d.db.write { try BusDelivery.hand($0, bus: c.name, identity: c.identity, thread: thread, to: sid) }
            AgtLog.shared.info("space: thread #\(thread) handed to \(sid.prefix(8)), \(moved) message(s) still unanswered put in its queue")
            d.server.notifyChanged(["bus_threads", "room_inbox"])
            return ["ok": true, "session": .string(sid), "moved": .int(Int64(moved))]
        }
        s.register("bus.go") { p in
            guard let name = p?["bus"]?.stringValue, let thread = p?["thread"]?.stringValue else { throw AgtError.invalid(L("bus and thread expected")) }
            let c = try svc.config(name)
            let id = try resolveThreadSession(d, c, thread)
            let r = try lifecycle.open(id, ask: p?["ask"]?.boolValue ?? false, localOK: p?["local_ok"]?.boolValue ?? false,
                                     reopenLost: true)
            try d.db.write { try BusStore.markRead($0, bus: c, thread: thread) }
            d.server.notifyChanged(["bus_threads"])
            var o = outcome(r.outcome)
            o["session"] = .string(id); o["action"] = .string(r.action)
            if let cmd = r.command { o["command"] = .string(cmd) }
            return .object(o)
        }
        /// New session for a thread ("New session…", `agco bus start`): a tab in `cwd` (default: the folder of the
        /// session attached to the thread), started with the thread in its first prompt. The thread is handed to it on
        /// its first hook (`BusStarts`).
        s.register("bus.start") { p in
            guard let name = p?["bus"]?.stringValue, let thread = p?["thread"]?.stringValue else { throw AgtError.invalid(L("bus and thread expected")) }
            let c = try svc.config(name)
            let messages = try d.db.read { db in
                try Row.fetchAll(db, sql: "SELECT stream, seq, sender, ts, text FROM bus_messages WHERE bus_id=? AND thread=? ORDER BY ts, seq",
                                 arguments: [name, thread]).map {
                    BusStart.Message(stream: $0["stream"] ?? "", seq: $0["seq"] ?? 0, sender: $0["sender"] ?? "?", ts: $0["ts"] ?? 0, text: $0["text"] ?? "")
                }
            }
            guard !messages.isEmpty else { throw AgtError.notFound(L(format: "no message in thread #%@", thread)) }
            let asked = p?["cwd"]?.stringValue.map { ($0 as NSString).expandingTildeInPath }.flatMap { $0.isEmpty ? nil : $0 }
            let holder = asked == nil ? (try? resolveThreadSession(d, c, thread)) : nil
            let cwd = asked ?? holder.flatMap { try? sessionCwd(d, $0) } ?? NSHomeDirectory()
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
                throw AgtError.invalid(L(format: "folder not found: %@", cwd))
            }
            let configDir = try newSessionProfile(d, cwd: cwd)
            let setup = try d.db.read { try CurrentSetup.load($0) }
            let id = UUID().uuidString.lowercased()
            let brief = BusStart.prompt(bus: name, busLabel: c.label, thread: thread, me: c.identity, messages: messages)
            let file = try BusStart.writePrompt(brief.text, session: id)
            let cmd = BusStart.launchCommand(cwd: cwd, configDir: configDir, session: id, promptFile: file, model: setup.model, effort: setup.effort)
            busStarts.add(id, .init(bus: name, identity: c.identity, thread: thread, carried: brief.carried, promptFile: file, at: nowMs()))
            var out: [String: JSONValue]
            do {
                out = outcome(try lifecycle.newTab(command: cmd, ask: p?["ask"]?.boolValue ?? false, localOK: p?["local_ok"]?.boolValue ?? false))
            } catch {
                busStarts.cancel(id)
                try? FileManager.default.removeItem(atPath: file)
                throw error
            }
            try d.db.write { try BusStore.markRead($0, bus: c, thread: thread) }
            d.server.notifyChanged(["bus_threads"])
            AgtLog.shared.info("space: new session \(id.prefix(8)) opened for thread #\(thread) in \(cwd)")
            out["session"] = .string(id); out["action"] = .string("nouvel_onglet"); out["command"] = .string(cmd); out["cwd"] = .string(cwd)
            return .object(out)
        }
        /// Draft reply to a thread, written by the session attached to the thread ("Ask this session…").
        /// Nothing is sent: the draft, redacted like a diagnostic, goes back to the app.
        s.register("bus.draft") { p in
            guard let name = p?["bus"]?.stringValue, let thread = p?["thread"]?.stringValue else { throw AgtError.invalid(L("bus and thread expected")) }
            let c = try svc.config(name)
            let id = try p?["session"]?.stringValue.map { try d.resolveSession($0) } ?? resolveThreadSession(d, c, thread)
            let rows = try d.db.read { db in
                try Row.fetchAll(db, sql: "SELECT sender, text FROM bus_messages WHERE bus_id=? AND thread=? ORDER BY ts, seq",
                                 arguments: [name, thread])
            }
            let msgs = rows.map { (sender: ($0["sender"] as String?) ?? "?", text: ($0["text"] as String?) ?? "") }
            guard let last = msgs.last(where: { BusEnvelope.parse("2000-01-01 \($0.sender)>x: .")?.senderName != c.identity }) else {
                throw AgtError.invalid(L("no message received in this thread"))
            }
            let remote = BusEnvelope.parse("2000-01-01 \(last.sender)>x: .")?.senderName ?? last.sender
            let question = SessionAsk.busDraftQuestion(thread: msgs, me: c.identity, remote: remote)
            let r = try askSession(d, id: id, question: question, maxUSD: p?["max_usd"]?.doubleValue)
            guard case .object(var o) = r else { return r }
            o["draft"] = .string(Outbound.clean(r["answer"]?.stringValue ?? ""))
            o["answer"] = nil
            return .object(o)
        }

        s.register("bus.send") { p in
            guard let name = p?["bus"]?.stringValue, let to = p?["to"]?.stringValue, !to.isEmpty else { throw AgtError.invalid(L("bus and to expected")) }
            var text = p?["text"]?.stringValue ?? ""
            let file = p?["file"]?.stringValue
            guard !text.isEmpty || file != nil else { throw AgtError.invalid(L("empty message")) }
            // `--info`: asks for no reply, wakes no one (`RoomInbox.infoMarker`, like `say.sh --info`).
            if p?["info"]?.boolValue == true, !RoomInbox.callsForNoReply(text) {
                text = text.isEmpty ? RoomInbox.infoMarker : "\(RoomInbox.infoMarker) \(text)"
            }
            let c = try svc.config(name)
            let thread = p?["thread"]?.stringValue
            // An unknown thread opened a new one without a word (2026-12-11: a reply meant for #0f266749 went to a new
            // thread, the peer never saw it there). A new thread is asked for with `new_thread`.
            if let thread, p?["new_thread"]?.boolValue != true,
               try d.db.read({ try Bool.fetchOne($0, sql: "SELECT 1 FROM bus_threads WHERE bus_id=? AND thread=?", arguments: [name, thread]) }) != true {
                let open = try awaitingFrom(d, bus: name, remote: to)
                throw AgtError.invalid(L(format: "unknown thread #%@: nothing was sent. Check the identifier (agco bus threads --all), or open a new thread on purpose with --new-thread.", thread)
                                       + (open.isEmpty ? "" : "\n" + open.joined(separator: "\n")))
            }
            // No thread named while the recipient waits for a reply in one: the message would open a new thread beside
            // it (2026-12-17: a reply meant for #300852b3 went to a new thread, then was sent again in the right one).
            // A new thread next to it is asked for with `new_thread`.
            if thread == nil, p?["new_thread"]?.boolValue != true {
                let open = try awaitingFrom(d, bus: name, remote: svc.teamChannel(c)?.member(to) ?? to)
                if !open.isEmpty {
                    throw AgtError.invalid(L("No thread named: nothing was sent. Reply in the recipient's thread with --thread, or open a new thread on purpose with --new-thread.")
                                           + "\n" + open.joined(separator: "\n"))
                }
            }
            var sid = try p?["session"]?.stringValue.map { try d.resolveSession($0) }
            // Session running `agco`: not indexed yet if it just started, hence the tolerated failure.
            if sid == nil, let current = p?["current_session"]?.stringValue {
                sid = try? d.resolveSession(current)
                // The writer becomes the thread's session: refused when another open session of this Mac follows it
                // (2026-11-30: a session asked to "check" read every thread of the bus and offered to act on all of them).
                if let thread, p?["take"]?.boolValue != true,
                   let other = try d.db.read({ try BusDelivery.followedElsewhere($0, bus: name, identity: c.identity, thread: thread,
                                                                                session: sid ?? current) }) {
                    throw AgtError.invalid(L(format: "thread #%@ is followed by session %@, not this one: reply from that session (agco bus go #%@), send on its behalf (--session %@), or take the thread over from here (--take).",
                                             thread, String(other.prefix(8)), thread, String(other.prefix(8))))
                }
            }
            if sid == nil, let thread {
                sid = try? resolveThreadSession(d, c, thread)
            }
            let session = try sid.flatMap { id in try sessionCwd(d, id).map { (id: id, cwd: $0) } }
            let (scope, note) = BusDelivery.sendScope(p?["scope"]?.stringValue, cwd: session?.cwd ?? p?["cwd"]?.stringValue, thread: thread)
            let r = try svc.send(bus: name, to: to, text: text, scope: scope, thread: thread, file: file, session: session)
            // A reply in the thread: the sessions a message of it had left waiting for the user no longer do.
            if let thread, !RoomInbox.callsForNoReply(text),
               let n = try? d.db.write({ try HookState.settleReplies($0, room: "\(name) #\(thread)", now: nowMs()) }), n > 0 {
                d.server.notifyChanged(["session_hooks"])
                Services.live?.refreshSoon()
            }
            // Threads where the recipient still waits for a reply, other than this one: a session that follows only its
            // own threads does not see them in `agco bus threads` (2026-12-11, #0f266749 followed by another session).
            let pending = (try? awaitingFrom(d, bus: name, remote: to, except: thread)) ?? []
            let output = ([note, r.output] + pending).compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
            var o: [String: JSONValue] = ["ok": true, "output": .string(output), "via": .string(r.via)]
            if let session { o["session"] = .string(session.id) }
            return .object(o)
        }
    }
}

/// One line per thread where `remote` waits for this Mac's reply (`bus_threads.awaiting`), with the session following it.
func awaitingFrom(_ d: Daemon, bus: String, remote: String, except: String? = nil) throws -> [String] {
    guard remote != "all" else { return [] }
    return try d.db.read { db in
        try Row.fetchAll(db, sql: """
            SELECT thread, claimed_by FROM bus_threads WHERE bus_id=? AND remote=? AND awaiting > 0 AND thread <> coalesce(?, '')
            ORDER BY updated_at DESC LIMIT 5
            """, arguments: [bus, remote, except]).map { r in
            let t: String = r["thread"]
            if let sid = r["claimed_by"] as String?, !sid.isEmpty {
                return L(format: "%@ is waiting for your reply on #%@ (followed by %@).", remote, t, String(sid.prefix(8)))
            }
            return L(format: "%@ is waiting for your reply on #%@.", remote, t)
        }
    }
}
