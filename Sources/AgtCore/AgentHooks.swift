import Foundation
import GRDB

/// Claude Code hooks to the daemon (`agco hook <événement>`). The `sessions/<pid>.json` registry already says a session is waiting (gap 94), but it is only re-read
/// every 5 s and says nothing about the end of a turn, background tasks or being blocked by the quota. The hooks
/// say it as it happens. They do not replace the registry: they complement it, and the registry wins
/// as soon as it has changed after them.
public enum AgentHooks {
    /// Events tracked, in the order of the installed block.
    public static let events = ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Notification", "Stop", "StopFailure"]
    /// Tools that ask the user a question: in bypass mode, no `permission_prompt` Notification
    /// arrives, and their PreToolUse is the only signal that the session is waiting.
    public static let questionTools = ["AskUserQuestion", "ExitPlanMode"]
    /// Timeout for a call to the daemon from a hook: beyond it, the hook gives up silently.
    public static let callTimeout: TimeInterval = 0.3
}

/// What a hook passes to the daemon: the useful fields of the hook input, nothing more. The prompt text
/// and the tool arguments stay in the hook process.
public struct HookEvent: Codable, Sendable, Equatable {
    public var event: String
    public var sessionID: String
    public var cwd: String?
    public var permissionMode: String?
    /// Notification : `permission_prompt`, `idle_prompt`, `elicitation_dialog`, `auth_success`…
    public var notificationType: String?
    public var message: String?
    public var title: String?
    /// Stop: text of the last reply, cut at 400 characters (for the end-of-turn notification).
    public var lastMessage: String?
    /// Stop: background tasks still running (`background_tasks`), one short line per task.
    public var backgroundTasks: [String]?
    /// Stop: the session's scheduled wake-ups (`session_crons`).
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

    /// Reads a hook's JSON input (stdin). `event` comes from the command line; `hook_event_name` wins
    /// if present. nil: unreadable input or no `session_id`.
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
                let kind = (t["type"] as? String) ?? L("task")
                let what = (t["description"] as? String) ?? (t["command"] as? String) ?? (t["name"] as? String) ?? ""
                return oneLine(what.isEmpty ? kind : L(format: "%@: %@", kind, what), max: 120)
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

/// What the hooks have learned about a session (`session_hooks` table). Instants are in ms.
public struct HookState: Codable, Sendable, Hashable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "session_hooks"
    public var sessionID: String
    public var configDir: String?
    public var pid: Int64?
    /// Same value as the registry's `waitingFor`: `permission prompt`, `input needed`, `dialog open`.
    public var waitingFor: String?
    public var waitingAt: Int64?
    public var promptAt: Int64?
    public var stopAt: Int64?
    /// Background tasks announced by the last Stop (0 if there were none).
    public var backgroundTasks: Int = 0
    public var backgroundDesc: String?
    public var lastMessage: String?
    /// Failure of the last turn (StopFailure): `rate_limit`…; cleared by the next prompt.
    public var failure: String?
    public var failureAt: Int64?
    /// Last known time the tab came to the foreground (seen by the daemon, or a prompt typed in it).
    public var focusedAt: Int64?
    public var updatedAt: Int64 = 0

    enum CodingKeys: String, CodingKey, ColumnExpression {
        case sessionID = "session_id", configDir = "config_dir", pid, waitingFor = "waiting_for", waitingAt = "waiting_at",
             promptAt = "prompt_at", stopAt = "stop_at", backgroundTasks = "background_tasks", backgroundDesc = "background_desc",
             lastMessage = "last_message", failure, failureAt = "failure_at", focusedAt = "focused_at", updatedAt = "updated_at"
    }

    public init(sessionID: String) { self.sessionID = sessionID }

    /// What an event changes in the state, and what it signals (for the notification).
    public enum Outcome: Equatable, Sendable {
        case none
        case waiting(String)
        case cleared
        case turnEnded(background: Int)
        case idleReminder
        case failed(String)
        case started(String)
    }

    /// Applies an event. Pure function: persistence and notifications are up to the caller.
    @discardableResult
    public mutating func apply(_ e: HookEvent, now: Int64) -> Outcome {
        updatedAt = now
        switch e.event {
        case "Notification":
            switch e.notificationType {
            case "permission_prompt": return wait("permission prompt", now)
            case "elicitation_dialog": return wait("dialog open", now)
            // The idle reminder (60 s without a reply after a turn) does not make it a wait: otherwise every finished
            // session would move into the « attendent ta réponse » banner after a minute.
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
            // The prompt was typed in the tab: it was in the foreground.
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

    /// The last turn stopped leaving background tasks that will wake it up: the session is not
    /// finished, hibernation does not put it to sleep. A prompt more recent than this Stop cancels the signal.
    public var hasBackgroundWork: Bool {
        guard let stopAt, backgroundTasks > 0 else { return false }
        return (promptAt ?? 0) <= stopAt
    }

    /// Blocked by the quota: the last turn failed on `rate_limit` and nothing has been typed since.
    public var blockedByQuota: Bool { failure == "rate_limit" }

    /// Unread: a turn finished after the tab last came to the foreground.
    public var unread: Bool {
        guard let stopAt else { return false }
        return stopAt > max(focusedAt ?? 0, promptAt ?? 0)
    }
}

/// Cross-checking the registry and the hooks.
public enum HookOverlay {
    /// Wait to display: the registry's when it says `waiting`; otherwise the hooks', as long as the
    /// registry has not changed state after it (a granted permission sets `busy` again, more recently: the hooks'
    /// wait drops away on its own, even if the PostToolUse was lost).
    public static func waiting(status: String?, waitingFor: String?, statusUpdatedAt: Int64?, hook: HookState?) -> (what: String, since: Int64?)? {
        if status == "waiting" { return (waitingFor ?? "input needed", statusUpdatedAt) }
        guard let h = hook, let w = h.waitingFor, let at = h.waitingAt else { return nil }
        if let s = statusUpdatedAt, s > at { return nil }
        return (w, at)
    }
}
