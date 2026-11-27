import AgtCore
@testable import AgtIngest
import Foundation
import GRDB
import Testing

/// Liste de tâches native, reconstituée sans modèle depuis `TaskCreate`, `TaskUpdate` et `TodoWrite`.
@Suite struct TaskListTests {
    static func call(_ uuid: String, _ sid: String, _ name: String, _ input: [String: Any], ts: String) -> String {
        Fx.line(["type": "assistant", "uuid": uuid, "sessionId": sid, "timestamp": ts,
                 "message": ["id": "msg_\(uuid)", "role": "assistant", "model": "claude-test-1",
                             "content": [["type": "tool_use", "id": "toolu_\(uuid)", "name": name, "input": input]]]])
    }
    static func result(_ uuid: String, _ sid: String, of call: String, _ text: String, ts: String) -> String {
        Fx.line(["type": "user", "uuid": uuid, "sessionId": sid, "timestamp": ts,
                 "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "toolu_\(call)", "content": text]]]])
    }

    /// Le format réel : l'identifiant d'une tâche créée n'est que dans le résultat, `TaskUpdate` ne porte que ce qui change.
    static func session(_ sid: String) -> [String] {
        [
            Fx.user("u1", sid, "fais le travail"),
            call("c1", sid, "TaskCreate", ["subject": "Écrire le test", "description": "…", "activeForm": "Écriture du test"], ts: "2026-11-01T10:00:01.000Z"),
            result("r1", sid, of: "c1", "Task #1 created successfully: Écrire le test", ts: "2026-11-01T10:00:02.000Z"),
            call("c2", sid, "TaskCreate", ["subject": "Corriger le bug"], ts: "2026-11-01T10:00:03.000Z"),
            result("r2", sid, of: "c2", "Task #2 created successfully: Corriger le bug", ts: "2026-11-01T10:00:04.000Z"),
            call("c3", sid, "TaskCreate", ["subject": "Abandonnée"], ts: "2026-11-01T10:00:05.000Z"),
            result("r3", sid, of: "c3", "Task #3 created successfully: Abandonnée", ts: "2026-11-01T10:00:06.000Z"),
            call("c4", sid, "TaskUpdate", ["taskId": "1", "status": "completed"], ts: "2026-11-01T10:00:07.000Z"),
            call("c5", sid, "TaskUpdate", ["taskId": "2", "status": "in_progress", "activeForm": "Correction du bug"], ts: "2026-11-01T10:00:08.000Z"),
            call("c6", sid, "TaskUpdate", ["taskId": "3", "status": "deleted"], ts: "2026-11-01T10:00:09.000Z"),
        ]
    }

    @Test func taskCreateAndUpdateAreReplayed() throws {
        let sb = try Sandbox()
        try sb.write("p1", S1, Self.session(S1))
        try sb.scan()
        let t = try #require(try sb.pool.read { try Queries.tasks($0, session: S1) })
        #expect(t.done == 1)
        #expect(t.total == 2)
        #expect(t.current == "Correction du bug")
        #expect(t.items.map(\.subject) == ["Écrire le test", "Corriger le bug"])
        #expect(TaskSummaryText.line(t) == "1/2 faites, en cours : Correction du bug")
        let d = try #require(try sb.pool.read { try Queries.detail($0, id: S1) })
        #expect(d.tasks == t)
    }

    @Test func todoWriteReplacesItsList() throws {
        let sb = try Sandbox()
        try sb.write("p1", S1, [
            Fx.user("u1", S1, "plan"),
            Self.call("t1", S1, "TodoWrite", ["todos": [["content": "A", "status": "pending", "activeForm": "Faire A"],
                                                       ["content": "B", "status": "pending", "activeForm": "Faire B"]]], ts: "2026-11-01T10:00:01.000Z"),
            Self.call("t2", S1, "TodoWrite", ["todos": [["content": "A", "status": "completed", "activeForm": "Faire A"],
                                                       ["content": "B", "status": "in_progress", "activeForm": "Faire B"],
                                                       ["content": "C", "status": "pending", "activeForm": "Faire C"]]], ts: "2026-11-01T10:00:02.000Z"),
        ])
        try sb.scan()
        let t = try #require(try sb.pool.read { try Queries.tasks($0, session: S1) })
        #expect(t.done == 1)
        #expect(t.total == 3)
        #expect(t.current == "Faire B")
        // Liste vidée : plus rien à montrer.
        try sb.append("p1", S1, Self.call("t3", S1, "TodoWrite", ["todos": [] as [Any]], ts: "2026-11-01T10:00:03.000Z"))
        try sb.scan()
        #expect(try sb.pool.read { try Queries.tasks($0, session: S1) } == nil)
    }

    @Test func sessionsWithoutTasksHaveNone() throws {
        let sb = try Sandbox()
        try sb.write("p1", S1, [Fx.user("u1", S1, "question"), Fx.assistant("a1", S1, "réponse", tool: ("Bash", ["command": "ls"]))])
        try sb.scan()
        #expect(try sb.pool.read { try Queries.tasks($0, session: S1) } == nil)
    }

    /// Base indexée avant la v23 : les mutations sont relues dans les transcripts.
    @Test func backfillReadsOpsOfAlreadyIndexedMessages() throws {
        let sb = try Sandbox()
        try sb.write("p1", S1, Self.session(S1))
        try sb.scan()
        try sb.pool.write { try $0.execute(sql: "DELETE FROM task_ops") }
        #expect(try sb.ingester.backfillTaskOps() > 0)
        #expect(try sb.pool.read { try Queries.tasks($0, session: S1) }?.total == 2)
        #expect(try sb.ingester.backfillTaskOps() == 0, "une deuxième passe n'ajoute rien")
    }

    @Test func reducerHandlesUnknownTasksAndNumericOrder() {
        let l = TaskList.reconstruct([
            .create(id: "10", subject: "dixième", activeForm: nil),
            .create(id: "2", subject: "deuxième", activeForm: nil),
            .update(id: "7", status: "in_progress", subject: nil, activeForm: nil),
        ])
        #expect(l.items.map(\.id) == ["2", "7", "10"])
        #expect(l.summary?.current == "Task #7")
        let ops: [TaskOp] = [.todos([TaskItem(id: "todo-1", subject: "x")]), .update(id: "1", status: "completed", subject: "y", activeForm: nil), .todos([])]
        #expect(TaskOp.fromRows(ops.flatMap(\.rows)) == ops)
        let c = Ingester.createdTask("Task #12 created successfully: Sujet\nsuite")
        #expect(c?.id == "12")
        #expect(c?.subject == "Sujet")
        #expect(Ingester.createdTask("Tâche créée") == nil)
    }

    @Test func teamCardCarriesProgressNotTheList() {
        let tasks = TaskListSummary(done: 3, total: 7, current: "Écriture du test", items: [])
        var i = TeamCardInput(session: S1, title: nil, titleOrigin: .aucun, state: .vivante, lastMessageAt: 0, sleptAt: nil,
                              gitBranch: nil, firstPrompt: nil, summary: nil, tags: nil, files: [], cwd: nil)
        i.tasks = tasks
        let card = TeamCards.build(i, repo: TeamRepoInfo(root: "/tmp/r", remote: "gitlab.com/x/y", branch: "main"), person: "nina", name: "R", now: 0)
        #expect(card.tasks == TeamTasks(done: 3, total: 7, current: "Écriture du test"))
        let back = TeamCard.decode(String(decoding: try! card.encoded(), as: UTF8.self))
        #expect(back?.tasks == card.tasks)
    }
}
