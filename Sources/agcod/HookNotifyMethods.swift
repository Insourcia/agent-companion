import AgtCore
import AgtLive
import Foundation
import GRDB

/// Notifications triées venues des hooks (`HookNotice`) : permission ou question, tour fini sans tâche de
/// fond, rappel d'inactivité ; rien si l'onglet de la session est au premier plan. Un clic amène l'onglet
/// (`action` « focus », traité par l'app comme « Aller à l'onglet »).
extension Services {
    static func notifyHook(_ d: Daemon, _ e: HookEvent, _ outcome: HookState.Outcome, _ state: HookState) {
        let enabled = { (c: HookNotice.Category) in d.setting(c.settingKey, as: Bool.self) ?? c.defaultOn }
        // Catégorie sans tenir compte du premier plan : le script qui le lit ne part que si elle est active.
        guard HookNotice.decide(outcome, enabled: enabled, tabFrontmost: false) != nil else { return }
        let tty = Services.live?.live(sessionID: e.sessionID)?.tty
        let front = tty == nil ? nil : Services.live?.frontTTY()
        let frontmost = tty != nil && tty == front
        if frontmost, case .turnEnded = outcome {
            // Fin de tour vue au moment où elle arrive : elle n'est pas « non lue ».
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
        case .permission: title = L(format: "Attend une réponse : %@", session)
        case .turn: title = L(format: "Tour fini : %@", session)
        case .idle: title = L(format: "Toujours en attente : %@", session)
        }
        let body = HookNotice.body(cat, outcome: outcome, state: state, event: e)
        AgtLog.shared.info("hook \(e.event) : notification « \(cat.rawValue) » pour \(e.sessionID.prefix(8))")
        if d.server.hasSubscribers {
            d.server.broadcast(AgtEvent(event: "notify", data: ["title": .string(title), "body": .string(body), "session": .string(e.sessionID),
                                                               "action": "focus", "category": .string(cat.rawValue)]))
        } else {
            // Sans l'app pour l'afficher (et y répondre d'un clic) : notification simple.
            let script = "display notification \(Scripts.q(body)) with title \(Scripts.q(title))"
            DispatchQueue.global().async { _ = try? Services.live?.iterm?.run(script) }
        }
    }
}
