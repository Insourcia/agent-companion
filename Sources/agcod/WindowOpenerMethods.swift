import AgtCore
import AgtQuota
import Foundation
import GRDB

/// Sends one word to Claude when an account's 5-hour window is free, for the accounts where the user asked for it
/// (`WindowOpener`). Nothing leaves while the Mac sleeps: the first pass after it wakes catches up.
extension Services {
    nonisolated(unsafe) static var windowTimer: DispatchSourceTimer?
    /// Its own queue: a call to `claude` takes several seconds, and must not delay the wake-ups of limited sessions.
    static let windowQueue = DispatchQueue(label: "agcod.open-window")

    static func startWindowOpener(_ d: Daemon, _ svc: QuotaService) {
        let s = d.server
        s.register("quota.open_window") { p in
            guard let pid = p?["profile"]?.intValue, let on = p?["enabled"]?.boolValue else { throw AgtError.invalid(L("profile and enabled expected")) }
            guard let prof = quotaProfiles(d).first(where: { $0.id == pid }) else { throw AgtError.notFound(L(format: "unknown profile %@", "\(pid)")) }
            if on {
                let windows = try d.db.read { try QuotaQueries.current($0) }.first { $0.profileID == pid }?.windows ?? []
                guard windows.contains(where: { $0.window == WindowOpener.window }) else { throw AgtError.refused(L("This account has no 5-hour window.")) }
                guard !AccountLoanSecrets().isLoanProfile(configDir: prof.configDir) else { throw AgtError.refused(L("This account is lent by a colleague.")) }
            }
            try d.db.write { db in
                try WindowOpener.update(db, account: WindowOpener.accountKey(profile: pid, account: prof.accountUUID)) { e in
                    e.enabled = on
                    if on { e.tries = 0; e.sent = false; e.error = nil }
                }
            }
            AgtLog.shared.info("open 5-hour window: \(prof.label) \(on ? "on" : "off")")
            s.notifyChanged(["quota_readings"])
            if on { windowQueue.async { openFreeWindows(d, svc) } }
            return ["enabled": .bool(on)]
        }
        guard ProcessInfo.processInfo.environment["AGT_QUOTA_DISABLED"] == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: windowQueue)
        t.schedule(deadline: .now() + 40, repeating: 30)
        t.setEventHandler { openFreeWindows(d, svc) }
        t.resume()
        windowTimer = t
    }

    static func openFreeWindows(_ d: Daemon, _ svc: QuotaService) {
        guard let all = try? d.db.read({ try WindowOpener.read($0) }), all.values.contains(where: { $0.enabled || !$0.openings.isEmpty }) else { return }
        let accounts = Dictionary(grouping: quotaProfiles(d)) { WindowOpener.accountKey(profile: $0.id, account: $0.accountUUID) }
        for (key, entry) in all {
            guard let profiles = accounts[key] else { continue }
            if entry.openings.contains(where: { $0.firstUseAt == nil && $0.resetsAt > nowMs() - 3_600_000 }) {
                try? d.db.write { try WindowOpener.recordFirstUses($0, account: key, profiles: profiles.map(\.id)) }
            }
            let secrets = AccountLoanSecrets()
            guard entry.enabled, let profile = profiles.first(where: { !secrets.isLoanProfile(configDir: $0.configDir) }) else { continue }
            guard isWindowDue(d, key, profile) else { continue }
            // The last reading may be five minutes old: a new one first, since a message may have opened the window.
            svc.refresh(profile: profile.id, force: true)
            guard isWindowDue(d, key, profile) else { continue }
            openWindow(d, svc, key, profile)
        }
    }

    /// Settles the previous attempt with the latest reading, then says whether a message is due.
    static func isWindowDue(_ d: Daemon, _ key: String, _ profile: QuotaService.Profile) -> Bool {
        let now = nowMs()
        return (try? d.db.write { db -> Bool in
            guard let c = try QuotaQueries.current(db, now: now).first(where: { $0.profileID == profile.id }) else { return false }
            try WindowOpener.update(db, account: key) { WindowOpener.settle(&$0, windows: c.windows, now: now) }
            guard let e = try WindowOpener.read(db)[key] else { return false }
            return WindowOpener.isDue(e, windows: c.windows, readAt: c.windowReadAt[WindowOpener.window] ?? c.readAt, now: now)
        }) ?? false
    }

    static func openWindow(_ d: Daemon, _ svc: QuotaService, _ key: String, _ profile: QuotaService.Profile) {
        // Recorded before the call: a daemon stopped in the middle does not start over at once.
        guard (try? d.db.write({ db in
            try WindowOpener.update(db, account: key) { e in e.tries += 1; e.lastTryAt = nowMs(); e.sent = false }
        })) != nil else { return }
        let error = sendOpeningMessage(d, configDir: profile.configDir)
        try? d.db.write { db in try WindowOpener.update(db, account: key) { e in e.sent = error == nil; e.error = error } }
        AgtLog.shared.info("open 5-hour window: \(profile.label) \(error.map { "failed: \($0)" } ?? "message sent")")
        if error == nil {
            svc.refresh(profile: profile.id, force: true)
            _ = isWindowDue(d, key, profile)
        }
        d.server.notifyChanged(["quota_readings"])
    }

    /// The smallest request `claude -p` can make: Haiku, no tool, no setting, no session kept. Returns the error, if any.
    static func sendOpeningMessage(_ d: Daemon, configDir: String) -> String? {
        let args = ["-p", "--output-format", "json", "--model", "haiku", "--no-session-persistence", "--strict-mcp-config",
                    "--setting-sources", "", "--system-prompt", "Reply with: ok", "--tools", ""]
        do {
            let r = try ClaudeCLI.run(args, cwd: d.paths.llmRunsDir.path, configDir: configDir, input: "ok", timeout: 90)
            if r.timedOut { return L("timed out") }
            let o = (try? JSONSerialization.jsonObject(with: Data(r.stdout.utf8))) as? [String: Any]
            if r.status == 0, o?["is_error"] as? Bool != true { return nil }
            let why = (o?["result"] as? String) ?? r.stderr
            let line = why.split(separator: "\n").first.map(String.init) ?? "claude: \(r.status)"
            return String(line.prefix(160))
        } catch { return "\(error)" }
    }

    /// Fields of `quota.status` for an account that has the window; nil otherwise.
    static func openWindowStatus(_ entry: WindowOpener.Entry?, windows: [QuotaWindow]) -> JSONValue? {
        guard windows.contains(where: { $0.window == WindowOpener.window }) else { return nil }
        let e = entry ?? WindowOpener.Entry(), s = WindowOpener.summary(e)
        var o: [String: JSONValue] = ["enabled": .bool(e.enabled), "opened": .int(Int64(s.opened)), "used": .int(Int64(s.used)), "gained_ms": .int(s.gainedMs)]
        if let at = e.openings.last?.at { o["last_at"] = .int(at) }
        if e.enabled, let error = e.error { o["error"] = .string(error) }
        return .object(o)
    }
}
