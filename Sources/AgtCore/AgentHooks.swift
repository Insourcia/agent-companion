import Foundation
import GRDB

/// Hooks de Claude Code vers le démon (`agco hook <événement>`). Le registre `sessions/<pid>.json` dit déjà qu'une session attend (écart 94), mais il n'est relu que
/// toutes les 5 s et ne dit ni la fin d'un tour, ni les tâches de fond, ni le blocage par le quota. Les hooks le
/// disent au moment où ça arrive. Ils ne remplacent pas le registre : ils le complètent, et le registre l'emporte
/// dès qu'il a changé après eux.
public enum AgentHooks {
    /// Événements suivis, dans l'ordre du bloc installé.
    public static let events = ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Notification", "Stop", "StopFailure"]
    /// Outils qui posent une question à l'utilisateur : en mode bypass, aucune Notification `permission_prompt`
    /// n'arrive, et leur PreToolUse est le seul signal que la session attend.
    public static let questionTools = ["AskUserQuestion", "ExitPlanMode"]
    /// Délai d'un appel au démon depuis un hook : au-delà, le hook abandonne en silence.
    public static let callTimeout: TimeInterval = 0.3
}

/// Ce qu'un hook transmet au démon : les champs utiles de l'entrée du hook, rien de plus. Le texte du prompt
/// et les arguments des outils restent dans le processus du hook.
public struct HookEvent: Codable, Sendable, Equatable {
    public var event: String
    public var sessionID: String
    public var cwd: String?
    public var permissionMode: String?
    /// Notification : `permission_prompt`, `idle_prompt`, `elicitation_dialog`, `auth_success`…
    public var notificationType: String?
    public var message: String?
    public var title: String?
    /// Stop : texte de la dernière réponse, coupé à 400 caractères (pour la notification de fin de tour).
    public var lastMessage: String?
    /// Stop : tâches de fond encore en cours (`background_tasks`), une ligne courte par tâche.
    public var backgroundTasks: [String]?
    /// Stop : réveils programmés de la session (`session_crons`).
    public var sessionCrons: Int?
    /// StopFailure : `rate_limit`, `server_error`, `authentication_failed`…
    public var error: String?
    public var errorDetails: String?
    /// SessionStart : `startup`, `resume`, `clear`, `compact`, `fork`.
    public var source: String?
    /// PreToolUse, PostToolUse.
    public var toolName: String?

    enum CodingKeys: String, CodingKey {
        case event, sessionID = "session_id", cwd, permissionMode = "permission_mode", notificationType = "notification_type",
             message, title, lastMessage = "last_message", backgroundTasks = "background_tasks", sessionCrons = "session_crons",
             error, errorDetails = "error_details", source, toolName = "tool_name"
    }

    public init(event: String, sessionID: String) { self.event = event; self.sessionID = sessionID }

