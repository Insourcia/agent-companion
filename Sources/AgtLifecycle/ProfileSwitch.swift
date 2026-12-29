import AgtCore
import AgtLive
import Foundation
import GRDB

/// Moving the recent sessions of a profile to another one in one go, when the first runs short of quota: each
/// session is stopped at the end of its turn, copied (`move`), then resumed in the other profile, in its own tab when
/// iTerm can type there. The original copy stays: moving back later appends what was written in between.
extension Transfer {
    public enum SwitchState: String, Codable, Sendable { case idle, busy, asleep, stopped }

    public enum SwitchOutcome: String, Codable, Sendable {
        /// Resumed in its tab, on the target profile.
        case relaunched
        /// Stopped and copied; its tab holds the resume command, Return resumes it on the target profile.
        case readyInTab = "ready_in_tab"
        /// Was asleep: copied, and its wake-up now goes to the target profile.
        case asleepMoved = "asleep_moved"
        /// Was stopped: copied, `claude --resume` takes the new copy.
        case moved
        case skipped, failed
    }

    public struct SwitchItem: Codable, Sendable, Equatable {
        public var id: String
        public var title: String
        public var state: SwitchState
        public var last_message_at: Int64?
        /// Why the session is left out unless chosen: a command running in the background would be stopped with it.
        public var caution: String?
        public var outcome: SwitchOutcome?
        public var detail: String?
    }

    /// Sessions of `from` active in the last `sinceHours`, the most recent first.
    public func switchPlan(from: ProfileRow, sinceHours: Double, now: Int64 = nowMs()) throws -> [SwitchItem] {
        let cutoff = now - Int64(sinceHours * 3_600_000)
        let ids = try lifecycle.db.read { db in
            try String.fetchAll(db, sql: """
                SELECT DISTINCT s.id FROM sessions s JOIN session_copies c ON c.session_id=s.id AND c.is_subagent=0
                WHERE s.deleted_at IS NULL AND c.profile_id=? AND coalesce(s.last_message_at, 0) >= ?
                ORDER BY s.last_message_at DESC
                """, arguments: [from.id, cutoff])
        }
        _ = lifecycle.live.refreshNow()
        let table = Processes.all()
        return ids.compactMap { id in
            guard let t = try? lifecycle.target(id), t.profileID == from.id else { return nil }
            var item = SwitchItem(id: id, title: t.title, state: .stopped, last_message_at: t.lastMessageAt)
            if let l = lifecycle.live.live(sessionID: id) {
                item.state = Self.turnIsOver(l.entry.status) ? .idle : .busy
                item.caution = Self.backgroundCaution(l, table)
            } else if lifecycle.isAsleep(id) {
                item.state = .asleep
            }
            return item
        }
    }

    /// At its prompt, with or without a command left running in the background.
    static func turnIsOver(_ status: String?) -> Bool { status == "idle" || status == Lifecycle.backgroundStatus }

    /// Why stopping the session has a cost: the command it left in the background would stop with it.
    static func backgroundCaution(_ l: LiveSession, _ table: [Processes.Info]) -> String? {
        guard let c = backgroundCommand(l, table) ?? (l.entry.status == Lifecycle.backgroundStatus ? "shell" : nil) else { return nil }
        return L(format: "a command is running in the background (%@): it would be stopped", c)
    }

    /// Waits for the session's turn to end. Nil when it can be stopped, otherwise why it is left alone. A command in
    /// the background only holds it when nobody was warned about it (`warned`): the user chose the session knowing it
    /// would be stopped, and waiting for its end would leave the whole move hanging (2026-12-24).
    func blockedAfterTurn(_ l: LiveSession, warned: Bool) -> String? {
        // No status yet: Claude Code has not run a turn since this process started, it sits at its prompt.
        let neverRan = l.entry.status == nil && l.entry.statusUpdatedAt == nil
        if l.entry.status == "idle" || neverRan { return nil }
        let end = l.entry.status == Lifecycle.backgroundStatus ? .background
            : lifecycle.waitForTurnEnd(l, requestedAt: nowMs(), settleOnBackground: true)
        switch end {
        case .idle: return nil
        case .background: return warned ? nil : L("a command started running in the background: left as it is")
        case .gaveUp: return L("still busy, or a new turn started: left as it is")
        }
    }

    /// A shell started by the session that is still running: a command Claude Code left in the background.
    static func backgroundCommand(_ l: LiveSession, _ table: [Processes.Info]) -> String? {
        let shells: Set<String> = ["zsh", "bash", "sh", "-zsh", "-bash"]
        guard let s = table.first(where: { $0.ppid == l.entry.pid && shells.contains(($0.comm as NSString).lastPathComponent) }) else { return nil }
        let inner = Processes.descendants(of: s.pid, in: table).first.map { ($0.comm as NSString).lastPathComponent }
        return inner ?? (s.comm as NSString).lastPathComponent
    }

