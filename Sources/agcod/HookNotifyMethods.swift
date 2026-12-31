import AgtCore
import AgtLive
import Foundation
import GRDB

/// Sorted notifications from the hooks (`HookNotice`): permission or question, turn finished with no background
/// task, idle reminder; nothing if the session's tab is in the foreground. A click brings up the tab
/// (`action` "focus", handled by the app as "Aller à l'onglet").
extension Services {
    static func notifyHook(_ d: Daemon, _ e: HookEvent, _ outcome: HookState.Outcome, _ state: HookState) {
        let enabled = { (c: HookNotice.Category) in d.setting(c.settingKey, as: Bool.self) ?? c.defaultOn }
        // Category regardless of the foreground: the script reading it only runs if it is enabled.
        guard HookNotice.decide(outcome, enabled: enabled, tabFrontmost: false) != nil else { return }
        let tty = Services.live?.live(sessionID: e.sessionID)?.shownTTY
        let front = tty == nil ? nil : Services.live?.frontTTY()
        let frontmost = tty != nil && tty == front
        if frontmost, case .turnEnded = outcome {
            // End of turn seen as it arrives: it is not "unread".
            _ = try? d.db.write { db in
                try db.execute(sql: "UPDATE session_hooks SET focused_at=? WHERE session_id=?", arguments: [nowMs(), e.sessionID])
            }
            d.server.notifyChanged(["session_hooks"])
        }
        guard let cat = HookNotice.decide(outcome, enabled: enabled, tabFrontmost: frontmost) else { return }
        let name = (try? d.db.read { try Queries.summary($0, id: e.sessionID)?.title }) ?? nil
        let session = name ?? String(e.sessionID.prefix(8))
        let title: String
        switch cat {
        case .permission: title = L(format: "Waiting for you: %@", session)
        case .turn: title = L(format: "Turn finished: %@", session)
        case .idle: title = L(format: "Still waiting: %@", session)
        }
        let body = HookNotice.body(cat, outcome: outcome, state: state, event: e)
        AgtLog.shared.info("hook \(e.event) : notification « \(cat.rawValue) » pour \(e.sessionID.prefix(8))")
        // The app already shows this request with Allow and Deny (`notifyPermission`): only the phone gets this one.
        let app = !(cat == .permission && permissionAsks.has(session: e.sessionID))
        notifySession(d, title: title, body: body, session: e.sessionID, category: cat.rawValue, app: app)
    }

    /// Notification about a live session: a click brings up its tab. One per session and category in the app (the
    /// next one replaces the previous one).
    static func notifySession(_ d: Daemon, title: String, body: String, session: String, category: String, app: Bool = true) {
        mirrorToPhone(.attention, title: title, body: body)
        guard app else { return }
        if d.server.hasSubscribers {
            d.server.broadcast(AgtEvent(event: "notify", data: ["title": .string(title), "body": .string(body), "session": .string(session),
                                                               "action": "focus", "category": .string(category)]))
        } else {
            // Without the app to show it (and answer it with a click): plain notification.
            let script = "display notification \(Scripts.q(body)) with title \(Scripts.q(title))"
            DispatchQueue.global().async { _ = try? Services.live?.iterm?.run(script) }
        }
    }
}
