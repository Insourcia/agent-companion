import Foundation
import GRDB

// A session's native task list, rebuilt without a model from the `TaskCreate`, `TaskUpdate` and
// `TodoWrite` calls in the transcript. Logic taken from Nimbalyst
// (`packages/runtime/src/ai/server/providers/claudeCode/taskListReconstruct.ts`, MIT, see THIRD_PARTY_NOTICES.md):
// Claude Code only reports mutations (`TaskUpdate` only carries the changed fields, the identifier of a created
// task only appears in the result "Task #3 created successfully: …"), so they are replayed in order.

/// One task of the list.
public struct TaskItem: Codable, Sendable, Hashable, Identifiable {
    public enum Status: String, Codable, Sendable { case pending, inProgress = "in_progress", completed }
    public var id: String
    public var subject: String
    public var status: Status
    /// Active form ("Running the tests"): what is shown for the task in progress.
    public var activeForm: String?

    public init(id: String, subject: String, status: Status = .pending, activeForm: String? = nil) {
        self.id = id; self.subject = subject; self.status = status; self.activeForm = activeForm
    }
}

/// Mutation read from the transcript (a row of `task_ops`).
public enum TaskOp: Sendable, Equatable {
    /// `TaskCreate`, read from its result (the identifier is only there).
    case create(id: String, subject: String, activeForm: String?)
    /// `TaskUpdate`: only the fields present change; `status` can also be `deleted`.
    case update(id: String, status: String?, subject: String?, activeForm: String?)
    /// `TodoWrite`: the whole list, which replaces the previous one.
    case todos([TaskItem])
}

/// Rebuilt state.
public struct TaskList: Sendable, Equatable {
    /// `TaskCreate` tasks, by identifier; `TodoWrite` list kept apart (it is replaced as a whole).
    public private(set) var tasks: [String: TaskItem] = [:]
    public private(set) var todos: [TaskItem] = []

    public init() {}

    public mutating func apply(_ op: TaskOp) {
        switch op {
        case .create(let id, let subject, let activeForm):
            tasks[id] = TaskItem(id: id, subject: subject.isEmpty ? "Task #\(id)" : subject, activeForm: activeForm)
        case .update(let id, let status, let subject, let activeForm):
            guard !id.isEmpty else { return }
            if status == "deleted" { tasks[id] = nil; return }
            // An update can arrive for a task never seen being created (resumed session, a teammate's task).
            var t = tasks[id] ?? TaskItem(id: id, subject: "Task #\(id)")
            if let s = status.flatMap(TaskItem.Status.init(rawValue:)) { t.status = s }
            if let s = subject, !s.isEmpty { t.subject = s }
            if let a = activeForm, !a.isEmpty { t.activeForm = a }
            tasks[id] = t
        case .todos(let items):
            todos = items
        }
    }

    /// Tasks in creation order (numeric identifier), then the `TodoWrite` list.
    public var items: [TaskItem] {
        tasks.values.sorted { (Int($0.id) ?? Int.max, $0.id) < (Int($1.id) ?? Int.max, $1.id) } + todos
    }

    public var summary: TaskListSummary? {
        let all = items
        guard !all.isEmpty else { return nil }
        let current = all.first { $0.status == .inProgress }
        return TaskListSummary(done: all.filter { $0.status == .completed }.count, total: all.count,
                               current: current.map { $0.activeForm ?? $0.subject }, items: all)
    }

    /// Replays mutations in order.
    public static func reconstruct(_ ops: [TaskOp]) -> TaskList {
        var l = TaskList()
        for o in ops { l.apply(o) }
        return l
    }
}

/// « 3/7 faites, en cours : X ».
public struct TaskListSummary: Codable, Sendable, Hashable {
    public var done: Int
    public var total: Int
    /// Task in progress (active form if it exists), the first one if there are several.
    public var current: String?
    public var items: [TaskItem]

    public init(done: Int, total: Int, current: String?, items: [TaskItem]) {
        self.done = done; self.total = total; self.current = current; self.items = items
    }
}

extension TaskOp {
    /// `task_ops` rows of a mutation: (kind, identifier, subject, status, active form), in `seq` order.
    /// `todos` is written as a reset followed by its items, so that an empty list replays too.
    public var rows: [(kind: String, taskID: String?, subject: String?, status: String?, activeForm: String?)] {
        switch self {
        case .create(let id, let subject, let a): return [("create", id, subject, nil, a)]
        case .update(let id, let s, let subject, let a): return [("update", id, subject, s, a)]
        case .todos(let items): return [("todos", nil, nil, nil, nil)] + items.map { ("todo", $0.id, $0.subject, $0.status.rawValue, $0.activeForm) }
        }
    }

    /// Reads back a session's `task_ops` rows (already sorted by message then `seq`).
    public static func fromRows(_ rows: [(kind: String, taskID: String?, subject: String?, status: String?, activeForm: String?)]) -> [TaskOp] {
        var out: [TaskOp] = []
        var pendingTodos: [TaskItem]?
        func flush() { if let p = pendingTodos { out.append(.todos(p)); pendingTodos = nil } }
        for r in rows {
            switch r.kind {
            case "todos":
                flush(); pendingTodos = []
            case "todo":
                let s = r.status.flatMap(TaskItem.Status.init(rawValue:)) ?? .pending
                pendingTodos?.append(TaskItem(id: r.taskID ?? "", subject: r.subject ?? "", status: s, activeForm: r.activeForm))
            case "create":
                flush(); out.append(.create(id: r.taskID ?? "", subject: r.subject ?? "", activeForm: r.activeForm))
            case "update":
                flush(); out.append(.update(id: r.taskID ?? "", status: r.status, subject: r.subject, activeForm: r.activeForm))
            default:
                break
            }
        }
        flush()
        return out
    }
}

public extension Queries {
    /// Task list of a session's main thread, nil if it has none.
    static func tasks(_ db: Database, session id: String) throws -> TaskListSummary? {
        let rows = try Row.fetchAll(db, sql: """
            SELECT o.kind, o.task_id, o.subject, o.status, o.active_form FROM messages m
            JOIN task_ops o ON o.message_uuid=m.uuid
            WHERE m.session_id=? AND m.subagent_id IS NULL
            ORDER BY m.ts, m.rowid, o.seq
            """, arguments: [id]).map { r in
            (kind: r["kind"] as String, taskID: r["task_id"] as String?, subject: r["subject"] as String?,
             status: r["status"] as String?, activeForm: r["active_form"] as String?)
        }
        guard !rows.isEmpty else { return nil }
        return TaskList.reconstruct(TaskOp.fromRows(rows)).summary
    }
}

/// Short text of a task list, for the detail page and the team card.
public enum TaskSummaryText {
    /// « 3/7 faites, en cours : X ».
    public static func line(_ t: TaskListSummary) -> String {
        let base = L(format: "%lld/%lld done", t.done, t.total)
        guard let c = t.current, !c.isEmpty else { return base }
        return base + ", " + L(format: "in progress: %@", c)
    }
}