    /// Moves the sessions to `to`, one after the other; busy ones once their turn ends (15 min at most), in parallel.
    /// `progress` receives each item as it is settled.
    public func switchSessions(_ ids: [String], from: ProfileRow, to: ProfileRow, localOK: Bool,
                               progress: @escaping @Sendable (SwitchItem) -> Void) {
        guard from.id != to.id else { return }
        let plan = (try? switchPlan(from: from, sinceHours: 24 * 365)) ?? []
        let items = ids.map { id in plan.first { $0.id == id }
            ?? SwitchItem(id: id, title: id, state: .stopped, outcome: .skipped, detail: L("not in the source profile")) }
        let group = DispatchGroup()
        for item in items where item.outcome == nil && item.state == .busy {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                progress(self.switchOne(item, to: to, localOK: localOK))
                group.leave()
            }
        }
        for item in items where item.state != .busy || item.outcome != nil {
            progress(item.outcome != nil ? item : switchOne(item, to: to, localOK: localOK))
        }
        group.wait()
    }

    /// One running session moved to `to` like in a bulk switch: put to sleep, copied, then resumed in its own tab.
    /// A session in the middle of a turn is refused rather than waited for, the caller is waiting for the answer.
    public func moveRunning(_ id: String, to: ProfileRow, localOK: Bool) throws -> SwitchItem {
        guard let l = lifecycle.live.live(sessionID: id) else { throw AgtError.refused(L("the session is not running")) }
        let neverRan = l.entry.status == nil && l.entry.statusUpdatedAt == nil
        guard l.entry.status == "idle" || neverRan else {
            throw AgtError.refused(l.entry.status == Lifecycle.backgroundStatus
                ? L("a command is running in the background: move the session once it ends")
                : L("the session is answering: move it once its turn ends"))
        }
        guard l.profileID != to.id else { throw AgtError.refused(L(format: "the session already runs in %@", to.displayLabel)) }
        let t = try lifecycle.target(id)
        let r = switchOne(SwitchItem(id: id, title: t.title, state: .idle, last_message_at: t.lastMessageAt), to: to, localOK: localOK)
        if r.outcome == .failed || r.outcome == .skipped { throw AgtError.refused(r.detail ?? L("the session was not moved")) }
        return r
    }

    func switchOne(_ item: SwitchItem, to: ProfileRow, localOK: Bool) -> SwitchItem {
        var r = item
        do {
            _ = lifecycle.live.refreshNow()
            guard let l = lifecycle.live.live(sessionID: item.id) else {
                let asleep = lifecycle.isAsleep(item.id)
                let m = try move(item.id, to: to.configDir)
                if asleep { try retargetSleep(item.id, to: to, resume: m.resume_command) }
                r.outcome = asleep ? .asleepMoved : .moved
                r.detail = m.note
                return r
            }
            if let why = blockedAfterTurn(l, warned: item.caution != nil) {
                r.outcome = .skipped; r.detail = why
                AgtLog.shared.info("switch \(item.id.prefix(8)) → \(to.displayLabel) : skipped, \(why)")
                return r
            }
            guard lifecycle.stopping.join(item.id) == nil else {
                r.outcome = .skipped; r.detail = L("already being put to sleep")
                return r
            }
            let h: Lifecycle.Halted
            do {
                defer { lifecycle.stopping.end(item.id) }
                h = try lifecycle.halt(l, note: L(format: "moved to %@", to.displayLabel), reason: .manual, requireIdle: true,
                                       allowBackground: item.caution != nil)
            }
            let m: MoveResult
            do {
                m = try move(item.id, to: to.configDir)
            } catch {
                // Copy failed: resumed where it was, rather than left stopped.
                if relaunchInTab(h, command: h.resume, localOK: localOK) { lifecycle.clearSleep([item.id]) }
                else { _ = lifecycle.finishTab(h, localOK: localOK) }
                throw error
            }
            try retargetSleep(item.id, to: to, resume: m.resume_command)
            r.detail = m.note
            if relaunchInTab(h, command: m.resume_command, localOK: localOK) {
                lifecycle.clearSleep([item.id])
                r.outcome = .relaunched
            } else {
                _ = lifecycle.finishTab(h, localOK: localOK)
                r.outcome = .readyInTab
            }
        } catch let e as AgtError {
            r.outcome = .failed; r.detail = e.message
        } catch {
            r.outcome = .failed; r.detail = "\(error)"
        }
        AgtLog.shared.info("switch \(item.id.prefix(8)) → \(to.displayLabel) : \(r.outcome?.rawValue ?? "?") \(r.detail ?? "")")
        return r
    }

    /// The wake-up of a sleeping session goes to the new profile.
    func retargetSleep(_ id: String, to: ProfileRow, resume: String) throws {
        try lifecycle.db.write { db in
            let model = Lifecycle.storedModel(in: try String.fetchOne(db, sql: "SELECT resume_command FROM sleep_states WHERE session_id=?", arguments: [id]))
            try db.execute(sql: "UPDATE sleep_states SET resume_command=?, profile_id=? WHERE session_id=?",
                           arguments: [Lifecycle.resume(resume, model: model), to.id, id])
        }
        lifecycle.onChange(["sleep_states"])
    }

    /// Types and runs the command in the session's iTerm tab once the shell prompt is back (shell integration
    /// required). False when that is not possible: the caller leaves the resume command in the tab instead.
    func relaunchInTab(_ h: Lifecycle.Halted, command: String, localOK: Bool) -> Bool {
        guard let tty = h.live.tty, (h.tab?.kind ?? .iterm) == .iterm, lifecycle.iterm.isRunning else { return false }
        for _ in 0..<8 {
            guard let o = try? lifecycle.perform(Scripts.runAtPrompt(tty: tty, text: command), ask: false, localOK: localOK), o.ran else { return false }
            if o.output == "ok" { return true }
            if o.output == "absent" { return false }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return false
    }
}
