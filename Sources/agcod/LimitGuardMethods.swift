import AgtCore
import AgtLive
import AgtQuota
import Foundation
import GRDB

/// Guardrail before a usage limit (`LimitGuard`), on the 30 s pass of the limits: the working sessions of an account
/// about to run out are asked to wrap up, the user is told, and each session that then ends its turn gets an offer
/// to move to the account with the most headroom.
final class LimitGuardState: @unchecked Sendable {
    struct Asked { var alert: LimitGuard.Alert; var profileID: Int64; var at: Int64 }
    private let lock = NSLock()
    /// `LimitGuard.key` → time of the request: one per session and per cycle of a window.
    private var sent: [String: Int64] = [:]
    /// Sessions asked to wrap up whose turn has not ended yet: the move is offered when it ends.
    private var waiting: [String: Asked] = [:]
    /// Last request per session, kept after the turn for the card.
    private var last: [String: Asked] = [:]
    /// Account notifications already shown, by account, window and reset.
    private var told: Set<String> = []

    func shouldAsk(_ key: String) -> Bool { lock.withLock { sent[key] == nil } }

    func asked(_ session: String, key: String, _ a: Asked) {
        lock.withLock {
            sent[key] = a.at
            waiting[session] = a
            last[session] = a
            // Requests of past cycles: their key no longer comes up.
            let old = a.at - 8 * 86_400_000
            sent = sent.filter { $0.value > old }
            last = last.filter { $0.value.at > old }
        }
    }

    func asked(_ session: String) -> Asked? { lock.withLock { last[session] } }
    func turnEnded(_ session: String) -> Asked? { lock.withLock { waiting.removeValue(forKey: session) } }
    func firstTell(_ key: String) -> Bool { lock.withLock { told.insert(key).inserted } }
}

extension Services {
    nonisolated(unsafe) static let limitGuard = LimitGuardState()

    static func limitGuardSettings(_ d: Daemon) -> (enabled: Bool, percent: Double) {
        (d.setting(LimitGuard.enabledKey, as: Bool.self) ?? true, d.setting(LimitGuard.percentKey, as: Double.self) ?? LimitGuard.defaultPercent)
    }

    /// Profiles sharing the account of `profileID` (the quotas are the account's).
    static func sameAccount(_ profileID: Int64, _ profiles: [QuotaService.Profile]) -> Set<Int64> {
        guard let uuid = profiles.first(where: { $0.id == profileID })?.accountUUID else { return [profileID] }
        return Set(profiles.filter { $0.accountUUID == uuid }.map(\.id)).union([profileID])
    }

    /// The near-limit alert of a profile, from its latest reading (15 minutes at most).
    static func nearLimit(_ c: QuotaQueries.Current, percent: Double, now: Int64) -> LimitGuard.Alert? {
        guard now - c.readAt < 15 * 60_000 else { return nil }
        return LimitGuard.alert(windows: c.windows, readAt: c.readAt, percent: percent, now: now)
    }

    static func runLimitGuard(_ d: Daemon) {
        let cfg = limitGuardSettings(d)
        guard cfg.enabled, let live = Services.live else { return }
        let now = nowMs()
        guard let current = try? d.db.read({ try QuotaQueries.current($0, now: now) }) else { return }
        let profiles = quotaProfiles(d)
        let sessions = live.snapshot()
        let watched = Set(busWatchers.active(now: now).map { $0.session })
        var done: Set<String> = []
        for c in current {
            guard let a = nearLimit(c, percent: cfg.percent, now: now) else { continue }
            let account = sameAccount(c.profileID, profiles)
            let accountKey = account.sorted().map(String.init).joined(separator: ",") + "|\(a.window)|\(a.resetsAt)"
            guard done.insert(accountKey).inserted else { continue }
            let working = sessions.filter { account.contains($0.profileID) && $0.entry.status == "busy" }
            var asked = 0, unreachable = 0
            for s in working {
                let sid = s.entry.sessionId, key = LimitGuard.key(session: sid, a)
                guard limitGuard.shouldAsk(key) else { continue }
                // Without its watch (hooks not installed), the request would only reach the session after the limit.
                guard watched.contains(sid) else { unreachable += 1; continue }
                let ok = (try? d.db.write { db in
                    try RoomInbox.post(db, room: LimitGuard.source, session: sid, author: "Agent Companion", text: LimitGuard.request(a),
                                       now: now, source: LimitGuard.source, ref: key)
                }) != nil
                guard ok else { continue }
                limitGuard.asked(sid, key: key, .init(alert: a, profileID: s.profileID, at: now))
                asked += 1
                AgtLog.shared.info("limit guard: asked \(sid.prefix(8)) to wrap up (\(a.window) at \(Int(a.used))%)")
            }
            if asked > 0 { d.server.notifyChanged(["room_inbox"]) }
            if asked + unreachable > 0, limitGuard.firstTell(accountKey) {
                notifyNearLimit(d, a, profileID: c.profileID, asked: asked, unreachable: unreachable, current: current, profiles: profiles, now: now)
            }
        }
    }

