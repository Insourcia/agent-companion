import AgtCore
import AgtLifecycle
import AgtLive
import Foundation
import GRDB

/// Sleeping sessions reopened for their scheduled wake-up (`ScheduledWake`): two minutes before the time, so that Claude
/// Code runs it itself. When it could not (Mac asleep, terminal closed), the prompt goes through the session's inbox, which
/// its watch (`agco hook rewake`) turns into a turn.
extension Services {
    nonisolated(unsafe) static var scheduledWakeTimer: DispatchSourceTimer?
    static let scheduledWakeQueue = DispatchQueue(label: "agcod.scheduled.wakeups", qos: .utility)
    /// Sessions reopened per pass at most: after the Mac wakes from sleep, a backlog opens a few tabs every 30 s rather
    /// than all at once.
    static let scheduledWakesPerPass = 3

    static func startScheduledWakes(_ d: Daemon) {
        let t = DispatchSource.makeTimerSource(queue: scheduledWakeQueue)
        t.schedule(deadline: .now() + 30, repeating: 30)
        t.setEventHandler { runScheduledWakes(d) }
        t.resume()
        scheduledWakeTimer = t
        live.onClosed = { closed in
            for l in closed { scheduledWakeQueue.asyncAfter(deadline: .now() + closingGrace) { keepClosedWakeup(d, l) } }
        }
        /// The session is not reopened. Resumed by the user before the time, Claude Code still runs the wake-up.
        d.server.register("sessions.scheduled_wake.cancel") { p in
            let id = try d.resolveSession(try ids(p)[0])
            return ["session": .string(id), "cancelled": .bool(giveUpScheduledWake(d, session: id))]
        }
    }

    /// Time left to a closed session to come back (Undo Close, `claude --resume` right away) before its wake-up is kept.
    static let closingGrace: TimeInterval = 10

    /// The user closed this session. With a one-shot wake-up to come, it is kept as if it had been put to sleep, and they
    /// are told, with a way out: closing a tab can also mean being done with it. After `/exit`, Claude Code has already
    /// asked what to do with the wake-up, and none is left here (`ScheduledWakeups`).
    static func keepClosedWakeup(_ d: Daemon, _ l: LiveSession) {
        let id = l.entry.sessionId
        guard d.setting(ScheduledWake.keepOnCloseKey, as: Bool.self) ?? true,
              !live.refreshNow().contains(where: { $0.entry.sessionId == id }) else { return }
        // On its way to a tab (woken, restarted, moved to another account): looked at again once it had time to start.
        guard !lifecycle.justReopened(id) else {
            return scheduledWakeQueue.asyncAfter(deadline: .now() + 30) { keepClosedWakeup(d, l) }
        }
        do {
            guard let kept = try lifecycle.keepWakeup(ofClosed: l) else { return }
            let at = ScheduledWake.time(kept.at)
            AgtLog.shared.info("scheduled wake-up \(id.prefix(8)): session closed, kept for \(at)")
            let title = L(format: "%@ will come back", kept.title)
            let body = L(format: "You closed it with a wake-up scheduled at %@: Agent Companion reopens it two minutes before.", at)
            if d.server.hasSubscribers {
                d.server.broadcast(AgtEvent(event: "notify", data: ["title": .string(title), "body": .string(body), "session": .string(id),
                                                                   "action": "scheduled"]))
            } else {
                // Without the app to show it with its button: plain notification.
                lifecycle.onNotify(title, body, nil)
            }
        } catch {
            AgtLog.shared.error("scheduled wake-up \(id.prefix(8)): session closed, wake-up not kept: \(error)")
        }
    }

    @discardableResult
    static func dropScheduledWake(_ d: Daemon, session id: String) -> Bool {
        let had = (try? d.db.write { try ScheduledWake.remove($0, session: id) }) ?? false
        if had { d.server.notifyChanged(["sleep_states"]) }
        return had
    }

    /// The session is not reopened for its wake-up after all. One its user had closed is a closed session again.
    @discardableResult
    static func giveUpScheduledWake(_ d: Daemon, session id: String) -> Bool {
        if (try? d.db.read({ try ScheduledWake.isClosed($0, session: id) })) == true { lifecycle.clearSleep([id]) }
        return dropScheduledWake(d, session: id)
    }

    static func runScheduledWakes(_ d: Daemon) {
        guard let plans = try? d.db.read({ try ScheduledWake.plans($0) }), !plans.isEmpty else { return }
        let now = nowMs()
        var opened = 0
        for p in plans.sorted(by: { $0.at < $1.at }) {
            switch ScheduledWake.decide(p, state: scheduledWakeState(d, p.session), now: now) {
            case .wait: continue
            case .opening: _ = try? d.db.write { try ScheduledWake.update($0, p) { $0.openingAt = now } }
            case .reopen:
                // Stopped to be resumed elsewhere: that request reopens it. Tab closed while it was working, and its
                // process still is: left to finish first. The next pass looks again.
                guard opened < scheduledWakesPerPass, !lifecycle.isMoving(p.session), lifecycle.endTabless(p.session) else { continue }
                opened += 1
                reopenForSchedule(d, p)
            case .check: handOverMissed(d, p, now: now)
            case .expire: expireScheduledWake(d, p)
            case .drop: giveUpScheduledWake(d, session: p.session)
            }
        }
    }

