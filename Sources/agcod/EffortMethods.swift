import AgtCore
import AgtLifecycle
import Foundation

/// Changing the effort of several open sessions (`Transfer.changeEffort`): the plan, then the run in the background,
/// followed with `sessions.effort_status`. Once the quota that was running out has reset, the old levels are offered back.
extension Services {
    static let effortRun = SwitchRun()

    static func registerEffortMethods(_ d: Daemon) {
        d.server.register("sessions.effort_plan") { p in
            let profile = try p?["profile"]?.stringValue.map { try transfer.profile($0).id }
            return ["items": try JSONValue.from(transfer.effortPlan(profile: profile))]
        }

        // `level`, or `restore` to put back the level each session had. `now`: also for the turns in progress.
        d.server.register("sessions.effort") { p in
            let ids = try (p?["ids"]?.stringArray ?? []).map { try d.resolveSession($0) }
            guard !ids.isEmpty else { throw AgtError.invalid(L("no session chosen")) }
            let restore = p?["restore"]?.boolValue ?? false
            let level = p?["level"]?.stringValue
            if !restore, EffortLevel.rank(level) < 0 {
                throw AgtError.invalid(L(format: "effort expected: %@", EffortLevel.order.joined(separator: ", ")))
            }
            var busy = false
            effortRun.set { s in
                busy = s["running"]?.boolValue == true
                guard !busy else { return }
                s = ["running": true, "total": .int(Int64(ids.count)), "items": .array([])]
            }
            guard !busy else { throw AgtError.refused(L("a change of effort is already in progress")) }
            let now = p?["now"]?.boolValue ?? false, resetsAt = p?["resets_at"]?.intValue, localOK = p?["local_ok"]?.boolValue ?? false
            DispatchQueue.global(qos: .userInitiated).async {
                transfer.changeEffort(ids, level: restore ? nil : level, now: now, resetsAt: resetsAt, localOK: localOK) { item in
                    effortRun.set { s in
                        s["items"] = .array((s["items"]?.arrayValue ?? []) + [(try? JSONValue.from(item)) ?? .null])
                    }
                    d.server.notifyChanged(["effort"])
                }
                effortRun.set { $0["running"] = false }
                d.server.notifyChanged(["effort", "sessions"])
            }
            return ["started": .int(Int64(ids.count))]
        }

        d.server.register("sessions.effort_status") { _ in effortRun.snapshot }
    }

    /// Every 30 s: the quota has reset, some sessions are still on the level they were lowered to.
    static func offerEffortBack(_ d: Daemon) {
        let items = transfer.effortToOffer()
        guard let first = items.first else { return }
        let title = L("Quota reset: put the effort back?")
        let body = items.count == 1 ? L(format: "%@ is still on %@ effort.", first.title, first.effort ?? "")
            : L(format: "%lld sessions are still on a lowered effort.", items.count)
        AgtLog.shared.info("effort : retour proposé pour \(items.count) session(s)")
        guard d.server.hasSubscribers else { return lifecycle.onNotify(title, body, nil) }
        let profile = transfer.effortRecords().first { $0.session == first.id }?.profileID
        d.server.broadcast(AgtEvent(event: "notify", data: ["title": .string(title), "body": .string(body), "action": "effort",
                                                           "profile": .int(profile ?? 0)]))
    }
}