    static func notifyNearLimit(_ d: Daemon, _ a: LimitGuard.Alert, profileID: Int64, asked: Int, unreachable: Int,
                                current: [QuotaQueries.Current], profiles: [QuotaService.Profile], now: Int64) {
        let label = profiles.first { $0.id == profileID }?.label ?? "Claude"
        let title = L(format: "%1$@ at %2$lld%% of its %3$@", label, Int64(a.used.rounded()), LimitGuard.windowName(a.window))
        var parts: [String] = []
        if asked > 0 {
            parts.append(asked == 1 ? L("Asked the working session to finish its step and write down what is left.")
                                    : L(format: "Asked %lld working sessions to finish their step and write down what is left.", Int64(asked)))
        }
        if unreachable > 0 {
            parts.append(unreachable == 1 ? L("1 working session could not be asked: its hooks are not installed.")
                                          : L(format: "%lld working sessions could not be asked: their hooks are not installed.", Int64(unreachable)))
        }
        parts.append(L(format: "Resets at %@.", QuotaText.resetDate(Date(timeIntervalSince1970: Double(a.resetsAt) / 1000))))
        if let m = moveTarget(d, from: profileID, current: current, profiles: profiles, now: now) {
            parts.append(L(format: "%1$@ has %2$lld%% left.", m.label, Int64(m.headroom.rounded())))
        }
        let body = parts.joined(separator: " ")
        mirrorToPhone(.attention, title: title, body: body)
        guard d.server.hasSubscribers else { return }
        d.server.broadcast(AgtEvent(event: "notify", data: ["title": .string(title), "body": .string(body)]))
    }

    static func moveTarget(_ d: Daemon, from: Int64, current: [QuotaQueries.Current], profiles: [QuotaService.Profile],
                           now: Int64) -> (label: String, configDir: String, headroom: Double)? {
        let accounts = Dictionary(profiles.compactMap { p in p.accountUUID.map { (p.id, $0) } }, uniquingKeysWith: { a, _ in a })
        guard let m = SessionLimit.moveTarget(from: from, candidates: profiles.map(\.id), current: current, accounts: accounts, now: now),
              let p = profiles.first(where: { $0.id == m.profileID }) else { return nil }
        return (p.label, p.configDir, m.headroom)
    }

    /// End of the turn of a session asked to wrap up: offer to move it, with a button, when another account has headroom.
    static func offerMove(_ d: Daemon, session sid: String) {
        guard let asked = limitGuard.turnEnded(sid) else { return }
        let now = nowMs()
        guard asked.alert.resetsAt > now, let current = try? d.db.read({ try QuotaQueries.current($0, now: now) }) else { return }
        let title = (try? lifecycle.target(sid))?.title ?? String(sid.prefix(8))
        guard let m = moveTarget(d, from: asked.profileID, current: current, profiles: quotaProfiles(d), now: now) else {
            AgtLog.shared.info("limit guard: \(sid.prefix(8)) ended its turn, no account with headroom")
            return
        }
        // One offer per account and cycle: each session asked used to bring its own notification (three on
        // 2026-12-18), while the app's banner already offers the move for every session.
        guard limitGuard.firstTell("move|\(asked.profileID)|\(asked.alert.window)|\(asked.alert.resetsAt)") else {
            AgtLog.shared.info("limit guard: \(sid.prefix(8)) ended its turn, move already offered for this account")
            return
        }
        AgtLog.shared.info("limit guard: \(sid.prefix(8)) ended its turn, offering a move to \(m.label)")
        let head = L(format: "%@ finished its step before the limit", title)
        let body = L(format: "Its account resets at %1$@. %2$@ has %3$lld%% left: move the session there to carry on.",
                     QuotaText.resetDate(Date(timeIntervalSince1970: Double(asked.alert.resetsAt) / 1000)), m.label, Int64(m.headroom.rounded()))
        mirrorToPhone(.attention, title: head, body: body)
        guard d.server.hasSubscribers else { return }
        d.server.broadcast(AgtEvent(event: "notify", data: ["title": .string(head), "body": .string(body), "session": .string(sid),
                                                           "action": "move", "to": .string(m.configDir), "to_label": .string(m.label)]))
    }

    /// For the session card (`sessions.limit`): the account is near a limit, and whether this session was asked to wrap up.
    static func nearLimitJSON(_ d: Daemon, session sid: String, profileID: Int64, current: [QuotaQueries.Current],
                              now: Int64) -> JSONValue? {
        let cfg = limitGuardSettings(d)
        let account = sameAccount(profileID, quotaProfiles(d))
        guard let a = current.filter({ account.contains($0.profileID) }).compactMap({ nearLimit($0, percent: cfg.percent, now: now) })
            .max(by: { $0.used < $1.used }) else { return nil }
        var o: [String: JSONValue] = ["window": .string(a.window), "used": .double(a.used), "resets_at": .int(a.resetsAt)]
        if let r = a.runsOutAt { o["runs_out_at"] = .int(r) }
        // Only a request of this cycle: one from an earlier window says nothing about this one.
        if let asked = limitGuard.asked(sid), asked.alert.window == a.window, asked.alert.resetsAt == a.resetsAt {
            o["asked_at"] = .int(asked.at)
        }
        return .object(o)
    }
}
