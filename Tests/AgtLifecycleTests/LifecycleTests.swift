import AgtCore
import AgtIngest
@testable import AgtLifecycle
import AgtLive
import Foundation
import GRDB
import Testing

/// Synthetic profiles in a temporary folder: move, delete and move-project never touch
/// the real profiles in tests.
final class LSandbox {
    let root: URL
    let paths: AgtPaths
    let pool: DatabasePool
    let ingester: Ingester
    let lifecycle: Lifecycle
    let transfer: Transfer
    let project: String

    init(profiles: [String] = ["p1", "p2"]) throws {
        // Real path (/private/var…): Claude Code names its folders after the real cwd.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("agco-life-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let root = URL(fileURLWithPath: normalizeCwd(tmp.path), isDirectory: true)
        self.root = root
        project = root.appendingPathComponent("code/projet-essai").path
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        for p in profiles {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("\(p)/projects"), withIntermediateDirectories: true)
        }
        paths = AgtPaths(supportDir: root.appendingPathComponent("data"))
        pool = try AgtDatabase.openWriter(paths: paths)
        let env = ["AGT_PROFILES": profiles.map { root.appendingPathComponent($0).path }.joined(separator: ":")]
        ingester = Ingester(db: pool, source: ClaudeCodeSource(environment: env), paths: paths)
        try ingester.syncProfiles()
        try pool.write { try $0.execute(sql: "UPDATE profiles SET enabled=1") }
        lifecycle = Lifecycle(db: pool, live: LiveService(db: pool), iterm: ITerm(), legacy: LegacyState(dir: root.appendingPathComponent("legacy")))
        transfer = Transfer(lifecycle: lifecycle, supportDir: paths.supportDir)
        transfer.rescan = { [ingester] in _ = try? ingester.fullScan() }
    }

    func dir(_ profile: String, cwd: String? = nil) -> URL {
        root.appendingPathComponent("\(profile)/projects/\(Transfer.slug(cwd ?? project))")
    }
    func file(_ profile: String, _ sid: String, cwd: String? = nil) -> URL { dir(profile, cwd: cwd).appendingPathComponent("\(sid).jsonl") }

    func write(_ profile: String, _ sid: String, _ lines: [String], cwd: String? = nil) throws {
        try FileManager.default.createDirectory(at: dir(profile, cwd: cwd), withIntermediateDirectories: true)
        try lines.joined().write(to: file(profile, sid, cwd: cwd), atomically: false, encoding: .utf8)
    }

    func line(_ uuid: String, _ parent: String?, _ sid: String, _ text: String, cwd: String? = nil) -> String {
        var o: [String: Any] = ["type": "user", "uuid": uuid, "sessionId": sid, "timestamp": "2026-11-01T10:00:00.000Z",
                                "cwd": cwd ?? project, "message": ["role": "user", "content": text]]
        if let parent { o["parentUuid"] = parent }
        return String(data: try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), encoding: .utf8)! + "\n"
    }

    func count(_ sql: String, _ args: StatementArguments = []) throws -> Int {
        try pool.read { try Int.fetchOne($0, sql: sql, arguments: args) ?? 0 }
    }
}

let T1 = "aaaaaaaa-1111-4111-8111-111111111111"

@Suite(.serialized) struct LifecycleTests {
    @Test func slugLikeClaudeCode() {
        #expect(Transfer.slug("/Users/alice/Perso/agent-companion") == "-Users-alice-Perso-agent-companion")
        #expect(Transfer.slug("/a/Claude Code run/x_y.z") == "-a-Claude-Code-run-x-y-z")
        #expect(Transfer.slug("/tmp/é") == "-tmp--")
    }

