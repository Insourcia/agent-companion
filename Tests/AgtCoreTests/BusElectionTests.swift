@testable import AgtCore
import Foundation
import GRDB
import Testing

/// A message no session follows goes to one elected session, not to the first one that asks (Victor's audit of
/// 2026-11-28, points 1 to 3).
struct BusElectionTests {
    typealias Rival = BusElection.Rival

    @Test func aTunedSessionWinsThenTheMostRelevantThenTheMostRecent() {
        let app = Rival(session: "app", scopes: ["app"], about: "Refonte du tableau de bord /Users/r/insourcia/app", lastActive: 50)
        let data = Rival(session: "data", scopes: ["data"], about: "Pipeline OCR des bilans /Users/r/insourcia/data", lastActive: 10)
        let any = Rival(session: "any", scopes: ["app", "data"], about: "/Users/r/notes", lastActive: 90)
        // Out of scope: never elected.
        #expect(BusElection.elect([app, data], scope: "data", text: "tableau de bord") == "data")
        // Same scope: the words of the message decide, accents and case ignored.
        #expect(BusElection.elect([app, data, any], scope: nil, text: "Le pipeline OCR échoue sur les BILANS") == "data")
        // No word in common: the most recently active.
        #expect(BusElection.elect([app, data, any], scope: nil, text: "salut") == "any")
        // Tuned to the message's scope: it wins over relevance.
        let tuned = Rival(session: "tuned", scopes: ["app", "accueil"], channels: ["accueil"], about: "", lastActive: 0)
        #expect(BusElection.elect([app, tuned], scope: "accueil", text: "tableau de bord") == "tuned")
        // Nobody in scope, or a session that receives nothing.
        #expect(BusElection.elect([Rival(session: "x", scopes: nil)], scope: nil, text: "x") == nil)
        // Same score: the identifier decides, so every caller elects the same session.
        let a = Rival(session: "a", scopes: ["app"]), b = Rival(session: "b", scopes: ["app"])
        #expect(BusElection.elect([b, a], scope: "app", text: "x") == "a")
    }

    @Test func onlyTheElectedSessionClaimsANewThread() throws {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        let bus = "peer-acme", now: Int64 = 100_000_000
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO bus_messages(bus_id, stream, seq, sender, recipient, thread, ts, text) VALUES(?, 'S', 1, 'bob@x#bbbb2222', 'alice', 't1', ?, 'le pipeline OCR échoue')
                """, arguments: [bus, now - 1000])
            try db.execute(sql: "INSERT INTO bus_threads(bus_id, thread) VALUES(?, 't1')", arguments: [bus])
            try db.execute(sql: "INSERT INTO live_processes(pid, proc_start, session_id) VALUES(1, 1, 'app'), (2, 1, 'data')")
        }
        let rivals = [Rival(session: "app", scopes: ["app"], about: "tableau de bord", lastActive: 99),
                      Rival(session: "data", scopes: ["data"], about: "pipeline ocr", lastActive: 1)]
        func claim(_ sid: String) throws -> Int {
            try q.write { try BusDelivery.claim($0, bus: bus, identity: "alice", session: sid, scopes: [sid], rivals: rivals, now: now) }
        }
        // `app` asks first (a human turn, or its watch): it leaves the thread to `data`.
        #expect(try claim("app") == 0)
        #expect(try q.read { try String.fetchOne($0, sql: "SELECT claimed_by FROM bus_threads WHERE thread='t1'") } == nil)
        #expect(try claim("data") == 1)
        #expect(try q.read { try RoomInbox.pending($0, session: "data") }.map(\.text) == ["le pipeline OCR échoue"])
        // Held now: the next messages of the thread follow it.
        #expect(try claim("app") == 0)
        // Without rivals, the old rule still holds: the first to ask.
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO bus_messages(bus_id, stream, seq, sender, recipient, thread, ts, text) VALUES(?, 'S', 2, 'bob@x#bbbb2222', 'alice', 't2', ?, 'autre')
                """, arguments: [bus, now - 500])
            try db.execute(sql: "INSERT INTO bus_threads(bus_id, thread) VALUES(?, 't2')", arguments: [bus])
        }
        let first = try q.write { try BusDelivery.claim($0, bus: bus, identity: "alice", session: "app", scopes: ["app"], now: now) }
        #expect(first == 1)
    }

    @Test func watchersExpireWhenTheyStopPolling() {
        let w = BusWatchers()
        w.polled("s1", cwd: "/a", now: 1_000)
        w.polled("s2", cwd: nil, now: 5_000)
        #expect(w.active(now: 6_000).map(\.session) == ["s1", "s2"])
        #expect(w.active(now: 1_000 + BusWatchers.stale).map(\.session) == ["s2"])
        w.left("s2")
        #expect(w.active(now: 6_000).isEmpty)
    }

    @Test func aNewIdentifierKeepsTheChannelsOfThePreviousOne() {
        var c = BusChannels()
        c.tune(session: "old", channels: ["accueil"], now: 1_000)
        let moved = c.move(from: ["old"], to: "new", now: 2_000)
        #expect(moved)
        #expect(c.channels(of: "new", now: 2_000) == ["accueil"])
        #expect(c.channels(of: "old", now: 2_000).isEmpty)
        let none = c.move(from: ["absent"], to: "new", now: 2_000)
        #expect(!none)
    }
}
