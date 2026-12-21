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
        // Out of scope: never elected, even when the words match.
        #expect(BusElection.elect([app, data], scope: "data", text: "tableau de bord") == nil)
        #expect(BusElection.elect([app, data], scope: "data", text: "tableau de bord et pipeline") == "data")
        // Same scope: the words of the message decide, accents and case ignored.
        #expect(BusElection.elect([app, data, any], scope: nil, text: "Le pipeline OCR échoue sur les BILANS") == "data")
        // No word in common and no particular scope: nobody, the thread stays free in the app.
        #expect(BusElection.elect([app, data, any], scope: nil, text: "salut") == nil)
        // No word in common, even within a scope: nobody.
        #expect(BusElection.elect([app, data, any], scope: "app", text: "salut") == nil)
        // Tuned to the message's scope: it wins over relevance.
        let tuned = Rival(session: "tuned", scopes: ["app", "accueil"], channels: ["accueil"], about: "", lastActive: 0)
        #expect(BusElection.elect([app, tuned], scope: "accueil", text: "tableau de bord") == "tuned")
        // Nobody in scope, or a session that receives nothing.
        #expect(BusElection.elect([Rival(session: "x", scopes: nil)], scope: nil, text: "x") == nil)
        // Same score: the identifier decides, so every caller elects the same session.
        let a = Rival(session: "a", scopes: ["app"], about: "carte"), b = Rival(session: "b", scopes: ["app"], about: "carte")
        #expect(BusElection.elect([b, a], scope: "app", text: "la carte") == "a")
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

    /// 2026-12-21: `max_server_memory_usage` gave "usage" and sent a ClickHouse incident to the /usage page session.
    @Test func snakeCaseIdentifiersStayOneWord() {
        let w = BusElection.words("plafond max_server_memory_usage, modèle annonces_agg")
        #expect(w.contains("max_server_memory_usage") && w.contains("annonces_agg"))
        #expect(!w.contains("usage") && !w.contains("memory"))
        let usage = Rival(session: "usage", scopes: ["app"], about: "Page usage insourcia.io", lastActive: 99)
        #expect(BusElection.elect([usage], scope: "app", text: "Silver prod : max_server_memory_usage atteint par annonces_agg") == nil)
    }

    @Test func acronymsCountAsTopicWords() {
        let w = BusElection.words("L'OCR des actes, clé B2 et compte CH : à faire")
        #expect(w.isSuperset(of: ["ocr", "actes", "b2", "ch", "compte", "faire"]))
        #expect(!w.contains("des") && !w.contains("et") && !w.contains("cle"))
        let ocr = Rival(session: "ocr", scopes: ["app"], about: "OCR local sur PC gaming", lastActive: 1)
        let dark = Rival(session: "dark", scopes: ["app"], about: "Lisibilité du dark mode", lastActive: 99)
        #expect(BusElection.election([dark, ocr], scope: "all", text: "L'OCR des actes passe en v3")?.session == "ocr")
    }

    /// The OCR topic taken over on 2026-11-28: its session slept, an unrelated live one got the thread.
    @Test func aSleepingSessionTunedToTheTopicKeepsIt() throws {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        let bus = "peer-acme", now: Int64 = 100_000_000
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO bus_messages(bus_id, stream, seq, sender, recipient, thread, ts, text, scope)
                VALUES(?, 'S', 1, 'bob@data#bbbb2222', 'alice', 't1', ?, 'L''OCR des actes passe en v3', 'app')
                """, arguments: [bus, now - 1000])
            try db.execute(sql: "INSERT INTO bus_threads(bus_id, thread) VALUES(?, 't1')", arguments: [bus])
            try db.execute(sql: "INSERT INTO live_processes(pid, proc_start, session_id) VALUES(1, 1, 'dark')")
        }
        let rivals = [Rival(session: "dark", scopes: ["app"], about: "Lisibilité du dark mode", lastActive: 99),
                      Rival(session: "ocr", scopes: ["app", "ocr"], channels: ["ocr"], about: "OCR local", lastActive: 1,
                            asleep: true)]
        let taken = try q.write { try BusDelivery.claim($0, bus: bus, identity: "alice", session: "dark", scopes: ["app"],
                                                         rivals: rivals, now: now) }
        #expect(taken == 0, "the live session leaves the topic to the sleeping one")
        let kept = try q.read { try RoomInbox.pending($0, session: "ocr") }
        #expect(kept.map(\.text) == ["L'OCR des actes passe en v3"])
        #expect(kept.first?.route?.contains("asleep") == true)
        #expect(try q.read { try String.fetchOne($0, sql: "SELECT claimed_by FROM bus_threads WHERE thread='t1'") } == "ocr")
        // Delivered on its next turn with the reason above the message.
        let text = RoomInbox.context(kept)?.text ?? ""
        #expect(text.contains("Routing: kept for you while you were asleep"))
        // A sleeping session not tuned to the topic is never handed it, and the live one shares no word: nobody.
        let other = Rival(session: "z", scopes: ["app"], about: "OCR", lastActive: 1, asleep: true)
        #expect(BusElection.election([rivals[0], other], scope: "app", text: "OCR") == nil)
    }

    @Test func aThreadGivenByHandStaysWithItsNewSession() throws {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        let bus = "peer-acme", now: Int64 = 100_000_000
        try q.write { db in
            try db.execute(sql: "INSERT INTO sessions(id) VALUES('s1aaaaaa-0000'), ('s2bbbbbb-0000')")
            try db.execute(sql: """
                INSERT INTO bus_messages(bus_id, stream, seq, sender, recipient, thread, ts, text) VALUES
                (?, 'S', 1, 'alice@app#s1aaaaaa', 'bob', 't1', ?, 'question'),
                (?, 'S', 2, 'bob@app#bbbb2222', 'alice', 't1', ?, 'réponse')
                """, arguments: [bus, now - 2000, bus, now - 1000])
            try db.execute(sql: "INSERT INTO bus_threads(bus_id, thread) VALUES(?, 't1')", arguments: [bus])
            _ = try RoomInbox.post(db, room: "\(bus) #t1", session: "s1aaaaaa-0000", author: "bob", text: "réponse",
                                   now: now - 1000, source: "bus", ref: "\(bus)/S/2")
        }
        #expect(try q.read { try BusDelivery.candidates($0, bus: bus, identity: "alice", thread: "t1") }.first == "s1aaaaaa-0000")
        let moved = try q.write { try BusDelivery.hand($0, bus: bus, identity: "alice", thread: "t1", to: "s2bbbbbb-0000", now: now) }
        #expect(moved == 1)
        #expect(try q.read { try BusDelivery.candidates($0, bus: bus, identity: "alice", thread: "t1") }.first == "s2bbbbbb-0000")
        #expect(try q.read { try RoomInbox.pending($0, session: "s2bbbbbb-0000") }.map(\.text) == ["réponse"])
        #expect(try q.read { try RoomInbox.pending($0, session: "s1aaaaaa-0000") }.isEmpty)
    }

    @Test func aMessageNamingASessionGoesToIt() throws {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        let bus = "peer-acme", now: Int64 = 100_000_000
        try q.write { db in
            try db.execute(sql: "INSERT INTO sessions(id) VALUES('5a2b3c4d-0000'), ('live0000-0000')")
            try db.execute(sql: """
                INSERT INTO bus_messages(bus_id, stream, seq, sender, recipient, thread, ts, text, scope)
                VALUES(?, 'S', 1, 'bob@data#bbbb2222', 'alice', 't1', ?, 'Re #5a2b3c4d la suite du chantier', 'app')
                """, arguments: [bus, now - 1000])
            try db.execute(sql: "INSERT INTO bus_threads(bus_id, thread) VALUES(?, 't1')", arguments: [bus])
            try db.execute(sql: "INSERT INTO live_processes(pid, proc_start, session_id) VALUES(1, 1, 'live0000-0000')")
        }
        let rivals = [Rival(session: "live0000-0000", scopes: ["app"], about: "chantier", lastActive: 9)]
        let taken = try q.write { try BusDelivery.claim($0, bus: bus, identity: "alice", session: "live0000-0000",
                                                         scopes: ["app"], rivals: rivals, now: now) }
        #expect(taken == 0, "named for another session, even asleep")
        let kept = try q.read { try RoomInbox.pending($0, session: "5a2b3c4d-0000") }
        #expect(kept.count == 1 && kept[0].route?.contains("by name") == true)
    }

    @Test func aWakeUpSaysWhenTheMessageArrived() {
        let at: Int64 = 1_764_416_520_000   // 2025-11-29 11:42 UTC
        #expect(RoomInbox.arrivalLine(at, timeZone: TimeZone(identifier: "UTC")!).hasSuffix("[11:42]"))
        let p = RoomInbox.Pending(id: 1, room: "peer-acme #t1", author: "bob", text: "hello", createdAt: at, source: "bus")
        #expect(RoomInbox.wakeContext([p])?.text.hasPrefix("📬 ") == true)
    }

    @Test func aTruncatedBusMessageSaysWhereToReadTheRest() {
        let long = String(repeating: "x", count: RoomInbox.maxMessageChars + 10)
        let p = RoomInbox.Pending(id: 1, room: "peer-acme #t1", author: "bob", text: long, createdAt: 1, source: "bus")
        let text = RoomInbox.context([p])?.text ?? ""
        #expect(text.contains("agco bus show #t1 --bus peer-acme"))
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