    @Test func moveCopiesThenCatchesUpThenMerges() throws {
        let sb = try LSandbox()
        try sb.write("p1", T1, [sb.line("u1", nil, T1, "premier"), sb.line("u2", "u1", T1, "deuxième")])
        // Side files: sibling folder (subagents) and todos.
        try FileManager.default.createDirectory(at: sb.dir("p1").appendingPathComponent("\(T1)/subagents"), withIntermediateDirectories: true)
        try "x".write(to: sb.dir("p1").appendingPathComponent("\(T1)/subagents/agent-1.jsonl"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: sb.root.appendingPathComponent("p1/todos"), withIntermediateDirectories: true)
        try "[]".write(to: sb.root.appendingPathComponent("p1/todos/\(T1)-agent.json"), atomically: true, encoding: .utf8)
        try sb.ingester.fullScan()

        let r = try sb.transfer.move(T1, to: "p2")
        #expect(r.action == "copie")
        #expect(FileManager.default.fileExists(atPath: sb.file("p2", T1).path))
        #expect(FileManager.default.fileExists(atPath: sb.dir("p2").appendingPathComponent("\(T1)/subagents/agent-1.jsonl").path))
        #expect(FileManager.default.fileExists(atPath: sb.root.appendingPathComponent("p2/todos/\(T1)-agent.json").path))
        #expect(FileManager.default.fileExists(atPath: sb.file("p1", T1).path))   // l'original reste
        #expect(r.resume_command.contains("CLAUDE_CONFIG_DIR=\(sb.root.appendingPathComponent("p2").path)"))
        #expect(try sb.count("SELECT count(*) FROM session_copies WHERE session_id=? AND is_subagent=0", [T1]) == 2)

        // The source keeps going: the copy catches up.
        let h = try FileHandle(forWritingTo: sb.file("p1", T1))
        h.seekToEndOfFile(); h.write(sb.line("u3", "u2", T1, "troisième").data(using: .utf8)!); try h.close()
        let r2 = try sb.transfer.move(T1, to: "p2")
        #expect(r2.action == "rattrapage")
        #expect(try String(contentsOf: sb.file("p2", T1), encoding: .utf8).contains("troisième"))
        #expect(try sb.transfer.move(T1, to: "p2").action == "identique")

        // Divergence: `CopyJoinTests` covers how the two parts are attached.
        try sb.write("p2", T1, [sb.line("u1", nil, T1, "premier"), sb.line("v9", "zz-inconnu-p2", T1, "autre branche")])
        let before = try String(contentsOf: sb.file("p2", T1), encoding: .utf8)
        try sb.write("p1", T1, [sb.line("u1", nil, T1, "premier"), sb.line("u2", "u1", T1, "deuxième"), sb.line("w1", "v9-absent", T1, "x")])
        #expect(try sb.transfer.move(T1, to: "p2").action == "fusion")
        #expect(try String(contentsOf: sb.file("p2", T1), encoding: .utf8) != before)
    }

    @Test func moveRefusesWhenTargetHoldsOnlyCopy() throws {
        let sb = try LSandbox()
        try sb.write("p1", T1, [sb.line("u1", nil, T1, "seul")])
        try sb.ingester.fullScan()
        #expect(throws: AgtError.self) { try sb.transfer.move(T1, to: "p1") }
        #expect(throws: AgtError.self) { try sb.transfer.move(T1, to: "inconnu") }
    }

    @Test func wakeHereForgetsTheSleepStateAndGivesWhatToRun() throws {
        let sb = try LSandbox()
        try sb.write("p1", T1, [sb.line("u1", nil, T1, "bonjour")])
        try sb.ingester.fullScan()
        try sb.pool.write { try $0.execute(sql: "INSERT INTO sleep_states(session_id, slept_at, resume_command, cwd) VALUES(?, 1, 'x', ?)", arguments: [T1, sb.project]) }
        let t = try sb.lifecycle.wakeHere(T1)
        #expect(t.configDir == sb.root.appendingPathComponent("p1").path && t.cwd == sb.project)
        #expect(try sb.count("SELECT count(*) FROM sleep_states") == 0, "l'état endormi est oublié : la session est reprise dans cet onglet")
        #expect(try sb.count("SELECT count(*) FROM sleep_history WHERE event='wake' AND session_id=?", [T1]) == 1, "the wake counts in the weekly recap")
        // Forgetting a state that is no longer there is not a second wake.
        sb.lifecycle.clearSleep([T1])
        #expect(try sb.count("SELECT count(*) FROM sleep_history WHERE event='wake'") == 1)
        // Command typed at the prompt: short, with the abbreviated identifier.
        let typed = Lifecycle.wakeHereCommand(T1, fallback: "complète")
        #expect(typed == "complète" || typed.hasSuffix("wake aaaaaaaa --here"))
    }

    /// The dialog says so: a transcript taken out of the Trash brings the session back, with its messages.
    @Test func aTranscriptPutBackBringsTheDeletedSessionBack() throws {
        let sb = try LSandbox()
        defer { try? FileManager.default.removeItem(at: sb.root) }
        let lines = [sb.line("u1", nil, T1, "bonjour"), sb.line("u2", "u1", T1, "suite")]
        try sb.write("p1", T1, lines)
        try sb.ingester.fullScan()
        _ = try sb.transfer.delete(T1)
        try sb.ingester.fullScan()
        #expect(try sb.pool.read { try Queries.sessions($0) }.isEmpty)
        try sb.write("p1", T1, lines)
        try sb.ingester.ingest(path: sb.file("p1", T1).path)
        let s = try #require(try sb.pool.read { try Queries.sessions($0) }.first)
        #expect(s.id == T1 && s.messageCount == 2 && s.state == .stopped)
        #expect(try sb.pool.read { try Queries.searchSessions($0, query: "bonjour").matches }.map(\.sessionID) == [T1])
    }

    @Test func deleteTrashesAndPurges() throws {
        let sb = try LSandbox()
        try sb.write("p1", T1, [sb.line("u1", nil, T1, "à supprimer motunique"), sb.line("u2", "u1", T1, "suite")])
        try sb.ingester.fullScan()
        #expect(try sb.count("SELECT count(*) FROM messages WHERE session_id=?", [T1]) == 2)
        let r = try sb.transfer.delete(T1)
        #expect(r.messages_purged == 2)
        #expect(!FileManager.default.fileExists(atPath: sb.file("p1", T1).path))
        #expect(try sb.count("SELECT count(*) FROM messages WHERE session_id=?", [T1]) == 0)
        #expect(try sb.count("SELECT count(*) FROM search_docs WHERE session_id=?", [T1]) == 0)
        #expect(try sb.count("SELECT count(*) FROM sessions WHERE id=? AND deleted_at IS NOT NULL", [T1]) == 1)
        let hits = try sb.pool.read { try Queries.search($0, query: "motunique") }
        #expect(hits.total == 0)
        #expect(throws: AgtError.self) { try sb.transfer.delete(T1) }
    }

    @Test func moveProjectRenamesEverything() throws {
        let sb = try LSandbox()
        let sub = sb.project + "/app"
        try FileManager.default.createDirectory(atPath: sub + "/.claude", withIntermediateDirectories: true)
        try "{\"permissions\":{\"allow\":[\"Read(\(sb.project)/**)\"]}}".write(toFile: sub + "/.claude/settings.local.json", atomically: true, encoding: .utf8)
        try sb.write("p1", T1, [sb.line("u1", nil, T1, "racine")])
        let T2 = "bbbbbbbb-2222-4222-8222-222222222222"
        try sb.write("p2", T2, [sb.line("u1", nil, T2, "sous-projet", cwd: sub)], cwd: sub)
        try sb.ingester.fullScan()
        try sb.lifecycle.db.write { db in
            try db.execute(sql: "INSERT INTO sleep_states(session_id, slept_at, resume_command, cwd, reason) VALUES(?,?,?,?, 'manual')",
                           arguments: [T1, 1, "cd \(shellQuoted(sb.project)) && claude --resume \(T1)", sb.project])
        }
        let dest = sb.root.appendingPathComponent("code/renomme").path
        let dry = try sb.transfer.moveProject(from: sb.project, to: dest, dryRun: true)
        #expect(dry.renamed_dirs.count == 2)
        #expect(dry.sessions == 2)
        #expect(FileManager.default.fileExists(atPath: sb.project))

        let r = try sb.transfer.moveProject(from: sb.project, to: dest, dryRun: false)
        #expect(r.renamed_dirs.count == 2)
        #expect(!FileManager.default.fileExists(atPath: sb.project))
        #expect(FileManager.default.fileExists(atPath: sb.root.appendingPathComponent("p1/projects/\(Transfer.slug(dest))/\(T1).jsonl").path))
        #expect(FileManager.default.fileExists(atPath: sb.root.appendingPathComponent("p2/projects/\(Transfer.slug(dest + "/app"))/\(T2).jsonl").path))
        #expect(try String(contentsOfFile: dest + "/app/.claude/settings.local.json", encoding: .utf8).contains(dest))
        #expect(try sb.count("SELECT count(*) FROM projects WHERE cwd=?", [dest]) == 1)
        #expect(try sb.count("SELECT count(*) FROM sessions WHERE cwd=?", [dest + "/app"]) == 1)
        let resume = try sb.pool.read { try String.fetchOne($0, sql: "SELECT resume_command FROM sleep_states WHERE session_id=?", arguments: [T1]) }
        #expect(resume?.contains(dest) == true)
        // The following scan finds the copies under their new path, without duplicates.
        #expect(try sb.count("SELECT count(*) FROM session_copies WHERE transcript_path LIKE ?", ["%\(Transfer.slug(dest))%"]) >= 2)
        #expect(try sb.count("SELECT count(*) FROM session_copies WHERE state IS NOT 'gone'") == 2)
        // Destination already taken: refused.
        try FileManager.default.createDirectory(atPath: sb.project, withIntermediateDirectories: true)
        #expect(throws: AgtError.self) { try sb.transfer.moveProject(from: sb.project, to: dest, dryRun: false) }
    }

    @Test func layoutParsingAndRestoreScript() {
        let out = "522\t1\t0,25,960,1080\t1\t1\t/dev/ttys004\tAAA\t⠂ Titre (claude)\n"
            + "522\t1\t0,25,960,1080\t1\t2\t/dev/ttys005\tBBB\tzsh\n"
            + "600\t2\t960,25,1920,1080\t1\t1\t/dev/ttys006\tCCC\tautre\n"
        let l = Snapshots.layout(from: out, live: [], boot: 100, now: 200)
        #expect(l.panes.count == 3)
        #expect(l.panes[0].title == "Titre (claude)")
        #expect(l.panes[0].bounds == [0, 25, 960, 1080])
        #expect(l.panes.map(\.window_slot) == [1, 1, 2])
        let s = Scripts.restoreWindow(bounds: [0, 25, 960, 1080], stagger: 3,
                                      items: [(1, true, "cd '/a b' && claude --resume x"), (1, false, "y"), (2, true, "z \"q\"")])
        #expect(s.contains("{1, true, \"cd '/a b' && claude --resume x\"}"))
        #expect(s.contains("{2, true, \"z \\\"q\\\"\"}"))
        #expect(s.contains("split vertically"))
        #expect(s.contains("set bounds of w to {0, 25, 960, 1080}"))
        // The script compiles (without running): NSAppleScript rejects it if it is malformed.
        var err: NSDictionary?
        #expect(NSAppleScript(source: s)?.compileAndReturnError(&err) == true)
        #expect(NSAppleScript(source: Snapshots.layoutScript)?.compileAndReturnError(&err) == true)
        #expect(NSAppleScript(source: Scripts.listSessions)?.compileAndReturnError(&err) == true)
        #expect(NSAppleScript(source: Scripts.typeAtPrompt(tty: "/dev/ttys1", text: "a\"b"))?.compileAndReturnError(&err) == true)
        #expect(NSAppleScript(source: Scripts.submitTyped(tty: "/dev/ttys1", text: "a\"b"))?.compileAndReturnError(&err) == true)
    }

    /// The command typed in a sleeping session's tab is only submitted when it is still alone at the end of the screen.
    @Test func typedCommandIsRecognizedOnTheScreen() {
        func check(_ lines: [String]) -> String? {
            var err: NSDictionary?
            let screen = lines.map { Scripts.q($0) }.joined(separator: " & linefeed & ")
            return NSAppleScript(source: "set c to \(screen)\n\(Scripts.checkTyped("agco wake 4087c34f --here"))\nreturn \"ok\"")?
                .executeAndReturnError(&err).stringValue
        }
        // As iTerm2 gives it: the lines below the prompt hold one space, the last one is empty.
        #expect(check(["Press Enter to resume it here. ", "agco wake 4087c34f --here ", " ", " ", ""]) == "ok")
        #expect(check(["\u{276F} agco wake 4087c34f --here          20:56:09 ", " "]) == "ok")
        #expect(check(["agco wake 4087c34f --here ", "\u{276F} ls ", " "]) == "changed")
        #expect(check(["agco wake 4087c34f --here && ls ", " "]) == "changed")
        #expect(check([" ", ""]) == "changed")
    }

    @Test func lstartIsUTC() {
        // 2026-11-20 11:08:04 UTC, in the form of `TZ=UTC ps -o lstart`.
        #expect(Processes.lstart(1795172884) == "Fri Nov 20 11:08:04 2026")
        #expect(Processes.matches(procStart: "Fri Nov 20 11:08:04 2026", startSec: 1795172884))
        #expect(!Processes.matches(procStart: "Fri Nov 20 12:08:04 2026", startSec: 1795172884))
    }

    /// A second sleep request for a session being stopped waits for the first instead of stopping it again.
    @Test func secondStopOfTheSameSessionWaitsForTheFirst() {
        let s = Lifecycle.Stopping()
        #expect(s.join("a") == nil)
        #expect(s.join("b") == nil)
        let g = s.join("a")
        #expect(g != nil)
        #expect(g?.wait(timeout: .now() + 0.05) == .timedOut)
        s.end("a")
        #expect(g?.wait(timeout: .now() + 1) == .success)
        #expect(s.join("a") == nil)
    }

    /// Children are waited for only as long as they run, never the full grace period once they are gone.
    @Test func waitGoneReturnsAsSoonAsTheProcessesEnd() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["0.3"]
        try p.run()
        let info = try #require(Processes.info(pid: p.processIdentifier))
        let t0 = Date()
        Lifecycle.waitGone([info], timeout: 5)
        let waited = Date().timeIntervalSince(t0)
        #expect(waited >= 0.2 && waited < 2)
        p.waitUntilExit()
        let t1 = Date()
        Lifecycle.waitGone([info], timeout: 5)
        #expect(Date().timeIntervalSince(t1) < 0.5)
    }
}
