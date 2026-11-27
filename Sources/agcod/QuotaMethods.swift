import AgtCore
import AgtQuota
import Foundation
import GRDB

/// Méthodes `quota.*` du démon (spec §9).
extension Services {
    nonisolated(unsafe) static var quota: QuotaService!

    static func quotaProfiles(_ d: Daemon) -> [QuotaService.Profile] {
        (try? d.db.read { db in
            try Row.fetchAll(db, sql: "SELECT id, config_dir, label, account_uuid FROM profiles WHERE enabled=1 AND agent='claude-code' ORDER BY config_dir")
        })?.map { r in
            let dir: String = r["config_dir"]
            let label: String? = r["label"]
            return QuotaService.Profile(id: r["id"], configDir: dir, label: label ?? (dir as NSString).lastPathComponent.replacingOccurrences(of: ".", with: ""),
                                        accountUUID: r["account_uuid"])
        } ?? []
    }

    static func startQuota(_ d: Daemon) {
        let svc = QuotaService(db: d.db)
        quota = svc
        svc.profiles = { quotaProfiles(d) }
        svc.onChange = { d.server.notifyChanged($0) }
        svc.onAlert = { a in notifyQuota(d, a) }
        svc.onRecovery = { e in notifyRecovery(d, e) }
        _ = QuotaDirect.resolve(d.db)
        svc.directEnabled = { QuotaDirect.enabled(d.db) }
        if ProcessInfo.processInfo.environment["AGT_QUOTA_DISABLED"] == nil { svc.start() }
        registerQuotaMethods(d, svc)
        startLimits(d)
    }

    /// Titre de l'alerte, une phrase entière par fenêtre pour que la traduction place chaque morceau.
    static func alertTitle(_ label: String, left: Int, window w: String) -> String {
        switch w {
        case "five_hour": L(format: "%@ : plus que %lld %% sur 5 h", label, left)
        case "seven_day": L(format: "%@ : plus que %lld %% sur la semaine", label, left)
        default: L(format: "%@ : plus que %lld %% sur la semaine %@", label, left, w.replacingOccurrences(of: "seven_day:", with: ""))
        }
    }