    static func scheduledWakeState(_ d: Daemon, _ id: String) -> ScheduledWake.State {
        if let l = live.live(sessionID: id) { return .running(since: Int64(l.startSec) * 1000) }
        let asleep = (try? d.db.read { try Bool.fetchOne($0, sql: "SELECT 1 FROM sleep_states WHERE session_id=?", arguments: [id]) }) ?? nil
        return asleep == true ? .asleep : .closed
    }

    static func scheduledTitle(_ id: String) -> String { (try? lifecycle.target(id))?.title ?? String(id.prefix(8)) }

    static func reopenForSchedule(_ d: Daemon, _ p: ScheduledWake.Plan) {
        // Written first: the session is neither asleep nor running for a moment.
        _ = try? d.db.write { try ScheduledWake.update($0, p) { $0.openingAt = nowMs() } }
        let title = scheduledTitle(p.session), at = ScheduledWake.time(p.at), late = nowMs() >= p.at
        do {
            let inTab = try lifecycle.wakeForSchedule(p.session)
            AgtLog.shared.info("scheduled wake-up \(p.session.prefix(8)): reopened in \(inTab ? "its tab" : "a new tab") for \(at)")
            // In its own tab and on time, nothing moved on screen: as if the session had stayed open. Late, the hand-over tells.
            if !inTab && !late {
                notifyResume(L(format: "%@ woken up", title), L(format: "It resumed in a new tab for its wake-up scheduled at %@.", at), nil)
            }
        } catch {
            _ = try? d.db.write { try ScheduledWake.update($0, p) { $0.failed = true } }
            AgtLog.shared.info("scheduled wake-up \(p.session.prefix(8)): could not be reopened for \(at): \(error)")
            notifyResume(L(format: "%@ could not be reopened", title),
                         L(format: "It has a wake-up scheduled at %@: %@", at, "\(error)"), p.session)
        }
    }

    /// The session runs and the time has passed. Nothing left to do when Claude Code ran the wake-up, or when it was
    /// cancelled; otherwise its prompt is handed over, once the session is at rest.
    static func handOverMissed(_ d: Daemon, _ p: ScheduledWake.Plan, now: Int64) {
        guard let l = live.live(sessionID: p.session) else { return }
        guard let path = lifecycle.transcript(of: l) else {
            if now - p.at > ScheduledWake.staleMs { dropScheduledWake(d, session: p.session) }
            return
        }
        let since = Int64(l.startSec) * 1000
        let missed = ScheduledWakeups.missed(transcript: path, from: p.createdAt, processStart: since, now: now)
        guard !missed.isEmpty else { dropScheduledWake(d, session: p.session); return }
        // Busy or waiting for the user: the turn goes first, and Claude Code itself waits for its end to run a wake-up.
        // It then runs it within the second: a minute of rest leaves it the time, or the prompt would run twice.
        guard atRest(l), since >= p.at || now - (l.entry.statusUpdatedAt ?? 0) >= 60_000 else { return }
        let due = missed.filter { now - $0.until <= ScheduledWake.staleMs }
        guard !due.isEmpty else { return expireScheduledWake(d, p) }
        let title = scheduledTitle(p.session), at = ScheduledWake.time(p.at)
        guard busWatchers.active(now: now).contains(where: { $0.session == p.session }) else {
            // Its watch starts with the session: left some time before giving up.
            if now - max(since, p.openingAt ?? since) < ScheduledWake.openingMs { return }
            dropScheduledWake(d, session: p.session)
            AgtLog.shared.info("scheduled wake-up \(p.session.prefix(8)): missed at \(at), and no watch to hand it over")
            notifyResume(L(format: "%@ missed its wake-up", title),
                         L(format: "It was scheduled at %@ and did not run. This session does not listen to Agent Companion: ask it to do what the wake-up said.", at), nil)
            return
        }
        let text = ScheduledWake.missedText(due.map { ($0.until, $0.prompt) }, now: now)
        let posted = (try? d.db.write { db -> Bool in
            _ = try RoomInbox.post(db, room: RoomInbox.wakeupSource, session: p.session, author: "Agent Companion", text: text,
                                   source: RoomInbox.wakeupSource, ref: "\(RoomInbox.wakeupSource)@\(p.at)")
            return try ScheduledWake.remove(db, session: p.session)
        }) != nil
        guard posted else { return }
        AgtLog.shared.info("scheduled wake-up \(p.session.prefix(8)): \(due.count) missed since \(at), handed over")
        d.server.notifyChanged(["room_inbox", "sleep_states"])
        notifyResume(L(format: "%@ woken up", title),
                     L(format: "It was not open for its wake-up scheduled at %@: it runs it now.", at), nil)
    }

    static func expireScheduledWake(_ d: Daemon, _ p: ScheduledWake.Plan) {
        giveUpScheduledWake(d, session: p.session)
        let title = scheduledTitle(p.session), at = ScheduledWake.time(p.at)
        AgtLog.shared.info("scheduled wake-up \(p.session.prefix(8)): missed at \(at), too old to run")
        notifyResume(L(format: "%@ missed its wake-up", title),
                     L(format: "It was scheduled at %@, more than 6 hours ago: it was not run, what it asked may no longer hold.", at), p.session)
    }
}
