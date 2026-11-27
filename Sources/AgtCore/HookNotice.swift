import Foundation

/// Notifications triées venues des hooks (point 4) : une permission ou une question, un tour fini sans tâche de
/// fond, un rappel d'inactivité. Rien quand l'onglet de la session est déjà sous les yeux.
public enum HookNotice {
    public enum Category: String, Codable, Sendable, CaseIterable {
        case permission, turn = "tour", idle = "inactivite"
        public var settingKey: String { "notifications.hooks.\(rawValue)" }
        /// Rappel d'inactivité coupé d'office : Claude Code en envoie déjà un, et il double la fin de tour.
        public var defaultOn: Bool { self != .idle }
    }

    public static func decide(_ o: HookState.Outcome, enabled: (Category) -> Bool, tabFrontmost: Bool) -> Category? {
        let c: Category
        switch o {
        case .waiting: c = .permission
        case .turnEnded(let bg) where bg == 0: c = .turn
        case .idleReminder: c = .idle
        default: return nil
        }
        guard enabled(c), !tabFrontmost else { return nil }
        return c
    }

    /// Corps de la notification.
    public static func body(_ c: Category, outcome: HookState.Outcome, state: HookState, event: HookEvent) -> String {
        switch c {
        case .permission:
            if case .waiting(let w) = outcome { return event.message.map { oneLine($0, max: 200) } ?? Waiting.label(w) }
            return Waiting.label("input needed")
        case .turn:
            return state.lastMessage.map { oneLine($0, max: 200) } ?? L("Tour terminé")
        case .idle:
            return event.message.map { oneLine($0, max: 200) } ?? L("Attend ta réponse")
        }
    }
}
