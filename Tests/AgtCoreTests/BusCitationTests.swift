import GRDB
import Testing
@testable import AgtCore

/// A peer agent answered thread #21780b38 from a new thread, #c2fc628a, citing it mid-sentence (2026-12-12): the word
/// vote gave it to another session, and handing the thread over afterwards left the answer behind.
struct BusCitationTests {
    let bus = "peer-acme"
    let now: Int64 = 100_000_000
    let cited = "21780b38-0000", holder = "23349ceb-0000"
    let answer = "Réponse de Victor au fil #21780b38 (cold email) : option 2, une vraie boîte."

    @Test func aSingleMidTextCitationNamesItsSession() {
        #expect(BusThreads.openingCitations(answer).isEmpty)
        #expect(BusThreads.soleCitation(answer) == "21780b38")
    }

    @Test func severalCitationsNameNobody() {
        #expect(BusThreads.soleCitation("On parle des fils #b430d337 et #663a9a84.") == nil)
        #expect(BusThreads.soleCitation("Rien à citer ici.") == nil)
        // The same tag twice is still one citation.
        #expect(BusThreads.soleCitation("Suite du fil #21780b38, voir aussi #21780b38.") == "21780b38")
    }

    /// The answer, already routed to `holder` and read by it, the way the routing left it before the citation counted.
    func routedByWords() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        try q.write { db in
            try db.execute(sql: "INSERT INTO sessions(id) VALUES(?), (?)", arguments: [cited, holder])
            try db.execute(sql: "INSERT INTO live_processes(pid, proc_start, session_id) VALUES(1, 1, ?)", arguments: [cited])
            try db.execute(sql: """
                INSERT INTO bus_messages(bus_id, stream, seq, sender, recipient, thread, ts, text)
                VALUES(?, 'P2P', 193, 'victor@outreach#c2fc628a', 'alice', 'c2fc628a', ?, ?)
                """, arguments: [bus, now - 60_000, answer])
            try db.execute(sql: "INSERT INTO bus_threads(bus_id, thread, claimed_by) VALUES(?, 'c2fc628a', ?)", arguments: [bus, holder])
            let id = try RoomInbox.post(db, room: "\(bus) #c2fc628a", session: holder, author: "victor", text: answer,
                                        now: now - 60_000, source: "bus", ref: "\(bus)/P2P/193")
            try RoomInbox.markDelivered(db, ids: [id], now: now - 59_000)
        }
        return q
    }

    @Test func aMidTextCitationNamesTheSessionAtFirstRouting() throws {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        try q.write { db in
            try db.execute(sql: "INSERT INTO sessions(id) VALUES(?), (?)", arguments: [cited, holder])
            try db.execute(sql: "INSERT INTO live_processes(pid, proc_start, session_id) VALUES(1, 1, ?)", arguments: [holder])
            try db.execute(sql: """
                INSERT INTO bus_messages(bus_id, stream, seq, sender, recipient, thread, ts, text)
                VALUES(?, 'P2P', 193, 'victor@outreach#c2fc628a', 'alice', 'c2fc628a', ?, ?)
                """, arguments: [bus, now - 1000, answer])
            try db.execute(sql: "INSERT INTO bus_threads(bus_id, thread) VALUES(?, 'c2fc628a')", arguments: [bus])
        }
        let rivals = [BusElection.Rival(session: holder, scopes: ["app"], about: "boîte cold email", lastActive: 9)]
        let taken = try q.write { try BusDelivery.claim($0, bus: bus, identity: "alice", session: holder, scopes: ["app"],
                                                         rivals: rivals, now: now) }
        #expect(taken == 0, "the cited session gets it, not the one sharing words with it")
        let kept = try q.read { try RoomInbox.pending($0, session: cited) }
        #expect(kept.map(\.text) == [answer] && kept[0].route?.contains("by name") == true)
    }

    @Test func aThreadRoutedBeforeTheCitationCountedGoesToTheCitedSession() throws {
        let q = try routedByWords()
        let due = try q.read { try BusDelivery.citedHandovers($0, bus: bus, identity: "alice", now: now) }
        #expect(due.map(\.thread) == ["c2fc628a"] && due.first?.to == cited && due.first?.from == holder)
        let n = try q.write { try BusDelivery.hand($0, bus: bus, identity: "alice", thread: "c2fc628a", to: cited, why: due[0].why, now: now) }
        #expect(n == 1)
        #expect(try q.read { try BusDelivery.candidates($0, bus: bus, identity: "alice", thread: "c2fc628a") }.first == cited)
        let pending = try q.read { try RoomInbox.pending($0, session: cited) }
        #expect(pending.map(\.text) == [answer])
        #expect(pending.first?.route?.contains("cites #21780b38") == true)
        #expect(try q.read { try BusDelivery.citedHandovers($0, bus: bus, identity: "alice", now: now) }.isEmpty,
                "a handed thread is never considered again")
    }

    @Test func aThreadStaysWhereItIsWhenItsHolderAnswered() throws {
        // The holder answered the author from its own thread with them.
        let answered = try routedByWords()
        try answered.write { db in
            try db.execute(sql: """
                INSERT INTO bus_messages(bus_id, stream, seq, sender, recipient, thread, ts, text)
                VALUES(?, 'P2P', 194, 'alice@app#23349ceb', 'victor', '23349cebvictor', ?, 'Re #c2fc628a bien noté')
                """, arguments: [bus, now - 30_000])
        }
        #expect(try answered.read { try BusDelivery.citedHandovers($0, bus: bus, identity: "alice", now: now) }.isEmpty)
        // Someone on this Mac wrote in the thread itself.
        let replied = try routedByWords()
        try replied.write { db in
            try db.execute(sql: """
                INSERT INTO bus_messages(bus_id, stream, seq, sender, recipient, thread, ts, text)
                VALUES(?, 'P2P', 195, 'alice@app#99999999', 'victor', 'c2fc628a', ?, 'reçu')
                """, arguments: [bus, now - 20_000])
        }
        #expect(try replied.read { try BusDelivery.citedHandovers($0, bus: bus, identity: "alice", now: now) }.isEmpty)
        // Beyond the delivery window, the thread stays in the app as it is.
        let old = try routedByWords()
        #expect(try old.read { try BusDelivery.citedHandovers($0, bus: bus, identity: "alice", now: now + BusDelivery.window) }.isEmpty)
    }

    @Test func aHandCarriesTheMessagesStillWaitingForAnAnswer() throws {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        try q.write { db in
            try db.execute(sql: "INSERT INTO sessions(id) VALUES('s1aaaaaa-0000'), ('s2bbbbbb-0000')")
            try db.execute(sql: """
                INSERT INTO bus_messages(bus_id, stream, seq, sender, recipient, thread, ts, text) VALUES
                (?, 'S', 1, 'bob@app#bbbb2222', 'alice', 't1', 1000, 'première question'),
                (?, 'S', 2, 'alice@app#s1aaaaaa', 'bob', 't1', 2000, 'réponse'),
                (?, 'S', 3, 'bob@app#bbbb2222', 'alice', 't1', 3000, 'seconde question')
                """, arguments: [bus, bus, bus])
            try db.execute(sql: "INSERT INTO bus_threads(bus_id, thread, claimed_by) VALUES(?, 't1', 's1aaaaaa-0000')", arguments: [bus])
            for (seq, text, at) in [(1, "première question", Int64(1000)), (3, "seconde question", 3000)] {
                let id = try RoomInbox.post(db, room: "\(bus) #t1", session: "s1aaaaaa-0000", author: "bob", text: text,
                                            now: at, source: "bus", ref: "\(bus)/S/\(seq)")
                try RoomInbox.markDelivered(db, ids: [id], now: at + 1)
            }
        }
        let n = try q.write { try BusDelivery.hand($0, bus: bus, identity: "alice", thread: "t1", to: "s2bbbbbb-0000", now: now) }
        #expect(n == 1)
        let pending = try q.read { try RoomInbox.pending($0, session: "s2bbbbbb-0000") }
        #expect(pending.map(\.text) == ["seconde question"], "the question this Mac answered stays behind")
        #expect(pending.first?.route?.contains("already reached another session") == true)
    }

    @Test func grammarWordsDoNotDecideAnElection() {
        let rivals = [
            BusElection.Rival(session: "bus", scopes: ["app"], about: "northwind pour victor", lastActive: 1),
            BusElection.Rival(session: "warmbly", scopes: ["app"], about: "northwind mailroom", lastActive: 2),
        ]
        let e = BusElection.election(rivals, scope: nil, text: "Réponse pour northwind")
        #expect(e?.session == "warmbly", "one topic word each: the most recently active wins, not the one sharing \"pour\"")
        #expect(e?.reason == .words(["northwind"]))
    }
}
