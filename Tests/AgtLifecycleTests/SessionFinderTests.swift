import AgtCore
import Foundation
import GRDB
import Testing

/// The search of iTerm2's toolbelt panel: every session that can still be opened, by name then by message.
@Suite struct SessionFinderTests {
    static let stopped = "a1000000-0000-4000-8000-000000000001"
    static let asleep = "a1000000-0000-4000-8000-000000000002"
    static let open = "a1000000-0000-4000-8000-000000000003"
    static let mentioned = "a1000000-0000-4000-8000-000000000004"
    static let gone = "a1000000-0000-4000-8000-000000000005"

    static func title(_ t: String, _ sid: String) -> String {
        #"{"type":"custom-title","customTitle":"\#(t)","sessionId":"\#(sid)"}"# + "\n"
    }

    func sandbox() throws -> LSandbox {
        let sb = try LSandbox()
        for (sid, name, text) in [(Self.stopped, "Migration Proxmox", "premier"), (Self.asleep, "Réseau proxmox", "deuxième"),
                                  (Self.open, "Proxmox en panne", "troisième"), (Self.mentioned, "Sauvegardes", "le disque du serveur Proxmox est plein"),
                                  (Self.gone, "Ancien proxmox", "cinquième")] {
            try sb.write("p1", sid, [sb.line("u-\(sid)", nil, sid, "début"), sb.line("v-\(sid)", "u-\(sid)", sid, text), Self.title(name, sid)])
        }
        try sb.ingester.fullScan()
        try sb.pool.write { db in
            try db.execute(sql: "INSERT INTO live_processes(pid, proc_start, session_id) VALUES(4242, 1, ?)", arguments: [Self.open])
            try db.execute(sql: "INSERT INTO sleep_states(session_id, slept_at, reason) VALUES(?, 5000, 'manual')", arguments: [Self.asleep])
            try db.execute(sql: "UPDATE session_copies SET state='gone' WHERE session_id=?", arguments: [Self.gone])
        }
        return sb
    }

    @Test func namesComeFirstThenMessagesWithoutUnresumableSessions() throws {
        let sb = try sandbox()
        let f = try sb.pool.read { try Queries.findSessions($0, query: "proxmox") }
        #expect(f.byName.map(\.session.id) == [Self.open, Self.asleep, Self.stopped])
        #expect(f.byMessage.map(\.session.id) == [Self.mentioned])
        #expect(f.byMessage.first?.excerpt?.contains("[Proxmox]") == true)
        #expect(f.total == 4)
        #expect(!f.invalidQuery)
    }

    /// Archived by the user: still found, after the others.
    @Test func archivedSessionsComeLast() throws {
        let sb = try sandbox()
        try sb.pool.write { try SessionArchive.set($0, [Self.asleep], on: true) }
        let f = try sb.pool.read { try Queries.findSessions($0, query: "proxmox") }
        #expect(f.byName.map(\.session.id) == [Self.open, Self.stopped, Self.asleep])
    }

    /// The first prompt counts as a name, but the panel does not show it: the excerpt says why the session is there.
    @Test func aSessionFoundByItsFirstPromptComesWithTheExcerpt() throws {
        let sb = try sandbox()
        let sid = "a1000000-0000-4000-8000-000000000006"
        try sb.write("p1", sid, [sb.line("w1", nil, sid, "Les disques du proxmox sont pleins"), Self.title("Ménage", sid)])
        try sb.ingester.fullScan()
        let f = try sb.pool.read { try Queries.findSessions($0, query: "proxmox") }
        #expect(f.byName.first { $0.session.id == sid }?.excerpt?.contains("[proxmox]") == true)
        #expect(f.byName.first { $0.session.id == Self.open }?.excerpt == nil)
    }

    @Test func aTypedPrefixIsEnough() throws {
        let sb = try sandbox()
        let f = try sb.pool.read { try Queries.findSessions($0, query: "prox") }
        #expect(f.total == 4)
    }

    @Test func blankTextFindsNothing() throws {
        let sb = try sandbox()
        #expect(try sb.pool.read { try Queries.findSessions($0, query: "  ") }.total == 0)
    }

    @Test func operatorsThatDoNotGoTogetherAreReported() throws {
        let sb = try sandbox()
        let f = try sb.pool.read { try Queries.findSessions($0, query: "proxmox AND OR disque") }
        #expect(f.invalidQuery)
        #expect(f.byMessage.isEmpty)
    }

    /// Words in any order, some in the title and others in the project.
    @Test func everyWordOfANameCountsWhateverTheOrder() throws {
        let sb = try sandbox()
        let s = try #require(try sb.pool.read { try Queries.summary($0, id: Self.asleep) })
        #expect(s.matches("proxmox reseau"))
        #expect(s.matches("essai RÉSEAU"))
        #expect(!s.matches("proxmox disque"))
        #expect(s.matches(String(Self.asleep.prefix(8))))
        #expect(s.matches(""))
    }
}