    /// Alerte de quota (après la v1) : notification de l'app, ou `osascript` sans app ouverte.
    static func notifyQuota(_ d: Daemon, _ a: QuotaAlert) {
        let profiles = quotaProfiles(d)
        let label = profiles.first { $0.id == a.profileID }?.label ?? L(format: "profil %lld", a.profileID)
        let title = alertTitle(label, left: Int(max(0, 100 - a.utilization).rounded()), window: a.window)
        let under = Int(100 - a.threshold)
        var body = a.resetsAt.map { L(format: "Moins de %lld %% restants, réinitialisation %@.", under,
                                      QuotaText.format(Date(timeIntervalSince1970: Double($0) / 1000), "EEE HH:mm")) }
            ?? L(format: "Moins de %lld %% restants.", under)
        let labels = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0.label) })
        let accounts = Dictionary(uniqueKeysWithValues: profiles.compactMap { p in p.accountUUID.map { (p.id, $0) } })
        if let cur = try? d.db.read({ try QuotaQueries.current($0) }), let advice = QuotaQueries.advice(cur, labels: labels, accounts: accounts)[a.profileID] {
            body += " " + advice
        }
        AgtLog.shared.info("alerte de quota : \(title)")
        postQuotaNotification(d, title: title, body: body, profile: a.profileID)
    }

    /// Notification de quota : par l'app si elle écoute, sinon `osascript`.
    static func postQuotaNotification(_ d: Daemon, title: String, body: String, profile: Int64) {
        if d.server.hasSubscribers {
            d.server.broadcast(AgtEvent(event: "notify", data: ["title": .string(title), "body": .string(body), "action": "quota",
                                                              "profile": .int(profile)]))
        } else {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", "on run argv", "-e", "display notification (item 2 of argv) with title (item 1 of argv)", "-e", "end run", "--", title, body]
            try? p.run()
        }
    }

    /// Titre de la notification de retour, une phrase entière par fenêtre.
    static func recoveryTitle(_ label: String, window w: String) -> String {
        switch w {
        case "five_hour": L(format: "Le compte %@ est de nouveau disponible (fenêtre 5 h)", label)
        case "seven_day": L(format: "Le compte %@ est de nouveau disponible (fenêtre semaine)", label)
        default: L(format: "Le compte %@ est de nouveau disponible (fenêtre semaine %@)", label, w.replacingOccurrences(of: "seven_day:", with: ""))
        }
    }

    /// Compte de nouveau disponible. Rien n'est basculé : la notification dit seulement que
    /// le compte peut reprendre ; déplacer des sessions reste un geste de l'utilisateur.
    static func notifyRecovery(_ d: Daemon, _ e: QuotaRecovery.Event) {
        let label = quotaProfiles(d).first { $0.id == e.profileID }?.label ?? L(format: "profil %lld", e.profileID)
        let title = recoveryTitle(label, window: e.window)
        let body = L(format: "Limite réinitialisée à %@.", QuotaText.format(Date(timeIntervalSince1970: Double(e.resetsAt) / 1000), "EEE HH:mm"))
        AgtLog.shared.info("quota de retour : \(title)")
        postQuotaNotification(d, title: title, body: body, profile: e.profileID)
    }

    static func quotaStatus(_ d: Daemon, _ svc: QuotaService) throws -> JSONValue {
        let profiles = quotaProfiles(d)
        let labels = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0.label) })
        let current = try d.db.read { try QuotaQueries.current($0) }
        // Deux semaines de relevés (quelques dizaines de milliers de lignes au plus) : rythme mesuré et remises à zéro anticipées.
        let history = (try? d.db.read { try QuotaQueries.history($0, days: QuotaRhythm.days) }) ?? [:]
        let now = Date()
        let accounts = Dictionary(uniqueKeysWithValues: profiles.compactMap { p in p.accountUUID.map { (p.id, $0) } })
        let advice = QuotaQueries.advice(current, labels: labels, accounts: accounts)
        let emails = Dictionary((try? d.db.read { try Row.fetchAll($0, sql: "SELECT id, account_email FROM profiles") })?.compactMap { r -> (Int64, String)? in
            let e: String? = r["account_email"]; return e.map { (r["id"], $0) } } ?? [], uniquingKeysWith: { a, _ in a })
        return .array(profiles.map { p in
            let st = svc.state(p.id)
            var o: [String: JSONValue] = ["profile_id": .int(p.id), "label": .string(p.label), "config_dir": .string(p.configDir),
                                          "statusline_installed": .bool(StatuslineHook.installed(d.paths.supportDir, configDir: p.configDir))]
            // Offre lue dans le fichier de compte de Claude Code (quelques centaines de Ko, relu à chaque appel).
            if let plan = ClaudePlan.detect(configDir: p.configDir) {
                o["plan"] = .string(plan.name)
                o["price_per_month"] = .double(plan.pricePerMonth)
            }
            if let e = st.error { o["error"] = .string(e) }
            o["direct"] = .bool(QuotaDirect.enabled(d.db))
            // Compte du profil, et les autres profils qui portent le même : mêmes quotas, aucune bascule possible entre eux.
            if let a = p.accountUUID {
                o["account_uuid"] = .string(a)
                if let e = emails[p.id] { o["account_email"] = .string(e) }
                let twins = profiles.filter { $0.id != p.id && $0.accountUUID == a }.map { JSONValue.string($0.label) }
                if !twins.isEmpty { o["same_account_as"] = .array(twins) }
            }
            if let f = st.sharedFrom { o["shared_from"] = .string(f) }
            if st.backoffUntil > nowMs() { o["backoff_until"] = .int(st.backoffUntil) }
            if let c = current.first(where: { $0.profileID == p.id }) {
                o["source"] = .string(c.source)
                o["read_at"] = .int(c.readAt)
                o["windows"] = .array(c.windows.map { w in
                    var x: [String: JSONValue] = ["window": .string(w.window), "utilization": .double(w.utilization)]
                    if let r = w.resetsAt { x["resets_at"] = .int(r) }
                    // Fenêtre gardée d'un relevé plus ancien que le dernier (`QuotaFusion`) : son heure à elle.
                    let readAt = c.windowReadAt[w.window] ?? c.readAt
                    if readAt != c.readAt { x["read_at"] = .int(readAt) }
                    let a = QuotaQueries.adaptation(w, readAt: readAt, history: history[p.id]?[w.window] ?? [], now: now)
                    if let s = a.cycleStart { x["cycle_start"] = .int(Int64(s.timeIntervalSince1970 * 1000)) }
                    if let r = a.rhythm { x["rhythm"] = .array(r.perHour.map { .double(($0 * 1000).rounded() / 1000) }) }
                    return .object(x)
                })
            }
            if let a = advice[p.id] { o["advice"] = .string(a) }
            return .object(o)
        })
    }

    static func registerQuotaMethods(_ d: Daemon, _ svc: QuotaService) {
        let s = d.server
        s.register("quota.status") { _ in try quotaStatus(d, svc) }
        s.register("quota.refresh") { p in
            let pid = p?["profile"]?.intValue
            svc.refresh(profile: pid, force: true)
            return try quotaStatus(d, svc)
        }
        s.register("quota.direct") { p in
            if let on = p?["enabled"]?.boolValue {
                QuotaDirect.set(d.db, on)
                AgtLog.shared.info("relevé direct des quotas : \(on ? "activé" : "coupé")")
                if on { svc.refresh(force: true) }
                d.server.notifyChanged(["settings", "quota_readings"])
            }
            return ["enabled": .bool(QuotaDirect.enabled(d.db))]
        }
        s.register("quota.statusline") { p in
            guard let dir = p?["config_dir"]?.stringValue, let payload = p?["payload"]?.stringValue else {
                throw AgtError.invalid("config_dir et payload attendus")
            }
            return ["stored": .bool(try svc.ingestStatusline(configDir: dir, payload: Data(payload.utf8)))]
        }
        s.register("quota.statusline.install") { p in
            guard let pid = p?["profile"]?.intValue, let on = p?["enabled"]?.boolValue else { throw AgtError.invalid("profile et enabled attendus") }
            guard let prof = quotaProfiles(d).first(where: { $0.id == pid }) else { throw AgtError.notFound("profil \(pid) inconnu") }
            let helpers = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
            let agco = helpers.appendingPathComponent("agco").path
            var o: [String: JSONValue] = ["profile": .string(prof.label)]
            if on {
                let prev = try StatuslineHook.install(d.paths.supportDir, configDir: prof.configDir, agtPath: agco)
                o["chained"] = prev.map { .string($0) } ?? .null
                o["script"] = .string(StatuslineHook.scriptURL(d.paths.supportDir, configDir: prof.configDir).path)
            } else {
                try StatuslineHook.uninstall(d.paths.supportDir, configDir: prof.configDir)
            }
            o["installed"] = .bool(StatuslineHook.installed(d.paths.supportDir, configDir: prof.configDir))
            return .object(o)
        }
    }
}
