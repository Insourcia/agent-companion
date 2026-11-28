import AgtBus
import AgtCore
import Foundation
import GRDB

/// Méthodes `bus.*` du démon (spec §8) et notifications des messages adressés à ce poste.
extension Services {
    nonisolated(unsafe) static var bus: BusService!

    /// Équipes de l'espace dont le bus est coupé (réglage `bus.espace.off`).
    static let espaceOffKey = "bus.espace.off"

    static func startBus(_ d: Daemon) {
        let helpers = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        let svc = BusService(db: d.db, supportDir: d.paths.supportDir, helpersDir: helpers)
        bus = svc
        svc.enabledBuses = { Set(d.setting("bus.enabled", as: [String].self) ?? []) }
        svc.localEnabled = { d.setting("bus.local.enabled", as: Bool.self) ?? false }
        svc.localPort = { d.setting("bus.local.port", as: Int.self) ?? 4250 }
        let hub = EspaceBuses(d)
        espaceBuses = hub
        svc.espaceConfigs = { hub.configs() }
        svc.espaceChannel = { hub.channel(for: $0) }
        svc.espaceOff = { Set(d.setting(espaceOffKey, as: [String].self) ?? []) }
        svc.onChange = { d.server.notifyChanged($0) }
        svc.onIncoming = { c, thread, env, ts, ref in
            // Message de salle entre collègues : traité à part, sans notification ordinaire ni réponse automatique.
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
        registerEspaceMethods(d, natsPath: svc.natsPath)
        registerKitMethods(d, natsPath: svc.natsPath)
        registerEnvoiMethods(d, svc)
        registerRoomRemoteMethods(d, svc)
        hub.afterRefresh = { checkKitUpdates(d, natsPath: svc.natsPath) }
        hub.start()
        let arrivals = EspaceArrivals(d)
        espaceArrivals = arrivals
        arrivals.start()
    }

    /// Message direct de l'espace d'équipe, remis à la session ouverte qui tient son fil : celle qui l'a réservé, ou
    /// celle de ce Mac qui y a écrit (étiquette de session de l'expéditeur). Le hook UserPromptSubmit le lui donne au
    /// tour suivant (`RoomInbox`, source « bus »). Pas de session sûre (fil nouveau, session fermée) : rien n'est
    /// deviné ici, le premier tour d'une session du bon périmètre le réservera (`BusDelivery.claim`, hook
    /// UserPromptSubmit). Une session en réponse automatique n'en reçoit pas : elle répondrait deux
    /// fois. L'ancien bus a ses propres scripts de remise : seul l'espace passe par ici.
    static func deliverToSession(_ d: Daemon, _ c: BusConfig, _ thread: String, _ env: BusEnvelope, sentAt: Int64, ref: String) {
        guard c.espace != nil, env.recipient == c.identity else { return }
        let posted = try? d.db.write { db -> Bool in
            guard let sid = try BusDelivery.session(db, bus: c.name, identity: c.identity, thread: thread),
                  try BusAutoReply.mode(db, session: sid) == .off,
                  try Bool.fetchOne(db, sql: "SELECT 1 FROM room_inbox WHERE session_id=? AND ref=?", arguments: [sid, ref]) != true
            else { return false }
            _ = try RoomInbox.post(db, room: "\(c.name) #\(thread)", session: sid, author: env.senderName, text: env.text,
                                   now: sentAt, source: "bus", ref: ref)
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

    /// Session à ouvrir pour un fil, choisie comme `agco bus where` (`BusWhere`) : la première ouverte parmi les traces
    /// sûres (réservation, réception, réponse), sinon la première d'entre elles, sinon une session du dépôt du
    /// correspondant, ouverte de préférence.
    static func resolveThreadSession(_ d: Daemon, _ c: BusConfig, _ thread: String) throws -> String {
        try d.db.read { db in
            let cands = try BusWhere.candidates(db, bus: c.name, identity: c.identity, thread: thread)
            let proven = cands.filter(\.proven)
            if let s = proven.first(where: \.live) ?? proven.first { return s.session }
            if let s = cands.first(where: \.live) ?? cands.first { return s.session }
            throw AgtError.notFound("aucune session rattachée au fil #\(thread) : aucune réservation, aucune réception, aucune réponse, "
                + "aucun projet du dépôt du correspondant (agco bus where \(thread) pour le brief)")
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
            let espace = svc.espaceConfigs()
            return [
                "buses": .array(st.map { b in
                    var o: [String: JSONValue] = ["bus": .string(b.bus), "local": .bool(b.local), "enabled": .bool(b.enabled),
                                                  "status": .string(b.status), "url": .string(b.url), "identity": .string(b.identity)]
                    if let det = b.detail { o["detail"] = .string(det) }
                    if let c = team.first(where: { $0.name == b.bus }) ?? (b.local ? svc.localConfig() : nil) {
                        o["scripts"] = .bool(svc.script("agent-bus-say.sh", for: c) != nil)
                        o["label"] = .string(c.label)
                    }
                    if let c = espace.first(where: { $0.name == b.bus }), let e = c.espace {
                        o["label"] = .string(c.label)
                        o["espace"] = ["serveur": .string(e.server), "equipe": .string(e.team), "nom": .string(e.teamName)]
                    }
                    return .object(o)
                }),
                "team_home": .string(svc.teamHome.path),
                "team_found": .bool(!team.isEmpty),
                "local_enabled": .bool(d.setting("bus.local.enabled", as: Bool.self) ?? false),
                "nats": .string(svc.natsPath), "nats_server": .string(svc.natsServerPath),
            ]
        }
        s.register("bus.enable") { p in
            guard let name = p?["bus"]?.stringValue, let on = p?["enabled"]?.boolValue else { throw AgtError.invalid("bus et enabled attendus") }
            if name == "local" {
                try setSetting(d, "bus.local.enabled", .bool(on))
                if let port = p?["port"]?.intValue { try setSetting(d, "bus.local.port", .int(port)) }
            } else if svc.espaceConfigs().contains(where: { $0.name == name }) {
                var off = Set(d.setting(espaceOffKey, as: [String].self) ?? [])
                if on { off.remove(name) } else { off.insert(name) }
                try setSetting(d, espaceOffKey, .array(off.sorted().map { .string($0) }))
            } else {
                guard svc.teamConfigs().contains(where: { $0.name == name }) else { throw AgtError.notFound("bus \(name) absent de \(svc.teamHome.path)/buses") }
                var set = Set(d.setting("bus.enabled", as: [String].self) ?? [])
                if on { set.insert(name) } else { set.remove(name) }
                try setSetting(d, "bus.enabled", .array(set.sorted().map { .string($0) }))
            }
            svc.refresh()
            return ["ok": true, "bus": .string(name), "enabled": .bool(on)]
        }
        s.register("bus.read") { p in
            guard let name = p?["bus"]?.stringValue else { throw AgtError.invalid("bus attendu") }
            let c = try svc.config(name)
            try d.db.write { try BusStore.markRead($0, bus: c, thread: p?["thread"]?.stringValue) }
            d.server.notifyChanged(["bus_threads"])
            return ["ok": true]
        }
        s.register("bus.detach") { p in
            guard let name = p?["bus"]?.stringValue, let stream = p?["stream"]?.stringValue, let seq = p?["seq"]?.intValue
            else { throw AgtError.invalid("bus, stream et seq attendus") }
            let c = try svc.config(name)
            let to = try d.db.write { try BusStore.detach($0, bus: c, stream: stream, seq: Int64(seq)) }
            d.server.notifyChanged(["bus_messages", "bus_threads"])
            return ["thread": .string(to)]
        }
        s.register("bus.resolve") { p in
            guard let name = p?["bus"]?.stringValue, let thread = p?["thread"]?.stringValue else { throw AgtError.invalid("bus et thread attendus") }
            return ["session": .string(try resolveThreadSession(d, try svc.config(name), thread))]
        }
        s.register("bus.go") { p in
            guard let name = p?["bus"]?.stringValue, let thread = p?["thread"]?.stringValue else { throw AgtError.invalid("bus et thread attendus") }
            let c = try svc.config(name)
            let id = try resolveThreadSession(d, c, thread)
            let r = try lifecycle.open(id, ask: p?["ask"]?.boolValue ?? false, localOK: p?["local_ok"]?.boolValue ?? false)
            try d.db.write { try BusStore.markRead($0, bus: c, thread: thread) }
            d.server.notifyChanged(["bus_threads"])
            var o = outcome(r.outcome)
            o["session"] = .string(id); o["action"] = .string(r.action)
            if let cmd = r.command { o["command"] = .string(cmd) }
            return .object(o)
        }
        /// Brouillon de réponse à un fil, rédigé par la session rattachée au fil (« Demander à cette session… »).
        /// Rien n'est envoyé : le brouillon, masqué comme un diagnostic, revient à l'app.
        s.register("bus.draft") { p in
            guard let name = p?["bus"]?.stringValue, let thread = p?["thread"]?.stringValue else { throw AgtError.invalid("bus et thread attendus") }
            let c = try svc.config(name)
            let id = try p?["session"]?.stringValue.map { try d.resolveSession($0) } ?? resolveThreadSession(d, c, thread)
            let rows = try d.db.read { db in
                try Row.fetchAll(db, sql: "SELECT sender, text FROM bus_messages WHERE bus_id=? AND thread=? ORDER BY ts, seq",
                                 arguments: [name, thread])
            }
            let msgs = rows.map { (sender: ($0["sender"] as String?) ?? "?", text: ($0["text"] as String?) ?? "") }
            guard let last = msgs.last(where: { BusEnvelope.parse("2000-01-01 \($0.sender)>x: .")?.senderName != c.identity }) else {
                throw AgtError.invalid("aucun message reçu dans ce fil")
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
            guard let name = p?["bus"]?.stringValue, let to = p?["to"]?.stringValue, !to.isEmpty else { throw AgtError.invalid("bus et to attendus") }
            var text = p?["text"]?.stringValue ?? ""
            let file = p?["file"]?.stringValue
            guard !text.isEmpty || file != nil else { throw AgtError.invalid("message vide") }
            // `--info` : n'appelle aucune réponse, ne réveille personne (`RoomInbox.infoMarker`, comme `say.sh --info`).
            if p?["info"]?.boolValue == true, !text.hasPrefix(RoomInbox.infoMarker) {
                text = text.isEmpty ? RoomInbox.infoMarker : "\(RoomInbox.infoMarker) \(text)"
            }
            let c = try svc.config(name)
            let thread = p?["thread"]?.stringValue
            var sid = try p?["session"]?.stringValue.map { try d.resolveSession($0) }
            // Session où tourne `agco` : pas encore indexée si elle vient de démarrer, d'où l'échec toléré.
            if sid == nil, let current = p?["current_session"]?.stringValue { sid = try? d.resolveSession(current) }
            if sid == nil, let thread {
                sid = try? resolveThreadSession(d, c, thread)
            }
            let session = try sid.flatMap { id in try sessionCwd(d, id).map { (id: id, cwd: $0) } }
            let (scope, note) = BusDelivery.sendScope(p?["scope"]?.stringValue, cwd: session?.cwd ?? p?["cwd"]?.stringValue, thread: thread)
            let r = try svc.send(bus: name, to: to, text: text, scope: scope, thread: thread, file: file, session: session)
            let output = [note, r.output].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
            var o: [String: JSONValue] = ["ok": true, "output": .string(output), "via": .string(r.via)]
            if let session { o["session"] = .string(session.id) }
            return .object(o)
        }
    }
}