    /// Lit l'entrée JSON d'un hook (stdin). `event` vient de la ligne de commande ; `hook_event_name` l'emporte
    /// s'il est présent. nil : entrée illisible ou sans `session_id`.
    public static func parse(event: String, input: Data) -> HookEvent? {
        guard let o = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any],
              let sid = o["session_id"] as? String, !sid.isEmpty else { return nil }
        func str(_ k: String, max: Int = 400) -> String? {
            guard let s = o[k] as? String, !s.isEmpty else { return nil }
            return s.count > max ? String(s.prefix(max - 1)) + "…" : s
        }
        var e = HookEvent(event: (o["hook_event_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? event, sessionID: sid)
        e.cwd = str("cwd", max: 4096)
        e.permissionMode = str("permission_mode")
        e.notificationType = str("notification_type")
        e.message = str("message")
        e.title = str("title")
        e.lastMessage = str("last_assistant_message")
        if let tasks = o["background_tasks"] as? [[String: Any]] {
            e.backgroundTasks = tasks.prefix(20).map { t in
                let kind = (t["type"] as? String) ?? "tâche"
                let what = (t["description"] as? String) ?? (t["command"] as? String) ?? (t["name"] as? String) ?? ""
                return oneLine(what.isEmpty ? kind : "\(kind) : \(what)", max: 120)
            }
        }
        if let crons = o["session_crons"] as? [Any] { e.sessionCrons = crons.count }
        e.error = str("error")
        e.errorDetails = str("error_details")
        e.source = str("source")
        e.toolName = str("tool_name")
        return e
    }
}

/// Ce que les hooks ont appris d'une session (table `session_hooks`). Les instants sont en ms.
public struct HookState: Codable, Sendable, Hashable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "session_hooks"
    public var sessionID: String
    public var configDir: String?
    public var pid: Int64?
    /// Même valeur que `waitingFor` du registre : `permission prompt`, `input needed`, `dialog open`.
    public var waitingFor: String?
    public var waitingAt: Int64?
    public var promptAt: Int64?
    public var stopAt: Int64?
    /// Tâches de fond annoncées par le dernier Stop (0 s'il n'y en avait pas).
    public var backgroundTasks: Int = 0
    public var backgroundDesc: String?
    public var lastMessage: String?
    /// Échec du dernier tour (StopFailure) : `rate_limit`… ; effacé par le prompt suivant.
    public var failure: String?
    public var failureAt: Int64?
    /// Dernier passage connu de l'onglet au premier plan (vu par le démon, ou un prompt tapé dedans).
    public var focusedAt: Int64?
    public var updatedAt: Int64 = 0

    enum CodingKeys: String, CodingKey, ColumnExpression {
        case sessionID = "session_id", configDir = "config_dir", pid, waitingFor = "waiting_for", waitingAt = "waiting_at",
             promptAt = "prompt_at", stopAt = "stop_at", backgroundTasks = "background_tasks", backgroundDesc = "background_desc",
             lastMessage = "last_message", failure, failureAt = "failure_at", focusedAt = "focused_at", updatedAt = "updated_at"
    }

    public init(sessionID: String) { self.sessionID = sessionID }

    /// Ce qu'un événement change à l'état, et ce qu'il signale (pour la notification).
    public enum Outcome: Equatable, Sendable {
        case none
        case waiting(String)
        case cleared
        case turnEnded(background: Int)
        case idleReminder
        case failed(String)
        case started(String)
    }

    /// Applique un événement. Fonction pure : la persistance et les notifications sont à l'appelant.
    @discardableResult
    public mutating func apply(_ e: HookEvent, now: Int64) -> Outcome {
        updatedAt = now
        switch e.event {
        case "Notification":
            switch e.notificationType {
            case "permission_prompt": return wait("permission prompt", now)
            case "elicitation_dialog": return wait("dialog open", now)
            // Le rappel d'inactivité (60 s sans réponse après un tour) ne fait pas une attente : sinon toute session
            // finie passerait dans le bandeau « attendent ta réponse » au bout d'une minute.
            case "idle_prompt": return .idleReminder
            default: return .none
            }
        case "PreToolUse":
            guard let t = e.toolName, AgentHooks.questionTools.contains(t) else { return .none }
            return wait("input needed", now)
        case "PostToolUse":
            return clearWaiting() ? .cleared : .none
        case "UserPromptSubmit":
            _ = clearWaiting()
            promptAt = now
            // Le prompt a été tapé dans l'onglet : il était au premier plan.
            focusedAt = now
            failure = nil; failureAt = nil
            return .cleared
        case "Stop":
            _ = clearWaiting()
            stopAt = now
            let tasks = e.backgroundTasks ?? []
            backgroundTasks = tasks.count
            backgroundDesc = tasks.isEmpty ? nil : tasks.prefix(5).joined(separator: "\n")
            lastMessage = e.lastMessage
            return .turnEnded(background: tasks.count)
        case "StopFailure":
            _ = clearWaiting()
            let err = e.error ?? "unknown"
            failure = err; failureAt = now
            backgroundTasks = 0; backgroundDesc = nil
            return .failed(err)
        case "SessionStart":
            _ = clearWaiting()
            failure = nil; failureAt = nil
            if e.source == "clear" || e.source == "startup" { stopAt = nil; backgroundTasks = 0; backgroundDesc = nil; lastMessage = nil }
            return .started(e.source ?? "startup")
        default:
            return .none
        }
    }

    private mutating func wait(_ what: String, _ now: Int64) -> Outcome {
        waitingFor = what; waitingAt = now
        return .waiting(what)
    }

    private mutating func clearWaiting() -> Bool {
        let was = waitingFor != nil
        waitingFor = nil; waitingAt = nil
        return was
    }

    /// Le dernier tour s'est arrêté en laissant des tâches de fond qui le réveilleront : la session n'est pas
    /// finie, l'hibernation ne l'endort pas. Un prompt plus récent que ce Stop annule le signal.
    public var hasBackgroundWork: Bool {
        guard let stopAt, backgroundTasks > 0 else { return false }
        return (promptAt ?? 0) <= stopAt
    }

    /// Bloquée par le quota : le dernier tour a échoué sur `rate_limit` et rien n'a été tapé depuis.
    public var blockedByQuota: Bool { failure == "rate_limit" }

    /// Non lue : un tour s'est fini après le dernier passage de l'onglet au premier plan.
    public var unread: Bool {
        guard let stopAt else { return false }
        return stopAt > max(focusedAt ?? 0, promptAt ?? 0)
    }
}

/// Recoupement du registre et des hooks.
public enum HookOverlay {
    /// Attente à afficher : celle du registre quand il dit `waiting` ; sinon celle des hooks, tant que le
    /// registre n'a pas changé d'état après elle (une permission accordée remet `busy`, plus récent : l'attente
    /// des hooks tombe d'elle-même, même si le PostToolUse s'est perdu).
    public static func waiting(status: String?, waitingFor: String?, statusUpdatedAt: Int64?, hook: HookState?) -> (what: String, since: Int64?)? {
        if status == "waiting" { return (waitingFor ?? "input needed", statusUpdatedAt) }
        guard let h = hook, let w = h.waitingFor, let at = h.waitingAt else { return nil }
        if let s = statusUpdatedAt, s > at { return nil }
        return (w, at)
    }
}
