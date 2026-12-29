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
    /// Text Claude Code puts before the watch's output when it wakes the model (`asyncRewake` hook, `rewakeMessage`).
    /// Kept in French: installed hooks are compared with it, changing it rewrites every profile's settings.
    public static let rewakeMessage = "Agent Companion a reçu un message pour cette session pendant qu'elle attendait :"
    /// A prompt this soon after a wake-up delivery is the wake-up itself, not the user typing.
    public static let wakePromptWindow: Int64 = 15_000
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
    /// UserPromptSubmit: the prompt is Agent Companion's wake-up (`AgentHooks.rewakeMessage`), not the user typing.
    public var automatic: Bool?

    enum CodingKeys: String, CodingKey {
        case event, sessionID = "session_id", cwd, permissionMode = "permission_mode", notificationType = "notification_type",
             message, title, lastMessage = "last_message", backgroundTasks = "background_tasks", sessionCrons = "session_crons",
             error, errorDetails = "error_details", source, toolName = "tool_name", automatic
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
        if let prompt = o["prompt"] as? String, prompt.contains(AgentHooks.rewakeMessage) { e.automatic = true }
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
    /// A team message woke the session, which may not reply on its own (`RoomInbox.wakeNotice`): its author is owed a
    /// reply by the user. Each end of turn then leaves the session waiting (`Waiting.busReply`) until the user types in
    /// it or a reply goes out in the thread (`owedRoom`, `room_inbox.room_id`).
    public var owedFrom: String?
    public var owedRoom: String?
    public var owedAt: Int64?
    public var updatedAt: Int64 = 0

    enum CodingKeys: String, CodingKey, ColumnExpression {
        case sessionID = "session_id", configDir = "config_dir", pid, waitingFor = "waiting_for", waitingAt = "waiting_at",
             promptAt = "prompt_at", stopAt = "stop_at", backgroundTasks = "background_tasks", backgroundDesc = "background_desc",
             lastMessage = "last_message", failure, failureAt = "failure_at", focusedAt = "focused_at", owedFrom = "owed_from", owedRoom = "owed_room",
             owedAt = "owed_at", updatedAt = "updated_at"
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
            // Agent Companion's wake-up also goes through here: it neither puts the tab in the foreground nor answers
            // the message it carries. The time window covers a wake-up whose prompt the hook could not read.
            let wake = e.automatic == true || owedAt.map { now >= $0 && now - $0 < AgentHooks.wakePromptWindow } == true
            if !wake {
                // The prompt was typed in the tab: it was in the foreground, and the user has taken over.
                focusedAt = now
                owedFrom = nil; owedRoom = nil; owedAt = nil
            }
            failure = nil; failureAt = nil
            return .cleared
        case "Stop":
            _ = clearWaiting()
            stopAt = now
            let tasks = e.backgroundTasks ?? []
            backgroundTasks = tasks.count
            backgroundDesc = tasks.isEmpty ? nil : tasks.prefix(5).joined(separator: "\n")
            lastMessage = e.lastMessage
            // The turn handled a message the session may not answer itself: the user has to.
            if let from = owedFrom { return wait(Waiting.busReply(from: from), now) }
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
        // A reply owed on the bus outlasts the registry going idle after the Stop hook: only a new turn hides it.
        if let s = statusUpdatedAt, s > at, !(Waiting.isBusReply(w) && status != "busy") { return nil }
        return (w, at)
    }
}

/// Replies owed on the team bus (`HookState.owedFrom`).
extension HookState {
    /// Last sign of activity in the session: opened, a prompt, the end of a turn. nil when no hook ever ran in it.
    public static func lastEvent(_ db: Database, session: String) throws -> Int64? {
        try Row.fetchOne(db, sql: "SELECT updated_at FROM session_hooks WHERE session_id=?", arguments: [session])?["updated_at"]
    }

    /// Messages the watch just handed to sessions it woke (`rooms.inbox.ack`): a team message that is not `[info]`
    /// leaves its author owed a reply, which the woken session may not send itself (`RoomInbox.wakeNotice`). The
    /// latest message of each session wins. Returns the sessions concerned.
    @discardableResult
    public static func oweReplies(_ db: Database, inboxIDs ids: [Int64], now: Int64) throws -> [String] {
        guard !ids.isEmpty else { return [] }
        let rows = try Row.fetchAll(db, sql: """
            SELECT session_id, author, room_id, text FROM room_inbox
            WHERE source='bus' AND id IN (\(ids.map { _ in "?" }.joined(separator: ","))) ORDER BY created_at, id
            """, arguments: StatementArguments(ids))
        var latest: [String: Row] = [:]
        for r in rows where !(r["text"] as String).hasPrefix(RoomInbox.infoMarker) { latest[r["session_id"]] = r }
        for (sid, r) in latest {
            try db.execute(sql: "UPDATE session_hooks SET owed_from=?, owed_room=?, owed_at=?, updated_at=? WHERE session_id=?",
                           arguments: [r["author"] as String, r["room_id"] as String, now, now, sid])
        }
        return latest.keys.sorted()
    }

    /// A reply went out in a thread (`room`, as in `room_inbox.room_id`): no session owes it any more, and the wait
    /// it left drops. Returns the number of sessions released.
    @discardableResult
    public static func settleReplies(_ db: Database, room: String, now: Int64) throws -> Int {
        try db.execute(sql: """
            UPDATE session_hooks SET owed_from=NULL, owed_room=NULL, owed_at=NULL,
              waiting_for=CASE WHEN waiting_for LIKE 'bus reply:%' THEN NULL ELSE waiting_for END,
              waiting_at=CASE WHEN waiting_for LIKE 'bus reply:%' THEN NULL ELSE waiting_at END,
              updated_at=?
            WHERE owed_room=?
            """, arguments: [now, room])
        return db.changesCount
    }
}
