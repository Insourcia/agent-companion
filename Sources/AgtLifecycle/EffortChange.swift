import AgtCore
import AgtLive
import Foundation
import GRDB

/// Changing the effort of several open sessions at once, to spare a quota, then putting back the one they had.
/// Nothing restarts: the level goes through each session's own `/effort` slider (`EffortSwitch`), in its iTerm tab.
extension Transfer {
    public enum EffortOutcome: String, Codable, Sendable {
        /// Applies from the next message.
        case changed
        /// The turn in progress was asked to go on, and takes the level when its current tool ends.
        case changedNow = "changed_now"
        /// The turn in progress ends on the old level.
        case changedAfterTurn = "changed_after_turn"
        case already, skipped, failed
    }

    public struct EffortItem: Codable, Sendable, Equatable {
        public var id: String
        public var title: String
        public var state: SwitchState
        public var model: String?
        /// Level of the last answer, or the one set from here since; nil before the first answer.
        public var effort: String?
        /// Level it had before it was lowered from here.
        public var previous: String?
        public var caution: String?
        public var outcome: EffortOutcome?
        public var detail: String?
    }

    /// A level set from here. Claude Code keeps it as long as the process runs.
    public struct EffortRecord: Codable, Sendable, Equatable {
        public var session: String
        public var from: String
        public var to: String
        public var at: Int64
        public var pid: Int32
        public var profileID: Int64
        /// Reset of the window that was running out: time to offer the old level back.
        public var resetsAt: Int64?
        public var offered: Bool?
        public init(session: String, from: String, to: String, at: Int64, pid: Int32, profileID: Int64, resetsAt: Int64? = nil, offered: Bool? = nil) {
            self.session = session; self.from = from; self.to = to; self.at = at; self.pid = pid
            self.profileID = profileID; self.resetsAt = resetsAt; self.offered = offered
        }
    }

    public static let effortKey = "sessions.effort_changes"
    static let effortLock = NSLock()
    /// What a session in the middle of a turn is told, so that this turn takes the new level.
    static let carryOn = "Continue."

