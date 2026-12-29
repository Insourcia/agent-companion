import AgtCore
import AgtLifecycle
import AgtLive
import AgtTools
import Foundation
import GRDB

/// “Work through these”, next to the open items of a session: the request waits in the session's queue, its watch
/// (`agco hook rewake`) turns it into a turn as soon as the session is at rest. A closed or sleeping session is reopened,
/// and so is, with `reopen`, one that no longer has a watch.
extension Services {
    /// Text of the request with the list as it is now; nil when nothing is left to do, or outside an app bundle.
    static func openItemsText(_ d: Daemon, session id: String) -> String? {
        guard let dir = BundledSkill.openItems.source(appBundle: d.app?.path),
              let skill = try? String(contentsOf: dir.appendingPathComponent("SKILL.md"), encoding: .utf8),
              let (points, readAt) = try? d.db.read({ (try Queries.openPoints($0, session: id), try Queries.openPointsReadAt($0, session: id)) }),
              points.contains(where: { !$0.done }) else { return nil }
        return OpenItems.request(skill: skill, listing: OpenItems.listing(points, readAt: readAt))
    }

    /// Neither in a turn nor in front of a question or a permission request.
    static func atRest(_ l: LiveSession) -> Bool { l.entry.status != "busy" && l.entry.status != "waiting" }

    /// The queue as the session takes it: the request gets its text, or goes away when everything was checked meanwhile.
    static func withOpenItems(_ d: Daemon, session sid: String, _ pending: [RoomInbox.Pending]) -> [RoomInbox.Pending] {
        guard pending.contains(where: { $0.source == RoomInbox.openItemsSource }) else { return pending }
        guard let text = openItemsText(d, session: sid) else {
            _ = try? d.db.write { try OpenItems.cancel($0, session: sid) }
            d.server.notifyChanged(["room_inbox"])
            return pending.filter { $0.source != RoomInbox.openItemsSource }
        }
        return pending.map { p in
            var p = p
            if p.source == RoomInbox.openItemsSource { p.text = text }
            return p
        }
    }

    static func workOpenItems(_ d: Daemon, session id: String, ask: Bool, reopen: Bool, localOK: Bool) throws -> JSONValue {
        guard openItemsText(d, session: id) != nil else { throw AgtError.refused(L("nothing left to do in this session's list")) }
        _ = live.refreshNow()
        let running = live.live(sessionID: id)
        let dir = try running?.configDir ?? lifecycle.target(id).configDir
        guard !HookInstaller.missing(configDir: dir).contains("SessionStart (rewake)") else {
            throw AgtError.refused(L("this session's profile does not have the Agent Companion hooks: type /open-items in the session instead"))
        }
        // At rest without a watch (opened before the hooks were installed, or killed since): the request would wait for
        // nothing. Reopened in its tab, the session starts one. At work, the end of the turn does.
        let deaf = running.map { r in atRest(r) && !busWatchers.active().contains(where: { $0.session == id }) } ?? false
        guard !deaf || reopen else {
            throw AgtError.refused(L("this session is not listening to Agent Companion: type /open-items in its tab instead"))
        }
        try d.db.write { try OpenItems.ask($0, session: id) }
        d.server.notifyChanged(["room_inbox"])
        AgtLog.shared.info("open items: asked \(id.prefix(8)) to work through its list (\(running.map { deaf ? "not listening" : atRest($0) ? "at rest" : "at work" } ?? "closed"))")
        if let running, !deaf { return ["session": .string(id), "queued": .bool(!atRest(running))] }
        do {
            if deaf {
                let o = try transfer.restartAtRest(id, localOK: localOK)
                return ["session": .string(id), "queued": false, "action": .string(o == .relaunched ? "restarted" : o.rawValue)]
            }
            let r = try lifecycle.wake(id, ask: ask, localOK: localOK)
            var o = outcome(r.outcome); o["action"] = .string(r.action); o["session"] = .string(id); o["queued"] = false
            if let c = r.command { o["command"] = .string(c) }
            return .object(o)
        } catch {
            _ = try? d.db.write { try OpenItems.cancel($0, session: id) }
            d.server.notifyChanged(["room_inbox"])
            throw error
        }
    }

    static func registerOpenItemsMethods(_ d: Daemon) {
        d.server.register("open_items.work") { p in
            let id = try d.resolveSession(try ids(p)[0])
            return try workOpenItems(d, session: id, ask: p?["ask"]?.boolValue ?? false,
                                     reopen: p?["reopen"]?.boolValue ?? false, localOK: p?["local_ok"]?.boolValue ?? false)
        }
        d.server.register("open_items.cancel") { p in
            let id = try d.resolveSession(try ids(p)[0])
            let done = try d.db.write { try OpenItems.cancel($0, session: id) }
            d.server.notifyChanged(["room_inbox"])
            return ["session": .string(id), "cancelled": .bool(done)]
        }
    }
}
