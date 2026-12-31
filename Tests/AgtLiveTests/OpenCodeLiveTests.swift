import Foundation
import GRDB
@testable import AgtLive
import Testing

@Suite struct OpenCodeLiveTests {
    typealias P = OpenCodeLive.Process
    typealias S = OpenCodeLive.Session

    func process(_ pid: Int32, start: Int = 1000, cwd: String = "/tmp/a", _ args: [String] = []) -> P {
        P(pid: pid, startSec: start, tty: "/dev/ttys\(pid)", cwd: cwd, arguments: args)
    }
    func session(_ id: String, _ title: String?, dir: String = "/tmp/a", updated: Int64 = 2_000_000, busy: Int64? = nil, idle: Int64? = nil) -> S {
        S(id: id, directory: dir, title: title, updated: updated, busySince: busy, idleSince: idle)
    }
    func ids(_ ps: [P], _ ss: [S], _ names: [Int32: String] = [:]) -> [Int32: String] {
        let byTTY = Dictionary(uniqueKeysWithValues: names.map { ("/dev/ttys\($0.key)", $0.value) })
        return Dictionary(uniqueKeysWithValues: OpenCodeLive.match(ps, sessions: ss) { byTTY[$0] }.map { ($0.process.pid, $0.session.id) })
    }

    @Test func tabTitleNamesTheSessionEvenOneCutShort() {
        let s = [session("ses_new", "Other work"), session("ses_old", "Claude button and visual identity imposed", updated: 5)]
        #expect(ids([process(1)], s, [1: "OC | Claude button and visual ident… (opencode)"]) == [1: "ses_old"])
        #expect(ids([process(1)], s, [1: "OC | Claude button and visual ident..."]) == [1: "ses_old"])
    }

    @Test func twoWindowsOfOneFolderShowTwoSessions() {
        let s = [session("ses_a", "A"), session("ses_b", "B")]
        // The second window is named: the first takes what is left, whatever the order.
        #expect(ids([process(1), process(2)], s, [2: "OC | A"]) == [1: "ses_b", 2: "ses_a"])
    }

    @Test func homeScreenShowsNoOlderSession() {
        let s = [session("ses_a", "A")]
        #expect(ids([process(1)], s, [1: "OpenCode"]).isEmpty)
        #expect(ids([process(1)], [session("ses_n", "New session - 2026-12-31T12:00:00.000Z")] + s, [1: "OpenCode"]) == [1: "ses_n"])
    }

    @Test func withoutATitleTheSessionAskedForThenTheFolder() {
        let s = [session("ses_a", "A"), session("ses_b", "B", dir: "/tmp/b", updated: 5)]
        #expect(ids([process(1, ["-s", "ses_b"])], s) == [1: "ses_b"])
        #expect(ids([process(1)], s) == [1: "ses_a"])
        // Last used before this process started: another window's work, or none.
        #expect(ids([process(1, cwd: "/tmp/b")], s).isEmpty)
    }

    @Test func statusComesFromTheTurnOfThisProcess() {
        func status(_ busy: Int64?, _ idle: Int64?) -> String? {
            OpenCodeLive.Open(process: process(1), session: session("s", "A", busy: busy, idle: idle)).status?.value
        }
        #expect(status(3_000_000, 2_000_000) == "busy")
        #expect(status(3_000_000, nil) == "busy")
        #expect(status(3_000_000, 4_000_000) == "idle")
        #expect(status(nil, nil) == nil)
        #expect(status(500_000, nil) == nil, "busy since before the process started: it was killed mid-turn")
    }

    @Test func backgroundCommandsAreNotSessions() {
        #expect(!OpenCodeLive.showsSession(arguments: ["serve", "--service"]))
        #expect(!OpenCodeLive.showsSession(arguments: ["run", "hello"]))
        #expect(OpenCodeLive.showsSession(arguments: []))
        #expect(OpenCodeLive.showsSession(arguments: ["-s", "ses_a"]))
        #expect(OpenCodeLive.showsSession(arguments: ["/tmp/project"]))
    }

    @Test func readsRootSessionsWithOrWithoutTheBusyColumns() throws {
        for extra in ["", ", time_busy INTEGER, time_idle INTEGER"] {
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("oc-\(UUID().uuidString).db").path
            defer { try? FileManager.default.removeItem(atPath: path) }
            let q = try DatabaseQueue(path: path)
            try q.write { db in
                try db.execute(sql: "CREATE TABLE session_v2(id TEXT, parent_id TEXT, directory TEXT, title TEXT, time_updated INTEGER\(extra))")
                try db.execute(sql: "INSERT INTO session_v2(id, parent_id, directory, title, time_updated) VALUES('a',NULL,'/tmp/a','A',1),('b',NULL,'/tmp/a','B',2),('c','b','/tmp/a','C',3)")
            }
            #expect(try OpenCodeLive.sessions(databasePath: path).map(\.id) == ["b", "a"])
        }
        #expect(try OpenCodeLive.sessions(databasePath: "/nonexistent/opencode.db").isEmpty)
    }
}
