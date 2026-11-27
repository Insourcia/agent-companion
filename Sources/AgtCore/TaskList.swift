import Foundation
import GRDB

// Liste de tâches native d'une session, reconstituée sans modèle depuis les appels `TaskCreate`, `TaskUpdate` et
// `TodoWrite` du transcript. Logique reprise de Nimbalyst
// (`packages/runtime/src/ai/server/providers/claudeCode/taskListReconstruct.ts`, MIT, voir THIRD_PARTY_NOTICES.md) :
// Claude Code ne rapporte que des mutations (`TaskUpdate` ne porte que les champs changés, l'identifiant d'une
// tâche créée n'apparaît que dans le résultat « Task #3 created successfully: … »), on les rejoue dans l'ordre.

/// Une tâche de la liste.
public struct TaskItem: Codable, Sendable, Hashable, Identifiable {
    public enum Status: String, Codable, Sendable { case pending, inProgress = "in_progress", completed }
    public var id: String
    public var subject: String
    public var status: Status
    /// Forme active (« Lancement des tests ») : ce qu'on montre pour la tâche en cours.
    public var activeForm: String?

    public init(id: String, subject: String, status: Status = .pending, activeForm: String? = nil) {
        self.id = id; self.subject = subject; self.status = status; self.activeForm = activeForm
    }
}

/// Mutation lue dans le transcript (une ligne de `task_ops`).
public enum TaskOp: Sendable, Equatable {
    /// `TaskCreate`, lu dans son résultat (l'identifiant n'est que là).
    case create(id: String, subject: String, activeForm: String?)
    /// `TaskUpdate` : seuls les champs présents changent ; `status` vaut aussi `deleted`.
    case update(id: String, status: String?, subject: String?, activeForm: String?)
    /// `TodoWrite` : la liste entière, qui remplace la précédente.
    case todos([TaskItem])
}

/// État reconstitué.
public struct TaskList: Sendable, Equatable {
    /// Tâches `TaskCreate`, par identifiant ; liste `TodoWrite` à part (elle se remplace d'un bloc).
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
            // Une mise à jour peut arriver pour une tâche jamais vue créée (session reprise, tâche d'un coéquipier).
            var t = tasks[id] ?? TaskItem(id: id, subject: "Task #\(id)")
            if let s = status.flatMap(TaskItem.Status.init(rawValue:)) { t.status = s }
            if let s = subject, !s.isEmpty { t.subject = s }
            if let a = activeForm, !a.isEmpty { t.activeForm = a }
            tasks[id] = t
        case .todos(let items):
            todos = items
        }
    }

    /// Tâches dans l'ordre de création (identifiant numérique), puis la liste `TodoWrite`.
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

    /// Rejoue des mutations dans l'ordre.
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
    /// Tâche en cours (forme active si elle existe), la première s'il y en a plusieurs.
    public var current: String?
    public var items: [TaskItem]

    public init(done: Int, total: Int, current: String?, items: [TaskItem]) {
        self.done = done; self.total = total; self.current = current; self.items = items
    }
}

extension TaskOp {
    /// Lignes `task_ops` d'une mutation : (genre, identifiant, sujet, état, forme active), dans l'ordre `seq`.
    /// `todos` s'écrit comme une remise à zéro suivie de ses éléments, pour qu'une liste vide se rejoue aussi.
    public var rows: [(kind: String, taskID: String?, subject: String?, status: String?, activeForm: String?)] {
        switch self {
        case .create(let id, let subject, let a): return [("create", id, subject, nil, a)]
        case .update(let id, let s, let subject, let a): return [("update", id, subject, s, a)]
        case .todos(let items): return [("todos", nil, nil, nil, nil)] + items.map { ("todo", $0.id, $0.subject, $0.status.rawValue, $0.activeForm) }
        }
    }

    /// Relit les lignes `task_ops` d'une session (déjà triées par message puis `seq`).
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
    /// Liste de tâches du fil principal d'une session, nil si elle n'en a pas.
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

/// Texte court d'une liste de tâches, pour la fiche et la carte d'équipe.
public enum TaskSummaryText {
    /// « 3/7 faites, en cours : X ».
    public static func line(_ t: TaskListSummary) -> String {
        let base = L(format: "%lld/%lld faites", t.done, t.total)
        guard let c = t.current, !c.isEmpty else { return base }
        return base + ", " + L(format: "en cours : %@", c)
    }
}
