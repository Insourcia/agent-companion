import AgtCore
import AgtLive
import Foundation

/// Permission requests held open by `agco hook permission` (`PermissionAsk`), answered from the app. In memory
/// only: a daemon restart forgets them, and their hooks then leave the request to the terminal.
final class PermissionAsks: @unchecked Sendable {
    private let lock = NSLock()
    private var asks: [String: PermissionAsk] = [:]
    /// "allow", "deny" or "cancelled", until the hook has read it.
    private var decisions: [String: String] = [:]

    func open(_ a: PermissionAsk) { lock.withLock { asks[a.id] = a } }

    /// Records the app's answer. False when the request is no longer pending (answered in the terminal, expired).
    func decide(_ id: String, _ decision: String) -> PermissionAsk? {
        lock.withLock {
            guard let a = asks.removeValue(forKey: id) else { return nil }
            decisions[id] = decision
            return a
        }
    }

    /// The decision for the hook: nil while pending, "unknown" when the daemon has never heard of it (restart).
    func poll(_ id: String) -> String? {
        lock.withLock {
            if let d = decisions.removeValue(forKey: id) { return d }
            return asks[id] == nil ? "unknown" : nil
        }
    }

    /// Requests of sessions that moved on: the hook stops waiting, the app removes the notification.
    @discardableResult
    func cancel(where test: (PermissionAsk) -> Bool) -> [PermissionAsk] {
        lock.withLock {
            let gone = asks.values.filter(test)
            for a in gone { asks[a.id] = nil; decisions[a.id] = "cancelled" }
            return gone
        }
    }

    var pending: [PermissionAsk] { lock.withLock { asks.values.sorted { $0.createdAt < $1.createdAt } } }
    func has(session: String) -> Bool { lock.withLock { asks.values.contains { $0.sessionID == session } } }
}

extension Services {
    static let permissionAsks = PermissionAsks()

    /// A request is over once the session is visibly elsewhere: its registry entry changed after the request
    /// and no longer says it is waiting (answered in the terminal), or the process is gone.
    static func sweepPermissionAsks(_ d: Daemon, now: Int64 = nowMs()) {
        let live = Services.live
        let gone = permissionAsks.cancel { a in
            guard now - a.createdAt > 3_000 else { return false }
            guard let l = live?.live(sessionID: a.sessionID) else { return live != nil }
            return (l.entry.statusUpdatedAt ?? 0) > a.createdAt + 1_500 && l.entry.waitingFor == nil
        }
        if !gone.isEmpty {
            AgtLog.shared.info("permission : \(gone.count) demande(s) réglée(s) dans le terminal")
            d.server.notifyChanged(["permission_asks"])
        }
    }

    static func registerPermissionMethods(_ d: Daemon) {
        let s = d.server
        s.register("permission.open") { p in
            guard let sid = p?["session_id"]?.stringValue, !sid.isEmpty, let tool = p?["tool"]?.stringValue else {
                throw AgtError.invalid(L("unreadable permission request"))
            }
            let a = PermissionAsk(id: UUID().uuidString, sessionID: sid, tool: tool,
                                  summary: p?["summary"]?.stringValue ?? tool, createdAt: nowMs())
            // A new request from the same session replaces an older one it left behind.
            permissionAsks.cancel { $0.sessionID == sid }
            permissionAsks.open(a)
            d.server.notifyChanged(["permission_asks"])
            hookQueue.async { notifyPermission(d, a) }
            return ["id": .string(a.id)]
        }
        s.register("permission.poll") { p in
            guard let id = p?["id"]?.stringValue else { throw AgtError.invalid(L("id expected")) }
            sweepPermissionAsks(d)
            return ["decision": permissionAsks.poll(id).map(JSONValue.string) ?? .null]
        }
        s.register("permission.cancel") { p in
            guard let id = p?["id"]?.stringValue else { throw AgtError.invalid(L("id expected")) }
            if !permissionAsks.cancel(where: { $0.id == id }).isEmpty { d.server.notifyChanged(["permission_asks"]) }
            return ["ok": true]
        }
        s.register("permission.decide") { p in
            guard let id = p?["id"]?.stringValue, let b = p?["behavior"]?.stringValue, b == "allow" || b == "deny" else {
                throw AgtError.invalid(L("id and behavior (allow or deny) expected"))
            }
            guard let a = permissionAsks.decide(id, b) else {
                throw AgtError.invalid(L("this request was already answered in the terminal"))
            }
            AgtLog.shared.info("permission : \(b) depuis l'app pour \(a.sessionID.prefix(8)) (\(a.tool))")
            d.server.notifyChanged(["permission_asks"])
            return ["ok": true]
        }
        s.register("permission.list") { _ in
            sweepPermissionAsks(d)
            return try JSONValue.from(permissionAsks.pending)
        }
    }

    /// The notification with Allow and Deny. Same rules as the other session notifications: the "Permission or
    /// question waiting" setting, and nothing while the session's tab is in front (its dialog is right there).
    static func notifyPermission(_ d: Daemon, _ a: PermissionAsk) {
        guard d.setting(HookNotice.Category.permission.settingKey, as: Bool.self) ?? HookNotice.Category.permission.defaultOn else { return }
        let tty = Services.live?.live(sessionID: a.sessionID)?.shownTTY
        if tty != nil, tty == Services.live?.frontTTY() { return }
        guard d.server.hasSubscribers else { return }
        let name = (try? d.db.read { try Queries.summary($0, id: a.sessionID)?.title }) ?? nil
        let session = name ?? String(a.sessionID.prefix(8))
        d.server.broadcast(AgtEvent(event: "notify", data: [
            "title": .string(L(format: "%@ asks to use %@", session, a.tool)), "body": .string(a.summary),
            "session": .string(a.sessionID), "action": "permission", "ask": .string(a.id)]))
    }
}
