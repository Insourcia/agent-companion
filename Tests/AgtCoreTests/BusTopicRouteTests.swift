@testable import AgtCore
import Foundation
import GRDB
import Testing

/// A remote session writes all its messages in one thread, whatever the topic (2026-11-30: a question on the team bus
/// arrived in the thread of a map question, and the map session got it). Each message goes to the session of its topic,
/// the thread's holder unchanged.
struct BusTopicRouteTests {
    typealias Rival = BusElection.Rival
    let bus = "peer-acme", now: Int64 = 100_000_000
    let map = "map00000-0000", agco = "agco0000-0000"

    func setUp() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        try q.write { db in
            try db.execute(sql: "INSERT INTO sessions(id, cc_ai_title) VALUES(?, 'Carte des établissements'), (?, 'Agent Companion')",
                           arguments: [map, agco])
            try db.execute(sql: "INSERT INTO live_processes(pid, proc_start, session_id) VALUES(1, 1, ?), (2, 1, ?)", arguments: [map, agco])
            try db.execute(sql: "INSERT INTO bus_threads(bus_id, thread) VALUES(?, 't1')", arguments: [bus])
        }
        return q
    }

    func receive(_ q: DatabaseQueue, seq: Int, _ text: String, from sender: String = "bob@app#bbbb2222", at: Int64) throws {
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO bus_messages(bus_id, stream, seq, sender, recipient, thread, ts, text, scope) VALUES(?, 'S', ?, ?, ?, 't1', ?, ?, 'app')
                """, arguments: [bus, seq, sender, sender.hasPrefix("alice") ? "bob" : "alice", at, text])
        }
    }

    /// Rivals seen from `me`: the other one busy with a turn, holding its channel.
    func rivals(_ me: String) -> [Rival] {
        let mapR = Rival(session: map, scopes: ["app"], about: "Carte des établissements protomaps", lastActive: 5, busy: me != map)
        let agcoR = Rival(session: agco, scopes: ["agco"], channels: ["agco"], about: "Agent Companion", lastActive: 9, busy: me != agco)
        return [mapR, agcoR]
    }

    func claim(_ q: DatabaseQueue, _ sid: String) throws -> [String] {
        _ = try q.write { try BusDelivery.claim($0, bus: bus, identity: "alice", session: sid, scopes: sid == map ? ["app"] : ["agco"],
                                                rivals: rivals(sid), now: now) }
        let got = try q.read { try RoomInbox.pending($0, session: sid) }
        try q.write { db in try db.execute(sql: "UPDATE room_inbox SET delivered_at=? WHERE session_id=?", arguments: [now, sid]) }
        return got.map(\.text)
    }

    @Test func aQuestionNamingAChannelGoesToItsSessionAndTheThreadStays() throws {
        let q = try setUp()
        try receive(q, seq: 1, "Fond de carte Protomaps : héberger le fichier PMTiles de 87 Mo ?", at: now - 9000)
        #expect(try claim(q, agco).isEmpty)
        #expect(try claim(q, map).count == 1)
        #expect(try q.read { try String.fetchOne($0, sql: "SELECT claimed_by FROM bus_threads WHERE thread='t1'") } == map)

        // Same thread, another topic: the channel the other session holds.
        try receive(q, seq: 2, "Autre question : l'ancien bus NATS est coupé et remplacé par agco. Tu es passé à agco ?", at: now - 8000)
        #expect(try claim(q, map).isEmpty, "the map session leaves it")
        let routed = try q.read { try Row.fetchOne($0, sql: "SELECT session_id, route FROM room_inbox WHERE ref=?", arguments: ["\(bus)/S/2"]) }
        #expect(routed == nil, "not posted before the agco session asks: it is busy, its watch takes it")
        #expect(try claim(q, agco) == ["Autre question : l'ancien bus NATS est coupé et remplacé par agco. Tu es passé à agco ?"])
        let route = try q.read { try String.fetchOne($0, sql: "SELECT route FROM room_inbox WHERE ref=?", arguments: ["\(bus)/S/2"]) }
        #expect(route?.contains("“agco”") == true)
        #expect(try q.read { try String.fetchOne($0, sql: "SELECT claimed_by FROM bus_threads WHERE thread='t1'") } == map)

        // The agco session answers in the thread: it is now its most recent writer on this Mac.
        try receive(q, seq: 3, "Re #bbbb2222 Oui, passé à agco. Vas-y pour la MR sur CLAUDE.md et INSOURCIA.md", from: "alice@ac#agco0000", at: now - 7000)
        // A map follow-up goes back to the map session, words of its part of the thread.
        try receive(q, seq: 4, "Pour le PMTiles, R2 ou nginx sur la VM ?", at: now - 6000)
        #expect(try claim(q, agco).isEmpty)
        let back = try claim(q, map)
        #expect(back == ["Pour le PMTiles, R2 ou nginx sur la VM ?"])
        let why = try q.read { try String.fetchOne($0, sql: "SELECT route FROM room_inbox WHERE ref=?", arguments: ["\(bus)/S/4"]) }
        #expect(why?.contains("pmtiles") == true)
        // A bus follow-up stays with the agco session, which wrote last.
        try receive(q, seq: 5, "MR faite pour CLAUDE.md et INSOURCIA.md", at: now - 5000)
        #expect(try claim(q, map).isEmpty)
        #expect(try claim(q, agco) == ["MR faite pour CLAUDE.md et INSOURCIA.md"])
    }

    /// 2026-12-05: "Re #6b7601bc … l'essai staging de dimanche" went to the session holding the channel "essai-reveil".
    @Test func aChannelIsNamedByAllItsWordsAndAReplyToTheThreadStaysInIt() throws {
        let q = try setUp()
        func claimWith(_ sid: String, channel: String) throws -> [String] {
            var rs = rivals(sid)
            rs[1] = Rival(session: agco, scopes: ["agco"], channels: [channel], about: "Agent Companion", lastActive: 9, busy: sid != agco)
            _ = try q.write { try BusDelivery.claim($0, bus: bus, identity: "alice", session: sid, scopes: sid == map ? ["app"] : ["agco"],
                                                    rivals: rs, now: now) }
            let got = try q.read { try RoomInbox.pending($0, session: sid) }
            try q.write { db in try db.execute(sql: "UPDATE room_inbox SET delivered_at=? WHERE session_id=?", arguments: [now, sid]) }
            return got.map(\.text)
        }
        try receive(q, seq: 1, "Fond de carte Protomaps : héberger le fichier PMTiles ?", at: now - 9000)
        #expect(try claimWith(map, channel: "essai-reveil").count == 1)
        // One word of the channel only: still the thread's topic.
        let one = "Pour l'essai staging de dimanche, le PMTiles est prêt ?"
        try receive(q, seq: 2, one, at: now - 8000)
        #expect(try claimWith(agco, channel: "essai-reveil").isEmpty)
        #expect(try claimWith(map, channel: "essai-reveil") == [one])
        // All its words, but an explicit reply to this thread: it stays too.
        try q.write { db in try db.execute(sql: "UPDATE bus_threads SET thread='6b7601bc' WHERE thread='t1'") }
        try q.write { db in try db.execute(sql: "UPDATE bus_messages SET thread='6b7601bc'") }
        let reply = "Re #6b7601bc l'essai du réveil est prévu dimanche"
        try q.write { db in
            try db.execute(sql: """
                INSERT INTO bus_messages(bus_id, stream, seq, sender, recipient, thread, ts, text, scope) VALUES(?, 'S', 3, 'bob@app#bbbb2222', 'alice', '6b7601bc', ?, ?, 'app')
                """, arguments: [bus, now - 7000, reply])
        }
        #expect(try claimWith(agco, channel: "essai-reveil").isEmpty)
        #expect(try claimWith(map, channel: "essai-reveil") == [reply])
    }

    @Test func aThreadWithOneTopicKeepsTheUsualRule() throws {
        let q = try setUp()
        try receive(q, seq: 1, "Fond de carte Protomaps : héberger le fichier PMTiles ?", at: now - 9000)
        #expect(try claim(q, map).count == 1)
        // No channel named, one session in the thread: the follow-up goes to it, whatever its words.
        try receive(q, seq: 2, "Et pour la clé B2 du worker ?", at: now - 8000)
        #expect(try claim(q, agco).isEmpty)
        #expect(try claim(q, map) == ["Et pour la clé B2 du worker ?"])
        // A channel the thread already talked about is not another topic.
        try receive(q, seq: 3, "Je l'ai envoyé par agco", at: now - 7000)
        try q.write { db in
            try db.execute(sql: "UPDATE room_inbox SET text='Envoyé par agco' WHERE session_id=?", arguments: [map])
            try db.execute(sql: "UPDATE bus_messages SET text='Protomaps envoyé par agco' WHERE seq=1")
        }
        #expect(try claim(q, agco).isEmpty)
        #expect(try claim(q, map) == ["Je l'ai envoyé par agco"])
    }

    /// 2026-11-30: the session that handled the OCR the day before outscored the one following the thread, and took
    /// Victor's go. Words both parts have set neither apart, and the follower keeps the message without a clear margin.
    @Test func aTopicHandedToAnotherSessionStaysWithIt() throws {
        let q = try setUp()
        try receive(q, seq: 1, "Essai staging OCR calque de la carte réussi : SHA1 identique sur 60 actes, rien à reprendre", at: now - 9000)
        #expect(try claim(q, map).count == 1)
        try receive(q, seq: 2, "Deuxième relance OCR calque : promote ocr-worker fait une fois le GRANT posé, PC allumé", at: now - 8500)
        #expect(try claim(q, map).count == 1)
        // The agco session takes the topic over: it writes the next step in the thread.
        try receive(q, seq: 3, "Re #bbbb2222 Je reprends le calque OCR : trois gestes, créer la table, poser le GRANT, régler le PC",
                    from: "alice@ac#agco0000", at: now - 8000)
        // The map session's part shares more words with the go (sha1, rien, promote, worker, fois) than the agco
        // session's own part (trois, gestes, table), but not more than twice as many: the follower keeps it.
        let go = "Go pour allumer le calque OCR une fois les trois gestes faits (table, GRANT, PC réglé + promote ocr-worker). Rien d'autre, SHA1 déjà vu"
        try receive(q, seq: 5, go, at: now - 6000)
        #expect(try claim(q, map).isEmpty)
        #expect(try claim(q, agco) == [go])
    }

    /// 2026-11-30: a message routed to another session was routed again at every poll of every watch, for 6 hours.
    /// Once it sits in a queue, it is nobody else's, even when the thread changes hands.
    @Test func aMessageInAQueueIsNotRoutedAgain() throws {
        let q = try setUp()
        try receive(q, seq: 1, "Fond de carte Protomaps : héberger le fichier PMTiles ?", at: now - 9000)
        #expect(try claim(q, map).count == 1)
        try q.write { db in
            try db.execute(sql: "UPDATE bus_threads SET claimed_by=?, handed_at=? WHERE thread='t1'", arguments: [agco, now - 100])
        }
        #expect(try claim(q, agco).isEmpty)
        #expect(try q.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM room_inbox WHERE ref=?", arguments: ["\(bus)/S/1"]) } == 1)
    }

    @Test func aBusySessionOnlyCompetesOnItsChannel() {
        let idle = Rival(session: "idle", scopes: ["app"], about: "tableau de bord", lastActive: 1)
        let busy = Rival(session: "busy", scopes: ["app", "ocr"], channels: ["ocr"], about: "tableau de bord OCR", lastActive: 9, busy: true)
        #expect(BusElection.elect([idle, busy], scope: "app", text: "le tableau de bord rame") == "idle")
        #expect(BusElection.elect([idle, busy], scope: "app", text: "l'OCR du tableau de bord") == "busy")
    }

    @Test func anotherOpenSessionsThreadIsFlagged() throws {
        let q = try setUp()
        try receive(q, seq: 1, "Fond de carte Protomaps", at: now - 9000)
        _ = try claim(q, map)
        let parts = try q.read { try BusDelivery.participants($0, bus: bus, identity: "alice", thread: "t1") }
        let fromAgco = try q.read { try BusDelivery.followedElsewhere($0, bus: bus, identity: "alice", thread: "t1", session: agco) }
        let fromMap = try q.read { try BusDelivery.followedElsewhere($0, bus: bus, identity: "alice", thread: "t1", session: map) }
        #expect(parts == [map])
        #expect(fromAgco == map)
        #expect(fromMap == nil)
        // Its session closed: nobody is flagged any more.
        try q.write { db in try db.execute(sql: "DELETE FROM live_processes WHERE session_id=?", arguments: [map]) }
        let closed = try q.read { try BusDelivery.followedElsewhere($0, bus: bus, identity: "alice", thread: "t1", session: agco) }
        #expect(closed == nil)
    }
}