    public func effortRecords() -> [EffortRecord] {
        guard let s = try? lifecycle.db.read({ try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key=?", arguments: [Self.effortKey]) }) else { return [] }
        return (try? JSONDecoder().decode([EffortRecord].self, from: Data(s.utf8))) ?? []
    }

    public func rewriteEffortRecords(_ change: ([EffortRecord]) -> [EffortRecord]) {
        Self.effortLock.withLock {
            let before = effortRecords(), after = change(before)
            guard after != before, let d = try? JSONEncoder.agtLine.encode(after) else { return }
            try? lifecycle.db.write { db in
                try db.execute(sql: "INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                               arguments: [Self.effortKey, String(decoding: d, as: UTF8.self)])
            }
        }
    }

    /// Level of a session: the last answer's, unless it was changed from here since. A record is void once the process
    /// is another one or an answer came with another level: the user changed it in between.
    static func currentEffort(answer: (effort: String, at: Int64)?, record: EffortRecord?, pid: Int32) -> (effort: String?, record: EffortRecord?) {
        guard let r = record, r.pid == pid else { return (answer?.effort, nil) }
        guard let a = answer, a.at > r.at else { return (r.to, r) }
        // The turn in progress may still answer on the old level.
        return a.effort == r.to || a.effort == r.from ? (r.to, r) : (a.effort, nil)
    }

    /// Record to keep after a change: the first level of a series, nothing once it is back or above.
    static func effortRecord(after old: EffortRecord?, from: String?, to: String, at: Int64, pid: Int32, profileID: Int64, resetsAt: Int64?) -> EffortRecord? {
        guard let first = old?.from ?? from, EffortLevel.rank(to) < EffortLevel.rank(first) else { return nil }
        return EffortRecord(session: old?.session ?? "", from: first, to: to, at: at, pid: pid, profileID: profileID, resetsAt: resetsAt ?? old?.resetsAt)
    }

    /// Open Claude Code sessions, of one profile or of all: the highest effort first, those at work before the others.
    public func effortPlan(profile: Int64? = nil) -> [EffortItem] {
        let records = Dictionary(effortRecords().map { ($0.session, $0) }, uniquingKeysWith: { _, b in b })
        var seen = Set<String>()
        return lifecycle.live.refreshNow()
            .filter { !OpenCode.isSessionID($0.entry.sessionId) && (profile == nil || $0.profileID == profile) && seen.insert($0.entry.sessionId).inserted }
            .map { l -> EffortItem in
                let id = l.entry.sessionId
                let last = try? lifecycle.db.read { db in
                    try Row.fetchOne(db, sql: """
                        SELECT effort, ts, model FROM messages
                        WHERE session_id=? AND effort IS NOT NULL AND subagent_id IS NULL ORDER BY ts DESC LIMIT 1
                        """, arguments: [id])
                }
                let answer: (String, Int64)? = last.map { ($0["effort"], $0["ts"] ?? 0) }
                let now = Self.currentEffort(answer: answer, record: records[id], pid: l.entry.pid)
                let title = (try? lifecycle.target(id).title) ?? l.entry.name ?? String(id.prefix(8))
                var i = EffortItem(id: id, title: title, state: Self.turnIsOver(l.entry.status) || l.entry.status == nil ? .idle : .busy,
                                   model: last?["model"], effort: now.effort, previous: now.record?.from)
                if l.tty == nil {
                    i.caution = L("no tab shows this session")
                } else if let m = i.model, !EffortLevel.keepsCache(model: m) {
                    i.caution = L("this model reads the whole conversation again after a change of effort")
                }
                return i
            }
            .sorted { (-EffortLevel.rank($0.effort), $0.state == .busy ? 0 : 1, $0.title) < (-EffortLevel.rank($1.effort), $1.state == .busy ? 0 : 1, $1.title) }
    }

    /// Sets `level`, or the level each had before when nil. One session after the other: they share one terminal.
    /// `now`: turns in progress are asked to go on, which makes them take the level.
    public func changeEffort(_ ids: [String], level: String?, now: Bool, resetsAt: Int64?, localOK: Bool,
                             progress: @escaping @Sendable (EffortItem) -> Void) {
        let plan = effortPlan()
        for id in ids {
            guard var item = plan.first(where: { $0.id == id }), let l = lifecycle.live.live(sessionID: id) else {
                progress(EffortItem(id: id, title: String(id.prefix(8)), state: .stopped, outcome: .skipped, detail: L("the session is not running")))
                continue
            }
            settleEffort(&item, l, level: level ?? item.previous, now: now, resetsAt: resetsAt, localOK: localOK)
            AgtLog.shared.info("effort \(id.prefix(8)) : \(item.effort ?? "?"), \(item.outcome?.rawValue ?? "?") \(item.detail ?? "")")
            progress(item)
        }
    }

    func settleEffort(_ item: inout EffortItem, _ l: LiveSession, level: String?, now: Bool, resetsAt: Int64?, localOK: Bool) {
        func leave(_ o: EffortOutcome, _ why: String?) { item.outcome = o; item.detail = why }
        guard let level else { return leave(.skipped, L("its effort was not lowered from here")) }
        guard item.effort != level else { return leave(.already, nil) }
        guard let tty = l.tty else { return leave(.skipped, L("no tab shows this session")) }
        guard lifecycle.iterm.isRunning else { return leave(.skipped, L("only possible in iTerm")) }
        func script(_ s: String) throws -> String {
            let o = try lifecycle.perform(s, ask: false, localOK: localOK)
            guard o.ran, let out = o.output, out != "absent" else { throw AgtError.refused(L("no iTerm tab shows this session")) }
            return out
        }
        let keys = EffortSwitch(read: { try script(Scripts.screen(tty: tty)) }, send: { _ = try script(Scripts.type(tty: tty, keys: $0)) })
        do {
            let draft = try keys.apply(level)
            let at = nowMs(), before = item.effort, id = item.id
            rewriteEffortRecords { all in
                let old = all.first { $0.session == id && $0.pid == l.entry.pid }
                var r = Self.effortRecord(after: old, from: before, to: level, at: at, pid: l.entry.pid, profileID: l.profileID, resetsAt: resetsAt)
                r?.session = id
                return all.filter { $0.session != id } + (r.map { [$0] } ?? [])
            }
            item.effort = level
            // Asked again now: a turn that ended meanwhile must not be started anew.
            _ = lifecycle.live.refreshNow()
            guard let s = lifecycle.live.live(sessionID: id)?.entry.status, !Self.turnIsOver(s) else { return leave(.changed, nil) }
            if now, !draft, try keys.say(Self.carryOn) { leave(.changedNow, nil) } else { leave(.changedAfterTurn, nil) }
        } catch let f as EffortSwitch.Failure {
            switch f {
            case .noPrompt: leave(.skipped, L("its prompt is not on screen (question, menu or scrolled back): left as it is"))
            case .mixedInput: leave(.skipped, L("text was being typed in its prompt: left as it is"))
            case .noSlider, .notConfirmed: leave(.failed, L("Claude Code did not confirm the change: left as it is"))
            case .notOffered: leave(.skipped, L("this level cannot be set for this session alone: other model, or Claude Code to update"))
            }
        } catch let e as AgtError { leave(.failed, e.message) } catch { leave(.failed, "\(error)") }
    }

    /// Lowered sessions whose quota has reset since, each offered once: still open, still on the lowered level.
    public func effortToOffer(now: Int64 = nowMs()) -> [EffortItem] {
        let due = Set(effortRecords().filter { $0.offered != true && ($0.resetsAt ?? .max) <= now }.map(\.session))
        guard !due.isEmpty else { return [] }
        let items = effortPlan().filter { due.contains($0.id) && $0.previous != nil }
        rewriteEffortRecords { $0.map { var r = $0; if due.contains(r.session) { r.offered = true }; return r } }
        return items
    }
}
