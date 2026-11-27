import AgtCore
import AgtLifecycle
import AgtQuota
import Foundation
import GRDB

/// Session bloquée par une limite : état pour la fiche, déplacement vers un compte qui a de
/// la marge, réveil programmé à la réinitialisation. Tout part d'un clic ; un nouveau tour annule le réveil.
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

    /// Dernier message de limite du fil principal, relu dans le transcript (l'index ne garde pas `resetsAt`).
    /// Les trois derniers messages `<synthetic>` suffisent : une erreur d'API peut suivre la limite.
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

    /// Une ligne du fichier à partir de `offset`, 256 Ko au plus.
    static func readLine(_ path: String, at offset: Int64) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        guard (try? h.seek(toOffset: UInt64(max(0, offset)))) != nil, let data = try? h.read(upToCount: 256 * 1024) else { return nil }
        let line = data.firstIndex(of: 0x0A).map { data[..<$0] } ?? data[...]
        return String(decoding: line, as: UTF8.self)
    }

    /// Dernier prompt de l'utilisateur dans le fil principal (ms) : ni contexte injecté, ni résultat d'outil.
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

    /// État de la fiche : blocage, profil cible du déplacement, réveil programmé.
    static func limitState(_ d: Daemon, session id: String) throws -> JSONValue {
        let t = try lifecycle.target(id)
        let now = nowMs()
        let current = try d.db.read { try QuotaQueries.current($0, now: now) }
        let mine = current.first { $0.profileID == t.profileID }
        var o: [String: JSONValue] = ["session": .string(id), "profile": .string(t.profileLabel)]
        if let w = wakePlans(d).first(where: { $0.session == id }) { o["wake_at"] = .int(w.at) }
        // Le compte épuisé ne bloque que les sessions qui tournent ou dorment : une session arrêtée depuis des jours
        // n'attend rien, et lui proposer un réveil la rouvrirait sans raison.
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

    /// Déplacement d'une session bloquée : endormie si elle tourne (une session bloquée est au repos), copiée vers
    /// le profil cible, puis reprise dans un nouvel onglet sur ce profil. Le réveil programmé est annulé.
    static func relocate(_ d: Daemon, session id: String, to ref: String, localOK: Bool) throws -> JSONValue {
        _ = live.refreshNow()
        if live.live(sessionID: id) != nil {
            let r = lifecycle.sleep([id], note: L("déplacée vers un compte qui a de la marge"))
            if let why = r.skipped.first(where: { $0.0 == id })?.1 { throw AgtError.refused(L(format: "session non endormie : %@", why)) }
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

    /// Réveil à la réinitialisation. Une session qui tourne est endormie d'abord (elle n'a rien à faire d'ici là
    /// et libère sa mémoire) ; si elle ne peut pas l'être (occupée), le réveil prévient seulement à l'heure.
    static func scheduleWake(_ d: Daemon, session id: String, resetsAt: Int64) -> JSONValue {
        let now = nowMs()
        let plan = LimitWake.Plan(session: id, at: max(resetsAt, now) + LimitWake.delayMs, createdAt: now)
        // Lu puis réécrit sur la file des réveils, comme la passe des 30 s : aucun des deux n'écrase l'autre.
        limitQueue.sync { saveWakePlans(d, wakePlans(d).filter { $0.session != id } + [plan]) }
        _ = live.refreshNow()
        var slept = false
        if live.live(sessionID: id) != nil {
            slept = lifecycle.sleep([id], note: L(format: "réveil prévu à %@ (limite atteinte)", hhmm(plan.at))).slept.contains(id)
        }
        AgtLog.shared.info("réveil de \(id.prefix(8)) prévu à \(hhmm(plan.at))\(slept ? ", endormie d'ici là" : "")")
        return ["session": .string(id), "wake_at": .int(plan.at), "slept": .bool(slept)]
    }

    /// Hors de la file des réveils seulement (elle la prend).
    static func cancelWake(_ d: Daemon, session id: String) {
        limitQueue.sync {
            let plans = wakePlans(d)
            if plans.contains(where: { $0.session == id }) { saveWakePlans(d, plans.filter { $0.session != id }) }
        }
    }

    static func hhmm(_ ms: Int64) -> String { QuotaText.format(Date(timeIntervalSince1970: Double(ms) / 1000), "HH:mm") }

    /// Toutes les 30 s, sur la file des réveils : réveils dus, annulés par un tour de l'utilisateur, ou oubliés car trop vieux.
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
            // Déjà rouverte, ou jamais endormie : rien à rouvrir, on prévient seulement.
            lifecycle.onNotify(L(format: "%@ peut reprendre", title), L("La limite est réinitialisée."), nil)
            return
        }
        do {
            _ = try lifecycle.wake(p.session, ask: false, localOK: false)
            AgtLog.shared.info("réveil programmé de \(p.session.prefix(8)) : rouverte")
            lifecycle.onNotify(L(format: "%@ réveillée", title), L("La limite est réinitialisée : la session a repris dans un nouvel onglet."), nil)
        } catch {
            AgtLog.shared.info("réveil programmé de \(p.session.prefix(8)) impossible : \(error)")
            lifecycle.onNotify(L(format: "%@ peut reprendre", title),
                               L(format: "La limite est réinitialisée, mais la session n'a pas pu être rouverte : %@", "\(error)"), p.session)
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
                throw AgtError.refused(L("la session n'est pas bloquée par une limite"))
            }
            return scheduleWake(d, session: id, resetsAt: r)
        }
        s.register("sessions.relocate") { p in
            let id = try d.resolveSession(try ids(p)[0])
            guard let to = p?["to"]?.stringValue else { throw AgtError.invalid("profil cible attendu (to)") }
            return try relocate(d, session: id, to: to, localOK: p?["local_ok"]?.boolValue ?? false)
        }
    }
}
