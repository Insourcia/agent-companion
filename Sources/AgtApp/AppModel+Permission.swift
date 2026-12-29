import AgtCore
import Foundation
import UserNotifications

/// Permission requests a session waits on, answerable from the app (`PermissionAsk`, `agco hook permission`).
extension AppModel {
    func refreshPermissionAsks() {
        Task {
            guard daemonConnected, let r = try? await client.call("permission.list"),
                  let asks = try? r.decode([PermissionAsk].self) else { return }
            let bySession = Dictionary(asks.map { ($0.sessionID, $0) }, uniquingKeysWith: { _, b in b })
            // Answered elsewhere (terminal, another click): its notification goes away.
            let gone = permissionAsks.values.filter { old in !asks.contains { $0.id == old.id } }.map { "perm.\($0.id)" }
            if !gone.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: gone) }
            if bySession != permissionAsks { permissionAsks = bySession }
        }
    }

    /// Allow or Deny, from a notification or the buttons next to a waiting session.
    func decidePermission(_ ask: PermissionAsk, allow: Bool) {
        Task {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["perm.\(ask.id)"])
            permissionAsks[ask.sessionID] = nil
            _ = await act("permission.decide", ["id": .string(ask.id), "behavior": .string(allow ? "allow" : "deny")])
            refreshPermissionAsks()
        }
    }

    func decidePermission(id: String, allow: Bool) {
        if let a = permissionAsks.values.first(where: { $0.id == id }) { decidePermission(a, allow: allow); return }
        // Not loaded yet (the notification came before the list): the daemon still knows it.
        Task {
            _ = await act("permission.decide", ["id": .string(id), "behavior": .string(allow ? "allow" : "deny")])
            refreshPermissionAsks()
        }
    }
}
