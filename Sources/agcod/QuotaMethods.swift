import AgtCore
import AgtQuota
import Foundation
import GRDB

/// Daemon `quota.*` methods (spec §9).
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
        startWindowOpener(d, svc)
    }

    /// Alert title: read in a banner that stays a few seconds, so the figure and the window only.
    static func alertTitle(_ label: String, left: Int, window w: String) -> String {
        switch w {
        case "five_hour": L(format: "%@: %lld%% left (5 h)", label, left)
        case "seven_day": L(format: "%@: %lld%% left this week", label, left)
        default: L(format: "%@: %lld%% left of weekly %@", label, left, w.replacingOccurrences(of: "seven_day:", with: ""))
        }
    }

    /// Quota alert (after v1): app notification, or `osascript` with no app open.
    static func notifyQuota(_ d: Daemon, _ a: QuotaAlert) {
        let profiles = quotaProfiles(d)
        let label = profiles.first { $0.id == a.profileID }?.label ?? L(format: "profile %lld", a.profileID)
        let title = alertTitle(label, left: Int(max(0, 100 - a.utilization).rounded()), window: a.window)
        // Body: the action first, then the reset; the figures are already in the title.
        let accounts = Dictionary(uniqueKeysWithValues: profiles.compactMap { p in p.accountUUID.map { (p.id, $0) } })
        let target = (try? d.db.read { try QuotaQueries.current($0) })
            .flatMap { QuotaQueries.switchTarget($0, from: a.profileID, accounts: accounts) }
            .flatMap { t in profiles.first { $0.id == t.profileID }?.label }
        var parts = [target.map { L(format: "Move sessions to %@.", $0) } ?? L("No other account has room.")]
        if let r = a.resetsAt { parts.append(L(format: "Resets %@.", QuotaText.format(Date(timeIntervalSince1970: Double(r) / 1000), "EEE HH:mm"))) }
        let body = parts.joined(separator: " ")
        AgtLog.shared.info("alerte de quota : \(title)")
        postQuotaNotification(d, title: title, body: body, profile: a.profileID)
    }

    /// Free limit reset about to expire unused: a click opens the usage page, where it is used.
    static func remindLimitResets(_ d: Daemon) {
        guard let due = try? d.db.write({ try LimitResetReminder.takeDue($0, now: nowMs()) }), !due.isEmpty else { return }
        let labels = Dictionary(quotaProfiles(d).map { ($0.id, $0.label) }, uniquingKeysWith: { a, _ in a })
        for r in due {
            guard let label = labels[r.profile] else { continue }
            AgtLog.shared.info("limit reset reminder: \(label)")
            postQuotaNotification(d, title: L(format: "%@: free limit reset not used yet", label),
                                  body: L(format: "Expires %@. Use it in Claude, Settings › Usage.",
                                          QuotaText.format(Date(timeIntervalSince1970: Double(r.expiresAt) / 1000), "EEE HH:mm")),
                                  profile: r.profile, url: LimitResetReminder.usageURL)
        }
        d.server.notifyChanged(["quota_readings"])
    }

    /// Quota notification: through the app if it is listening, otherwise `osascript`.
    static func postQuotaNotification(_ d: Daemon, title: String, body: String, profile: Int64, url: String? = nil) {
        mirrorToPhone(.quota, title: title, body: body)
        if d.server.hasSubscribers {
            var data: [String: JSONValue] = ["title": .string(title), "body": .string(body), "action": "quota", "profile": .int(profile)]
            if let url { data["url"] = .string(url) }
            d.server.broadcast(AgtEvent(event: "notify", data: .object(data)))
        } else {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", "on run argv", "-e", "display notification (item 2 of argv) with title (item 1 of argv)", "-e", "end run", "--", title, body]
            try? p.run()
        }
    }

    /// Title of the back-in-service notification, one full sentence per window.
    static func recoveryTitle(_ label: String, window w: String) -> String {
        switch w {
        case "five_hour": L(format: "Account %@ is available again (5-hour window)", label)
        case "seven_day": L(format: "Account %@ is available again (weekly window)", label)
        default: L(format: "Account %@ is available again (weekly %@ window)", label, w.replacingOccurrences(of: "seven_day:", with: ""))
        }
    }

    /// Account available again. Nothing is switched: the notification only says that the
    /// account can resume; moving sessions remains a user action.
    static func notifyRecovery(_ d: Daemon, _ e: QuotaRecovery.Event) {
        let label = quotaProfiles(d).first { $0.id == e.profileID }?.label ?? L(format: "profile %lld", e.profileID)
        let title = recoveryTitle(label, window: e.window)
        let body = L(format: "Limit reset at %@.", QuotaText.format(Date(timeIntervalSince1970: Double(e.resetsAt) / 1000), "EEE HH:mm"))
        AgtLog.shared.info("quota de retour : \(title)")
        postQuotaNotification(d, title: title, body: body, profile: e.profileID)
    }

    static func quotaStatus(_ d: Daemon, _ svc: QuotaService) throws -> JSONValue {
        let profiles = quotaProfiles(d)
        let labels = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0.label) })
        let current = try d.db.read { try QuotaQueries.current($0) }
        // Two weeks of readings (a few tens of thousands of lines at most): measured pace and early resets.
        let history = (try? d.db.read { try QuotaQueries.history($0, days: QuotaRhythm.days) }) ?? [:]
        let outcomes = QuotaOutcomeCache.shared.get { try d.db.read { try QuotaQueries.outcomes($0) } }
        let now = Date()
        let resets = (try? d.db.read { try LimitResetReminder.read($0) }) ?? [:]
        let openers = (try? d.db.read { try WindowOpener.read($0) }) ?? [:]
        let loans = AccountLoanSecrets()
        let accounts = Dictionary(uniqueKeysWithValues: profiles.compactMap { p in p.accountUUID.map { (p.id, $0) } })
        // Like the choice of a profile at launch: an old reading neither calls for a move nor makes a target.
        let recent = current.filter { now.timeIntervalSince(Date(ms: $0.readAt)) <= QuotaForecast.oldAfter }
        let advice = QuotaQueries.advice(recent, labels: labels, accounts: accounts)
        let emails = Dictionary((try? d.db.read { try Row.fetchAll($0, sql: "SELECT id, account_email FROM profiles") })?.compactMap { r -> (Int64, String)? in
            let e: String? = r["account_email"]; return e.map { (r["id"], $0) } } ?? [], uniquingKeysWith: { a, _ in a })
        return .array(profiles.map { p in
            let st = svc.state(p.id)
            var o: [String: JSONValue] = ["profile_id": .int(p.id), "label": .string(p.label), "config_dir": .string(p.configDir),
                                          "statusline_installed": .bool(StatuslineHook.installed(d.paths.supportDir, configDir: p.configDir))]
            // Plan read from Claude Code's account file (a few hundred KB, reread on each call).
            if let plan = ClaudePlan.detect(configDir: p.configDir) {
                o["plan"] = .string(plan.name)
                o["price_per_month"] = .double(plan.pricePerMonth)
            }
            if let r = resets[p.id], r.expiresAt > nowMs() { o["limit_reset_expires_at"] = .int(r.expiresAt) }
            if let e = st.error { o["error"] = .string(e) }
            o["direct"] = .bool(QuotaDirect.enabled(d.db))
            // The profile's account, and the other profiles carrying the same one: same quotas, no switching between them.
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
                if !loans.isLoanProfile(configDir: p.configDir) {
                    o["open_window"] = openWindowStatus(openers[WindowOpener.accountKey(profile: p.id, account: p.accountUUID)], windows: c.windows)
                }
                o["windows"] = .array(c.windows.map { w in
                    var x: [String: JSONValue] = ["window": .string(w.window), "utilization": .double(w.utilization)]
                    if let r = w.resetsAt { x["resets_at"] = .int(r) }
                    // Window kept from a reading older than the latest one (`QuotaMerge`): its own time.
                    let readAt = c.windowReadAt[w.window] ?? c.readAt
                    if readAt != c.readAt { x["read_at"] = .int(readAt) }
                    let a = QuotaQueries.adaptation(w, readAt: readAt, history: history[p.id]?[w.window] ?? [], now: now)
                    if let s = a.cycleStart { x["cycle_start"] = .int(Int64(s.timeIntervalSince1970 * 1000)) }
                    if let r = a.rhythm { x["rhythm"] = .array(r.perHour.map { .double(($0 * 1000).rounded() / 1000) }) }
                    if let f = QuotaForecast(window: w.window, utilization: w.utilization, resetsAt: w.resetsAt, readAt: readAt,
                                             cycleStart: a.cycleStart.map { Int64($0.timeIntervalSince1970 * 1000) }, rhythm: a.rhythm?.perHour) {
                        try? d.db.write { try QuotaQueries.recordProjection($0, profile: p.id, forecast: f) }
                        let hoursLeft = f.reset.timeIntervalSince(f.observedAt) / 3_600
                        if let m = QuotaMargin.measured(outcomes[p.id]?[w.window] ?? [], hoursLeft: hoursLeft) {
                            x["margin"] = .double((m * 10).rounded() / 10)
                            x["margin_measured"] = .bool(true)
                        }
                    }
                    return .object(x)
                })
            }
            if let a = advice[p.id] { o["advice"] = .string(a) }
            // Points of the week used in the last 24 hours: which profile is in use now (sidebar badge).
            let dayAgo = nowMs() - 86_400_000
            let week = (history[p.id]?["seven_day"] ?? []).filter { $0.readAt >= dayAgo }
            o["week_used_24h"] = .double(zip(week, week.dropFirst()).reduce(0) { $0 + max(0, $1.1.utilization - $1.0.utilization) })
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
        // Free limit reset noted by the user: `expires_at` in ms, absent to remove it.
        s.register("quota.limit_reset") { p in
            guard let pid = p?["profile"]?.intValue else { throw AgtError.invalid("profile expected") }
            guard quotaProfiles(d).contains(where: { $0.id == pid }) else { throw AgtError.notFound(L(format: "unknown profile %@", "\(pid)")) }
            let expires = p?["expires_at"]?.intValue
            if let expires, expires <= nowMs() { throw AgtError.invalid(L("This date is already past.")) }
            try d.db.write { try LimitResetReminder.set($0, profile: pid, expiresAt: expires, now: nowMs()) }
            d.server.notifyChanged(["quota_readings"])
            return ["ok": .bool(true)]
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
                throw AgtError.invalid(L("config_dir and payload expected"))
            }
            return ["stored": .bool(try svc.ingestStatusline(configDir: dir, payload: Data(payload.utf8)))]
        }
        s.register("quota.statusline.install") { p in
            guard let pid = p?["profile"]?.intValue, let on = p?["enabled"]?.boolValue else { throw AgtError.invalid(L("profile and enabled expected")) }
            guard let prof = quotaProfiles(d).first(where: { $0.id == pid }) else { throw AgtError.notFound(L(format: "unknown profile %@", "\(pid)")) }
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


/// Errors of the recorded projections, recomputed at most every 10 minutes: they only change when a week ends.
final class QuotaOutcomeCache: @unchecked Sendable {
    static let shared = QuotaOutcomeCache()
    private let lock = NSLock()
    private var value: [Int64: [String: [QuotaProjectionOutcome]]] = [:]
    private var at: Int64 = 0

    func get(_ load: () throws -> [Int64: [String: [QuotaProjectionOutcome]]]) -> [Int64: [String: [QuotaProjectionOutcome]]] {
        lock.lock(); defer { lock.unlock() }
        if nowMs() - at > 600_000, let v = try? load() { value = v; at = nowMs() }
        return value
    }
}
