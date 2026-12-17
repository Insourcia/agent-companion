import Foundation

/// Filtered notifications from the hooks (item 4): a permission or a question, a turn finished without background
/// tasks, an idle reminder. Nothing when the session's tab is already in view.
public enum HookNotice {
    public enum Category: String, Codable, Sendable, CaseIterable {
        case permission, turn = "tour", idle = "inactivite"
        public var settingKey: String { "notifications.hooks.\(rawValue)" }
        /// Idle reminder turned off by default: Claude Code already sends one, and it duplicates the end of turn.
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

    /// Notification body.
    public static func body(_ c: Category, outcome: HookState.Outcome, state: HookState, event: HookEvent) -> String {
        switch c {
        case .permission:
            if case .waiting(let w) = outcome {
                // A message the session handled but may not answer: who is waiting, then what the session made of it.
                if Waiting.isBusReply(w), let m = state.lastMessage { return L(format: "%@: %@", Waiting.label(w), oneLine(m, max: 200)) }
                return event.message.map { oneLine($0, max: 200) } ?? Waiting.label(w)
            }
            return Waiting.label("input needed")
        case .turn:
            return state.lastMessage.map { oneLine($0, max: 200) } ?? L("Turn finished")
        case .idle:
            return event.message.map { oneLine($0, max: 200) } ?? L("Waiting for your reply")
        }
    }
}
