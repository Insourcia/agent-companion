import AgtCore
import AgtLive
import Foundation

/// Restarting open sessions in place, so they pick up a new Claude Code version or a new model: each session finishes
/// its turn, stops, then resumes with `claude --resume` in its own tab, on the same profile. Same steps as the profile
/// move (`switchOne`) without the copy.
extension Transfer {
    public struct RestartItem: Codable, Sendable, Equatable {
        public var id: String
        public var title: String
        public var state: SwitchState
        /// Claude Code version the session process runs (`sessions/<pid>.json`).
        public var version: String?
        /// Runs an older Claude Code than the one installed.
        public var outdated: Bool
        public var caution: String?
        public var outcome: SwitchOutcome?
        public var detail: String?
    }

    /// Model aliases and names `--model` accepts: letters, digits, dots, dashes, underscores and the `[1m]` suffix.
    public static func isModelArgument(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 80 && s.allSatisfy { $0.isLetter || $0.isNumber || "._-[]".contains($0) }
    }

    /// "2.1.353" < "2.1.354", component by component; nil when either is not a version.
    public static func isOlder(_ a: String, than b: String) -> Bool? {
        let pa = a.split(separator: ".").map { Int($0) }, pb = b.split(separator: ".").map { Int($0) }
        guard !pa.isEmpty, !pb.isEmpty, !pa.contains(nil), !pb.contains(nil) else { return nil }
        for (x, y) in zip(pa, pb) where x != y { return x! < y! }
        return pa.count < pb.count
    }

    /// Open Claude Code sessions, the outdated first, then the most recent.
    public func restartPlan(installed: String) -> [RestartItem] {
        let table = Processes.all()
        let live = lifecycle.live.refreshNow().filter { !OpenCode.isSessionID($0.entry.sessionId) }
        let items = live.map { l -> RestartItem in
            let id = l.entry.sessionId
            let title = (try? lifecycle.target(id).title) ?? l.entry.name ?? String(id.prefix(8))
            let v = l.entry.version
            var item = RestartItem(id: id, title: title, state: Self.turnIsOver(l.entry.status) || l.entry.status == nil ? .idle : .busy,
                                   version: v, outdated: v.flatMap { Self.isOlder($0, than: installed) } ?? false)
            item.caution = Self.backgroundCaution(l, table)
            return item
        }
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
            .sorted { ($0.outdated ? 0 : 1, $0.title) < ($1.outdated ? 0 : 1, $1.title) }
    }

    /// Restarts the sessions; busy ones once their turn ends (15 min at most), in parallel. `model`, when given, is
    /// passed to `--model` on resume.
    public func restartSessions(_ ids: [String], model: String?, localOK: Bool, progress: @escaping @Sendable (RestartItem) -> Void) {
        let plan = restartPlan(installed: "")
        let items = ids.map { id in plan.first { $0.id == id }
            ?? RestartItem(id: id, title: id, state: .stopped, outdated: false, outcome: .skipped, detail: L("the session is not running")) }
        let group = DispatchGroup()
        for item in items where item.outcome == nil && item.state == .busy {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                progress(self.restartOne(item, model: model, localOK: localOK))
                group.leave()
            }
        }
        for item in items where item.state != .busy || item.outcome != nil {
            progress(item.outcome != nil ? item : restartOne(item, model: model, localOK: localOK))
        }
        group.wait()
    }

    /// Restarts one session at rest in its own tab, so that it gets the watch it lost (`open_items.work`). Refused when
    /// that would stop a command it left running, or when no tab shows it.
    public func restartAtRest(_ id: String, localOK: Bool) throws -> SwitchOutcome {
        guard let l = lifecycle.live.live(sessionID: id) else { throw AgtError.refused(L("the session is not running")) }
        guard l.tty != nil else { throw AgtError.refused(L("no tab shows this session")) }
        if let why = Self.backgroundCaution(l, Processes.all()) { throw AgtError.refused(why) }
        let title = (try? lifecycle.target(id).title) ?? l.entry.name ?? String(id.prefix(8))
        let r = restartOne(RestartItem(id: id, title: title, state: .idle, version: l.entry.version, outdated: false), model: nil, localOK: localOK)
        guard let o = r.outcome, o == .relaunched || o == .readyInTab else {
            throw AgtError.refused(r.detail ?? L("the session could not be reopened"))
        }
        return o
    }

    func restartOne(_ item: RestartItem, model: String?, localOK: Bool) -> RestartItem {
        var r = item
        do {
            _ = lifecycle.live.refreshNow()
            guard let l = lifecycle.live.live(sessionID: item.id) else {
                r.outcome = .skipped; r.detail = L("the session is not running")
                return r
            }
            if let why = blockedAfterTurn(l, warned: item.caution != nil) {
                r.outcome = .skipped; r.detail = why
                AgtLog.shared.info("restart \(item.id.prefix(8)) : skipped, \(why)")
                return r
            }
            guard lifecycle.stopping.join(item.id) == nil else {
                r.outcome = .skipped; r.detail = L("already being put to sleep")
                return r
            }
            var h: Lifecycle.Halted
            do {
                defer { lifecycle.stopping.end(item.id) }
                h = try lifecycle.halt(l, note: L("restarted"), reason: .manual, requireIdle: true, allowBackground: item.caution != nil)
            }
            h.resume = Lifecycle.resume(h.resume, model: model)
            if relaunchInTab(h, command: h.resume, localOK: localOK) {
                lifecycle.clearSleep([item.id])
                r.outcome = .relaunched
            } else {
                // The session waits in its tab: whatever wakes it up starts it on the model asked for.
                if model != nil { keepResume(item.id, h.resume) }
                _ = lifecycle.finishTab(h, localOK: localOK)
                r.outcome = .readyInTab
            }
        } catch let e as AgtError {
            r.outcome = .failed; r.detail = e.message
        } catch {
            r.outcome = .failed; r.detail = "\(error)"
        }
        AgtLog.shared.info("restart \(item.id.prefix(8)) : \(r.outcome?.rawValue ?? "?") \(r.detail ?? "")")
        return r
    }

    /// Resume command of a session already recorded as asleep.
    func keepResume(_ id: String, _ command: String) {
        _ = try? lifecycle.db.write { db in
            try db.execute(sql: "UPDATE sleep_states SET resume_command=? WHERE session_id=?", arguments: [command, id])
        }
    }
}
