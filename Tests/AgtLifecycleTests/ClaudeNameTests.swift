import AgtCore
import AgtIngest
@testable import AgtLifecycle
import Foundation
import GRDB
import Testing

/// Un seul nom par session : renommer dans l'app écrit le nom dans Claude Code, sur des transcripts synthétiques.
@Suite(.serialized) struct ClaudeNameTests {
    let N1 = "cccccccc-1111-4111-8111-000000000001"

    func lines(_ path: URL) throws -> [[String: Any]] {
        try String(contentsOf: path, encoding: .utf8).split(separator: "\n").map {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
        }
    }

    @Test func renameWritesTheNameIntoClaudeCode() throws {
        let sb = try LSandbox()
        try sb.write("p1", N1, [sb.line("u1", nil, N1, "premier")])
        try sb.ingester.fullScan()
        try sb.pool.write { try ClaudeName.write($0, session: N1, name: "Reprise du skill job-search") }

        let last = try #require(try lines(sb.file("p1", N1)).last)
        #expect(last["type"] as? String == "custom-title")
        #expect(last["customTitle"] as? String == "Reprise du skill job-search")
        #expect(last["sessionId"] as? String == N1)
        let json = sb.dir("p1").appendingPathComponent("\(N1)/custom-title.json")
        #expect(try String(contentsOf: json, encoding: .utf8).contains("Reprise du skill job-search"))

        let s = try #require(try sb.pool.read { try Queries.summary($0, id: N1) })
        #expect(s.title == "Reprise du skill job-search")
        #expect(s.titleOrigin == .claude)
        // Le relevé suivant relit la même ligne sans rien changer.
        try sb.ingester.fullScan()
        #expect(try sb.pool.read { try Queries.summary($0, id: N1) }?.title == "Reprise du skill job-search")
    }

    @Test func anUnfinishedLastLineIsClosedFirst() throws {
        let sb = try LSandbox()
        try sb.write("p1", N1, [sb.line("u1", nil, N1, "premier")])
        try sb.ingester.fullScan()
        let h = try FileHandle(forWritingTo: sb.file("p1", N1))
        try h.seekToEnd(); try h.write(contentsOf: Data(#"{"type":"user","uuid":"u2""#.utf8)); try h.close()
        try sb.pool.write { try ClaudeName.write($0, session: N1, name: "Nom") }
        let raw = try String(contentsOf: sb.file("p1", N1), encoding: .utf8)
        #expect(raw.hasSuffix("\n"))
        #expect(raw.split(separator: "\n").last?.hasPrefix(#"{"customTitle":"Nom""#) == true)
    }

    @Test func anOpenSessionIsRenamedInItsTab() throws {
        let sb = try LSandbox()
        try sb.write("p1", N1, [sb.line("u1", nil, N1, "premier")])
        try sb.ingester.fullScan()
        try sb.pool.write {
            try $0.execute(sql: "INSERT INTO live_processes(pid, proc_start, session_id) VALUES(4242, 1, ?)", arguments: [N1])
        }
        #expect(throws: AgtError.self) { try sb.pool.write { try ClaudeName.write($0, session: N1, name: "Nom") } }
        #expect(try lines(sb.file("p1", N1)).count == 1)
    }

    @Test func theNameOfClaudeCodeWinsOverTheProposedTitle() throws {
        let sb = try LSandbox()
        try sb.write("p1", N1, [sb.line("u1", nil, N1, "premier"),
                                #"{"type":"custom-title","customTitle":"RJ · Reprise du skill job-search","sessionId":"\#(N1)"}"# + "\n"])
        try sb.ingester.fullScan()
        try sb.pool.write {
            try $0.execute(sql: "INSERT INTO text_fields(session_id, field, generated_value, generated_at) VALUES(?, 'titre', 'Recherche d''emploi', 1)",
                           arguments: [N1])
        }
        let s = try #require(try sb.pool.read { try Queries.summary($0, id: N1) })
        #expect(s.title == "RJ · Reprise du skill job-search")
        #expect(s.otherNames?.contains("Recherche d'emploi") == true)
        #expect(s.matches("job"))
        #expect(s.matches("RECHERCHE D'EMPLOI"))
        #expect(s.matches("reprise du skill job"))
        #expect(!s.matches("notion"))
    }

    @Test func anEarlierAppRenameReachesClaudeCodeOnceTheSessionStops() throws {
        let sb = try LSandbox()
        try sb.write("p1", N1, [sb.line("u1", nil, N1, "premier"),
                                #"{"type":"custom-title","customTitle":"RJ · Reprise du skill job-search","sessionId":"\#(N1)"}"# + "\n"])
        try sb.ingester.fullScan()
        try sb.pool.write { db in
            try db.execute(sql: "INSERT INTO text_fields(session_id, field, user_value, user_at) VALUES(?, 'titre', 'Recherche d''emploi', 1)",
                           arguments: [N1])
            try db.execute(sql: "INSERT INTO live_processes(pid, proc_start, session_id) VALUES(4242, 1, ?)", arguments: [N1])
        }
        // Ouverte : rien n'est écrit, l'app montre le nom choisi et le signale.
        #expect(try sb.pool.write { try ClaudeName.flushPending($0) }.isEmpty)
        let open = try #require(try sb.pool.read { try Queries.summary($0, id: N1) })
        #expect(open.title == "Recherche d'emploi")
        #expect(open.titleOrigin == .utilisateur)

        try sb.pool.write { try $0.execute(sql: "DELETE FROM live_processes") }
        #expect(try sb.pool.write { try ClaudeName.flushPending($0) } == [N1])
        #expect(try lines(sb.file("p1", N1)).last?["customTitle"] as? String == "Recherche d'emploi")
        let s = try #require(try sb.pool.read { try Queries.summary($0, id: N1) })
        #expect(s.title == "Recherche d'emploi")
        #expect(s.titleOrigin == .claude)
        #expect(try sb.count("SELECT count(*) FROM text_fields WHERE user_value IS NOT NULL") == 0)
    }
}
