import AgtCore
import AgtLive
import AgtTools
import Foundation
import GRDB

/// Hooks de Claude Code (`agco hook <événement>`, `AgentHooks`) côté démon : l'événement est enregistré tout de
/// suite (le hook attend au plus 300 ms), puis la notification et le relevé des sessions vivantes partent sur une
/// file à part. Messages de salle remis par UserPromptSubmit (`RoomInbox`). Installation du bloc `hooks` dans un
/// profil, sur demande seulement (`HookInstaller`).
extension Services {
    static let hookQueue = DispatchQueue(label: "agcod.hooks", qos: .userInitiated)

    /// PID du processus `claude` qui a lancé le hook : la session vivante qui porte cet identifiant, sinon le
    /// premier ancêtre du hook (`ppid`, en remontant) qui est une session vivante ou un processus `claude`.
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
            guard let p, let e = try? p.decode(HookEvent.self), !e.sessionID.isEmpty else { throw AgtError.invalid("événement de hook illisible") }
            let now = nowMs()
            let pid = hookPID(sessionID: e.sessionID, ppid: p["ppid"]?.intValue)
            var outcome = HookState.Outcome.none
            var state = HookState(sessionID: e.sessionID)
            try d.db.write { db in
                var st = try HookState.fetchOne(db, key: e.sessionID) ?? HookState(sessionID: e.sessionID)
                if let dir = p["config_dir"]?.stringValue, !dir.isEmpty { st.configDir = normalizeCwd(dir) }
                if let pid { st.pid = pid }
                // `/clear` ou une compaction : le même processus porte un nouvel identifiant. L'ancien n'attend
                // plus rien, et ses messages de salle passent au nouveau.
                if e.event == "SessionStart", let pid {
                    let olds = try String.fetchAll(db, sql: "SELECT session_id FROM session_hooks WHERE pid=? AND session_id<>?",
                                                   arguments: [pid, e.sessionID])
                    for old in olds {
                        if e.source == "clear" || e.source == "compact" {
                            try db.execute(sql: "UPDATE room_inbox SET session_id=? WHERE session_id=? AND delivered_at IS NULL",
                                           arguments: [e.sessionID, old])
                            if st.focusedAt == nil {
                                st.focusedAt = try Int64.fetchOne(db, sql: "SELECT focused_at FROM session_hooks WHERE session_id=?", arguments: [old])
                            }
                        }
                        try db.execute(sql: "UPDATE session_hooks SET pid=NULL, waiting_for=NULL, waiting_at=NULL, updated_at=? WHERE session_id=?",
                                       arguments: [now, old])
                    }
                }
                outcome = st.apply(e, now: now)
                try st.save(db)
                state = st
            }
            var out: [String: JSONValue] = ["ok": true]
            if e.event == "UserPromptSubmit" { claimEspaceMessages(d, session: e.sessionID, cwd: e.cwd) }
            if e.event == "UserPromptSubmit",
               let ctx = try d.db.read({ try RoomInbox.context(RoomInbox.pending($0, session: e.sessionID)) }) {
                // Marqués remis seulement à l'accusé de réception (`rooms.inbox.ack`) : un hook qui n'a pas pu
                // écrire sa sortie les remettra au tour suivant plutôt que de les perdre.
                out["output"] = .string(RoomInbox.hookOutput(context: ctx.text))
                out["ids"] = .array(ctx.ids.map { .int($0) })
            }
            hookQueue.async { afterHook(d, e, outcome, state) }
            return .object(out)
        }
        // Installation : aperçu (chemin d'`agco` : celui des déclarations relayées, `agcoPath`), puis écriture après confirmation (Réglages, `agco hook install`).
        func trackedDir(_ p: JSONValue?) throws -> String {
            guard let dir = p?["config_dir"]?.stringValue, toolProfiles(d).contains(where: { $0.configDir == dir }) else {
                throw AgtError.invalid("config_dir d'un profil suivi attendu")
            }
            return dir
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

    /// Premiers messages de l'espace d'équipe adressés à ce Mac, et diffusions : la session qui commence un tour les
    /// réserve si son dépôt est du bon périmètre (`BusDelivery.claim`), avant la lecture de sa file. Le répertoire
    /// est celui du hook, à défaut celui que le démon connaît à la session.
    static func claimEspaceMessages(_ d: Daemon, session sid: String, cwd given: String?) {
        guard let svc = Services.bus else { return }
        let configs = svc.activeConfigs().filter { $0.espace != nil }
        guard !configs.isEmpty else { return }
        let cwd = given.flatMap { $0.isEmpty ? nil : $0 } ?? (try? sessionCwd(d, sid)) ?? nil
        let scopes = BusDelivery.scopes(from: cwd)
        do {
            let n = try d.db.write { db in
                try configs.reduce(0) { sum, c in
                    sum + (try BusDelivery.claim(db, bus: c.name, identity: c.identity, session: sid, scopes: scopes, cwd: cwd))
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

    /// Suite d'un événement, hors du délai du hook : relevé des sessions vivantes, notification.
    static func afterHook(_ d: Daemon, _ e: HookEvent, _ outcome: HookState.Outcome, _ state: HookState) {
        d.server.notifyChanged(["session_hooks"])
        switch outcome {
        case .waiting, .cleared, .started, .failed, .turnEnded: Services.live?.refreshSoon()
        default: break
        }
        notifyHook(d, e, outcome, state)
    }
}
