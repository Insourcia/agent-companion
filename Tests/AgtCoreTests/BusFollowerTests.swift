@testable import AgtCore
import Foundation
import GRDB
import Testing

/// A followed thread stays with its session, closed or asleep, however long ago: the message waits in its queue and the
/// daemon reopens the session. Replays 2026-12-05: the session handling a crawler thread was closed for days, and
/// Victor's question went to a DNS session open in the same folder.
struct BusFollowerTests {
    let bus = "peer-acme", now: Int64 = 1_000_000_000
    let crawler = "da94f0e1-0000", dns = "09d57ca8-0000", agco = "30a5b17c-0000"
    let day: Int64 = 86_400_000

    func setUp() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        try q.write { db in
            try db.execute(sql: "INSERT INTO projects(id, cwd) VALUES(1, '/w/northwind'), (2, '/w/agent-companion')")
            try db.execute(sql: """
                INSERT INTO sessions(id, project_id, cc_custom_title, last_message_at) VALUES
                (?, 1, 'Crawler sur le serveur data', ?), (?, 1, 'Problème DNS mise en prod', ?), (?, 2, 'Agent Companion', ?)
                """, arguments: [crawler, now - 5 * day, dns, now - 60_000, agco, now - 60_000])
            try db.execute(sql: "INSERT INTO live_processes(pid, proc_start, session_id) VALUES(1, 1, ?), (2, 1, ?)", arguments: [dns, agco])
            try db.execute(sql: "INSERT INTO bus_threads(bus_id, thread, claimed_by, handed_at) VALUES(?, 't1', ?, ?)",
                           arguments: [bus, crawler, now - 6 * day])
            try db.execute(sql: """
                INSERT INTO bus_messages(bus_id, stream, seq, sender, recipient, thread, ts, text, scope) VALUES
                (?, 'S', 1, 'alice@agco#30a5b17c', 'bob', 't1', ?, 'Thread filing test from the app session', NULL),
                (?, 'S', 2, 'alice@northwind#da94f0e1', 'bob', 't1', ?, 'Réseau en place : gluetun joignable depuis le conteneur du crawl', 'infra')
                """, arguments: [bus, now - 6 * day, bus, now - 5 * day])
        }
        return q
    }

    func receive(_ q: DatabaseQueue, seq: Int, _ text: String, at: Int64) throws {
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO bus_messages(bus_id, stream, seq, sender, recipient, thread, ts, text, scope)
                VALUES(?, 'S', ?, 'bob@northwind#663a9a84', 'alice', 't1', ?, ?, 'all')
                """, arguments: [bus, seq, at, text])
        }
    }

    func claim(_ q: DatabaseQueue, _ sid: String) throws -> Int {
        try q.write { try BusDelivery.claim($0, bus: bus, identity: "alice", session: sid, scopes: ["northwind", "infra"], now: now) }
    }

    func pending(_ q: DatabaseQueue, _ sid: String) throws -> [String] {
        try q.read { try RoomInbox.pending($0, session: sid) }.map(\.text)
    }

    @Test func aFollowerClosedForDaysKeepsItsThread() throws {
        let q = try setUp()
        try receive(q, seq: 3, "Quelle machine peut porter le crawl, 15 M de pages par trimestre ?", at: now - 100_000)
        #expect(try claim(q, dns) == 0, "an open session of the same folder does not take the thread")
        #expect(try claim(q, agco) == 0, "nor an open session that once wrote in it")
        #expect(try pending(q, crawler) == ["Quelle machine peut porter le crawl, 15 M de pages par trimestre ?"])
        let row = try #require(try q.read { try Row.fetchOne($0, sql: "SELECT claimed_by, handed_at FROM bus_threads WHERE thread='t1'") })
        #expect(row["claimed_by"] as String? == crawler)
        #expect(row["handed_at"] as Int64? == now - 6 * day, "the hand stays with the session it was given to")
        #expect(try claim(q, dns) == 0, "routed once: the queued message is nobody else's")
    }

    @Test func aMessageArrivingGoesToTheClosedFollower() throws {
        let q = try setUp()
        let text = "Quelle machine peut porter le crawl ?"
        let to = try q.read { try BusDelivery.arrival($0, bus: bus, identity: "alice", thread: "t1", text: text, rivals: nil, now: now) }
        #expect(to?.session == crawler && to?.why == nil)
        let nobody = try q.read { try BusDelivery.arrival($0, bus: bus, identity: "alice", thread: "t9", text: text, rivals: nil, now: now) }
        #expect(nobody == nil, "a thread nobody follows is left to the first session that claims it")
    }

    @Test func theDaemonReopensTheFollowerForAMessageThatCallsForAnAnswer() throws {
        let q = try setUp()
        try receive(q, seq: 3, "\(RoomInbox.infoMarker) passe de nuit relancée", at: now - 200_000)
        try receive(q, seq: 5, "Re #663a9a84 \(RoomInbox.infoMarker) passe finie", at: now - 200_000)
        _ = try claim(q, dns)
        #expect(try q.read { try BusDelivery.wakeups($0, now: now) }.isEmpty, "[info] alone wakes no one")
        try receive(q, seq: 4, "Quelle machine peut porter le crawl ?", at: now - 10_000)
        _ = try claim(q, dns)
        #expect(try q.read { try BusDelivery.wakeups($0, now: now) }.isEmpty, "not before the grace delay")
        let later = now + BusDelivery.wakeGrace
        let due = try q.read { try BusDelivery.wakeups($0, now: later) }
        let newest = try #require(try q.read { try Int64.fetchOne($0, sql: "SELECT max(id) FROM room_inbox WHERE session_id=?", arguments: [crawler]) })
        #expect(due == [BusDelivery.Wakeup(session: crawler, newest: newest, author: "bob", room: "\(bus) #t1")])

        try q.write { try $0.execute(sql: "UPDATE sessions SET last_message_at=? WHERE id=?", arguments: [later - 1000, crawler]) }
        #expect(try q.read { try BusDelivery.wakeups($0, now: later) }.isEmpty, "resumed by hand a moment ago: left alone")
        try q.write { try $0.execute(sql: "UPDATE sessions SET last_message_at=? WHERE id=?", arguments: [now - 5 * day, crawler]) }
        try q.write { try $0.execute(sql: "INSERT INTO live_processes(pid, proc_start, session_id) VALUES(3, 1, ?)", arguments: [crawler]) }
        #expect(try q.read { try BusDelivery.wakeups($0, now: later) }.isEmpty, "running: its watch takes the message")
        try q.write { try $0.execute(sql: "DELETE FROM live_processes WHERE session_id=?", arguments: [crawler]) }
        try q.write { try $0.execute(sql: "UPDATE sessions SET deleted_at=1 WHERE id=?", arguments: [crawler]) }
        #expect(try q.read { try BusDelivery.wakeups($0, now: later) }.isEmpty, "a deleted session cannot be reopened")
        try q.write { try $0.execute(sql: "UPDATE sessions SET deleted_at=NULL WHERE id=?", arguments: [crawler]) }
        #expect(try q.read { try BusDelivery.wakeups($0, now: later) }.count == 1)
        #expect(try q.read { try BusDelivery.wakeups($0, now: now + BusDelivery.window) }.isEmpty, "too old")
    }

    /// The routing never passes a hand on: the session it picks holds the thread like any claim, behind the writers.
    @Test func aHolderChosenByTheRoutingDoesNotInheritTheHand() throws {
        let q = try setUp()
        try q.write { db in
            try BusDelivery.setHolder(db, bus: bus, thread: "t1", session: crawler)
            #expect(try Int64.fetchOne(db, sql: "SELECT handed_at FROM bus_threads WHERE thread='t1'") != nil)
            try BusDelivery.setHolder(db, bus: bus, thread: "t1", session: dns)
            #expect(try Int64.fetchOne(db, sql: "SELECT handed_at FROM bus_threads WHERE thread='t1'") == nil)
        }
        #expect(try q.read { try BusDelivery.follower($0, bus: bus, identity: "alice", thread: "t1") } == crawler,
                "the session that wrote last comes before a mere claim")
        // The handed session is deleted: the thread goes back to the sessions that wrote in it.
        try q.write { db in
            _ = try BusDelivery.hand(db, bus: bus, identity: "alice", thread: "t1", to: dns, now: now)
            try db.execute(sql: "UPDATE sessions SET deleted_at=1 WHERE id=?", arguments: [dns])
            try db.execute(sql: "DELETE FROM live_processes WHERE session_id=?", arguments: [dns])
        }
        #expect(try q.read { try BusDelivery.follower($0, bus: bus, identity: "alice", thread: "t1") } == crawler)
    }
}
