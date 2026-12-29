import AgtBus
import AgtCore
import Foundation
import GRDB
import Testing

/// Synthetic fixtures: no real message from the team bus.
@Suite struct BusTests {
    func tempDir() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("agco-bus-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    func bus(_ dir: URL) -> BusConfig {
        BusConfig(name: "essai", identity: "alice", url: "nats://127.0.0.1:1", stream: "AGENTS", marker: "", dir: dir, home: dir, local: true)
    }

    @Test func envelopeParsesSenderScopeAndMultilineText() throws {
        let e = try #require(BusEnvelope.parse("2026-11-21 bob@data#1234abcd>alice [infra]: première ligne\nseconde: ligne"))
        #expect(e.senderName == "bob")
        #expect(e.senderRepo == "data")
        #expect(e.senderTag == "1234abcd")
        #expect(e.recipient == "alice")
        #expect(e.scope == "infra")
        #expect(e.text == "première ligne\nseconde: ligne")
        #expect(e.kind == "demande")
        let b = try #require(BusEnvelope.parse("2026-11-21 17:07 carol>all: info générale"))
        #expect(b.time == "17:07" && b.senderTag == nil && b.senderRepo == nil && b.kind == "info")
        #expect(BusEnvelope.parse("texte libre sans en-tête") == nil)
        #expect(BusEnvelope.parse("2026-11-21 bob@x#1>alice: fichier déposé : « a.txt » (3 o)")?.kind == "fichier")
    }

    /// Contract with the team bus scripts (`agent-bus-say.sh` and `bus_sender` from `agent-bus-common.sh`, the team's
    /// shared repository), which write these lines, and with the legacy bus Discord mirror, in another repository,
    /// which reads them back on its side. Each has its own decoding: a format changed on one side only
    /// would make messages ignored here, without error. The lines are built the way the script does:
    ///   network  : « $(date +%Y-%m-%d) ${FROM}>${to}${SCOPE:+ [${SCOPE}]}: ${body} »
    ///   sent.log : same with « %Y-%m-%d %H:%M »
    ///   FROM     : identity, then « @repo » (spaces replaced by « _ », « parent/child » for a submodule),
    ///              then « #<first 8 characters of the session> », repo and session optional
    @Test func linesWrittenByTheBusScriptsAreRecognized() throws {
        func say(_ from: String, _ to: String, _ scope: String?, _ body: String, time: String? = nil) -> String {
            "2026-11-26\(time.map { " \($0)" } ?? "") \(from)>\(to)\(scope.map { " [\($0)]" } ?? ""): \(body)"
        }
        let sub = try #require(BusEnvelope.parse(say("bob@infra/agent-bus#0c38c19a", "alice", "Data_v2.1", "voir [x]: ok")))
        #expect(sub.senderName == "bob" && sub.senderRepo == "infra/agent-bus" && sub.senderTag == "0c38c19a")
        #expect(sub.recipient == "alice" && sub.scope == "Data_v2.1" && sub.text == "voir [x]: ok")
        let spaced = try #require(BusEnvelope.parse(say("bob.martin@Mon_Projet#1234abcd", "all", nil, "a\nb")))
        #expect(spaced.senderName == "bob.martin" && spaced.senderRepo == "Mon_Projet" && spaced.kind == "info")
        #expect(spaced.text == "a\nb")
        // No repo or session: `bus_sender` fails and the script falls back to the identity alone.
        let bare = try #require(BusEnvelope.parse(say("carol", "bob", nil, "court")))
        #expect(bare.senderName == "carol" && bare.senderRepo == nil && bare.senderTag == nil)
        // `sent.log` adds the time, and each message starts a line there.
        let logged = say("alice@app#abcdef12", "bob", "infra", "suite", time: "09:41")
        #expect(BusEnvelope.parse(logged)?.time == "09:41")
        #expect(BusEnvelope.startsMessage(Substring(logged)))
        #expect(!BusEnvelope.startsMessage("suite du message précédent: sans en-tête"))
        // Old format, with no recipient (« YYYY-MM-DD author[ [scope]]: body »): the mirror still publishes it, the app
        // ignores it. Changing it here is a decision, not a side effect.
        #expect(BusEnvelope.parse("2026-11-26 bob [infra]: ancien format") == nil)
    }

    @Test func subOutputParserReadsHeaderThenBase64Line() throws {
        var p = SubOutputParser()
        #expect(p.feed("21:45:27 Subscribing to subject agents.> from first received message ") == nil)
        #expect(p.subscribed)
        #expect(p.feed("[#1] Received JetStream message: stream: AGENTS seq: 42 / pending: 0 / subject: agents.bob.to.alice / time: 2026-11-21 21:45:22") == nil)
        let body = "2026-11-21 bob@data#1234abcd>alice: a\n\nb"
        let fed = p.feed(Data(body.utf8).base64EncodedString())
        let m = try #require(fed)
        #expect(m.seq == 42 && m.stream == "AGENTS" && m.subject == "agents.bob.to.alice")
        #expect(m.data == body)
        #expect(p.feed("") == nil)
        // Above 999, nats separates the thousands.
        _ = p.feed("[#2] Received JetStream message: stream: AGENTS seq: 1,000 / pending: 1,156 / subject: agents.bob.to.alice / time: 2026-11-21 21:45:23")
        #expect(p.feed(Data(body.utf8).base64EncodedString())?.seq == 1000)
    }

    @Test func configParsingIgnoresCommentsAndQuotes() {
        let kv = BusConfig.parseAssignments("""
        # commentaire
        BUS_ID="alice"
        BUS_URL="nats://h:4222"
        STREAM=AGENTS
        .claude-2=claude
        BUS_MARKER=".marque" # fin
        """)
        #expect(kv["BUS_ID"] == "alice" && kv["BUS_URL"] == "nats://h:4222" && kv["STREAM"] == "AGENTS" && kv["BUS_MARKER"] == ".marque")
        #expect(kv[".claude-2"] == nil)
    }

    @Test func logReaderJoinsContinuationLines() throws {
        let dir = tempDir()
        try "suite orpheline\n2026-11-20 bob@data#aaaa1111>alice: un\ndeux\n2026-11-21 10:00 alice@x#bbbb2222>bob: trois\n"
            .write(to: dir.appendingPathComponent("inbox.log"), atomically: true, encoding: .utf8)
        let r = BusLogReader.read(dir.appendingPathComponent("inbox.log"))
        #expect(r.count == 2)
        #expect(r[0].line == 2 && r[0].env.text == "un\ndeux")
        #expect(r[1].env.time == "10:00")
    }

    @Test func storeGroupsThreadsCountsUnreadAndFollowsClaims() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        let inbound = try #require(BusEnvelope.parse("2026-11-21 bob@data#1234abcd>alice: peux-tu vérifier ?"))
        let other = try #require(BusEnvelope.parse("2026-11-21 dan@infra#99998888>eve: pas pour moi"))
        let reply = try #require(BusEnvelope.parse("2026-11-21 alice@projet#cafe0001>bob: c'est fait"))
        let first = try pool.write { db in
            [try BusStore.insert(db, bus: c, stream: "AGENTS", seq: 1, subject: "agents.bob.to.alice", ts: 1000, env: inbound),
             try BusStore.insert(db, bus: c, stream: "AGENTS", seq: 1, subject: nil, ts: 1000, env: inbound),
             try BusStore.insert(db, bus: c, stream: "AGENTS", seq: 2, subject: nil, ts: 1500, env: other)]
        }
        #expect(first == ["1234abcd", nil, nil], "nouveau, doublon, hors périmètre")
        // The scripts bind the thread to the replying session: threads/<fil> contains its identifier.
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("threads"), withIntermediateDirectories: true)
        try "cafe0001-0000-0000-0000-000000000000\n".write(to: dir.appendingPathComponent("threads/1234abcd"), atomically: true, encoding: .utf8)
        try BusStore.refreshClaims(pool, bus: c)
        let replyThread = try pool.write { db in
            try BusStore.insert(db, bus: c, stream: "AGENTS", seq: 3, subject: nil, ts: 2000, env: reply)
        }
        #expect(replyThread == "1234abcd")
        let t = try #require(try pool.read { db in try Row.fetchOne(db, sql: "SELECT * FROM bus_threads WHERE thread='1234abcd'") })
        #expect(t["unread"] as Int == 1, "la réponse envoyée ne compte pas comme non lue")
        #expect(t["remote"] as String == "bob")
        #expect(t["claimed_by"] as String == "cafe0001-0000-0000-0000-000000000000")
        #expect(t["last_seq"] as Int64 == 3)
        #expect(t["subject"] as String == "peux-tu vérifier ?")
        try pool.write { try BusStore.markRead($0, bus: c, thread: nil) }
        #expect(try pool.read { try Int.fetchOne($0, sql: "SELECT unread FROM bus_threads WHERE thread='1234abcd'") } == 0)
        #expect(try pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM bus_fts WHERE bus_fts MATCH 'verifier'") } == 1)
    }

    @Test func aThreadWaitsForAReplyUntilAnsweredOrClosed() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        func insert(_ line: String, seq: Int64, ts: Int64) throws -> String? {
            let e = try #require(BusEnvelope.parse(line))
            return try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: ts, env: e) }
        }
        let awaiting = { try pool.read { try Int.fetchOne($0, sql: "SELECT awaiting FROM bus_threads WHERE thread='1234abcd'") } }
        #expect(try insert("2026-11-21 bob@data#1234abcd>alice: can you check?", seq: 1, ts: 1000) == "1234abcd")
        #expect(try awaiting() == 1)
        try pool.write { try BusStore.markRead($0, bus: c, thread: nil) }
        #expect(try awaiting() == 1, "reading the thread leaves it waiting")
        // The scripts bind the thread to the session that replies.
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("threads"), withIntermediateDirectories: true)
        try "cafe0001-0000-0000-0000-000000000000\n".write(to: dir.appendingPathComponent("threads/1234abcd"), atomically: true, encoding: .utf8)
        try BusStore.refreshClaims(pool, bus: c)
        #expect(try insert("2026-11-21 alice@project#cafe0001>bob: done", seq: 2, ts: 2000) == "1234abcd")
        #expect(try awaiting() == 0, "a reply from a session of this Mac answers it")
        #expect(try insert("2026-11-21 bob@data#1234abcd>alice: and the next step?", seq: 3, ts: 3000) == "1234abcd")
        #expect(try awaiting() == 1)
        // Closing without replying, reopening, then a new message after the closing.
        #expect(try pool.write { try BusStore.dismiss($0, bus: c, thread: "1234abcd") } == nil)
        #expect(try awaiting() == 0)
        #expect(try pool.write { try BusStore.dismiss($0, bus: c, thread: "1234abcd", upto: .some(nil)) } == 3000)
        #expect(try awaiting() == 1)
        try pool.write { try BusStore.dismiss($0, bus: c, thread: "1234abcd") }
        #expect(try insert("2026-11-21 bob@data#1234abcd>alice: one more thing", seq: 4, ts: 4000) == "1234abcd")
        #expect(try awaiting() == 1)
        #expect(throws: BusStoreError.self) { try pool.write { try BusStore.dismiss($0, bus: c, thread: "nothere") } }
        // A broadcast waits for no reply.
        let info = try #require(try insert("2026-11-21 bob@data#1234abcd>all: deploy at noon", seq: 5, ts: 5000))
        #expect(try pool.read { try Int.fetchOne($0, sql: "SELECT awaiting FROM bus_threads WHERE thread=?", arguments: [info]) } == (info == "1234abcd" ? 1 : 0))
        // Threads from before the column get their count back.
        try pool.write { db in
            try db.execute(sql: "UPDATE bus_threads SET awaiting=0")
            try BusStore.recountAwaiting(db, bus: c)
        }
        #expect(try awaiting() == 1)
    }

    /// A message that calls for no reply lights nothing, wherever its marker stands; a question asked before it still
    /// waits. Without this, `[info]` waited for ever: it wakes no session, so none took it (2026-12-29).
    @Test func aMessageThatCallsForNoReplyNeverWaits() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        var seq: Int64 = 0
        func receive(_ thread: String, _ text: String) throws -> Int? {
            seq += 1
            let e = try #require(BusEnvelope.parse("2026-12-29 bob@data#\(thread)>alice: \(text)"))
            return try pool.write { db in
                let t = try BusStore.insert(db, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: seq * 1000, env: e)
                return try Int.fetchOne(db, sql: "SELECT awaiting FROM bus_threads WHERE thread=?", arguments: [t])
            }
        }
        #expect(try receive("aaaa1111", "[info] Re #aaaa1111 merged, nothing to do") == 0)
        #expect(try receive("bbbb2222", "Re #bbbb2222 [info] merged") == 0)
        #expect(try receive("cccc3333", "can you check?") == 1)
        #expect(try receive("cccc3333", "[info] the build is green") == 1, "the question still waits")
        #expect(try receive("dddd4444", "the log prints [info] twice, is that normal?") == 1, "quoted, it marks nothing")
        // The recount puts right the threads counted before the rule.
        try pool.write { db in
            try db.execute(sql: "UPDATE bus_threads SET awaiting=2")
            try BusStore.recountAwaiting(db, bus: c)
        }
        let counts = try pool.read { try Row.fetchAll($0, sql: "SELECT thread, awaiting FROM bus_threads ORDER BY thread").map { $0["awaiting"] as Int } }
        #expect(counts == [0, 0, 1, 1])
    }

    /// "No reply" is for a thread where this Mac asked something and the correspondent wrote nothing.
    @Test func aThreadIsUnansweredUntilTheCorrespondentWritesInIt() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        func insert(_ line: String, seq: Int64) throws -> String {
            let e = try #require(BusEnvelope.parse(line))
            return try #require(try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: seq * 1000, env: e) })
        }
        func unanswered(_ thread: String) throws -> Bool? {
            try pool.read { try Bool.fetchOne($0, sql: "SELECT \(BusThreads.unansweredSQL("t")) FROM bus_threads t WHERE thread=?", arguments: [thread]) }
        }
        let own = try insert("2026-12-29 alice@project#cafe0001>bob: which image do we keep?", seq: 1)
        #expect(own == "cafe0001bob")
        #expect(try unanswered(own) == true)
        #expect(try insert("2026-12-29 bob@data#1234abcd>alice: Re #cafe0001 the current one", seq: 2) == own)
        #expect(try unanswered(own) == false)
        let told = try insert("2026-12-29 alice@project#cafe0002>bob: [info] deployed", seq: 3)
        #expect(try unanswered(told) == false, "nothing was asked")
    }

    /// The menu bar bubble is for messages no session took: one delivered to a session in its turn no longer waits,
    /// and waits again if it goes back to the session's queue.
    @Test func aMessageASessionPickedUpNoLongerWaits() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        let e = try #require(BusEnvelope.parse("2026-11-21 bob@data#1234abcd>alice: can you check?"))
        try pool.write { _ = try BusStore.insert($0, bus: c, stream: "AGENTS", seq: 7, subject: nil, ts: 1000, env: e) }
        let awaiting = { try pool.read { try Int.fetchOne($0, sql: "SELECT awaiting FROM bus_threads WHERE thread='1234abcd'") } }
        let ref = "\(c.name)/AGENTS/7"
        let id = try pool.write { try RoomInbox.post($0, room: "\(c.name) #1234abcd", session: "s1", author: "bob", text: "can you check?",
                                                     now: 1000, source: "bus", ref: ref) }
        #expect(try pool.write { try BusStore.refreshAwaiting($0, bus: c, refs: [ref]) } == 0)
        #expect(try awaiting() == 1, "queued for a session, not yet taken")
        try pool.write { try RoomInbox.markDelivered($0, ids: [id], now: 2000) }
        #expect(try pool.write { try BusStore.refreshAwaiting($0, bus: c, refs: [ref, "other/AGENTS/7", "nonsense"]) } == 1)
        #expect(try awaiting() == 0, "taken by a session in its turn")
        _ = try pool.write { try WakeDelivery.requeue($0, ids: [id], deliveredAt: 2000) }
        try pool.write { _ = try BusStore.refreshAwaiting($0, bus: c, refs: [ref]) }
        #expect(try awaiting() == 1, "back in the queue: the model never got it")
        try pool.write { db in
            try RoomInbox.markDelivered(db, ids: [id], now: 3000)
            try db.execute(sql: "UPDATE bus_threads SET awaiting=1")
            try BusStore.recountAwaiting(db, bus: c)
        }
        #expect(try awaiting() == 0, "the recount applies the same rule")
    }

    /// Writes `inbox.log` and, for each claimed message, `claims/<byte offset>/sid` dated `at`, like the scripts'
    /// drain.
    func writeInbox(_ dir: URL, _ messages: [(text: String, session: String?, at: Int64?)]) throws {
        var data = Data()
        for m in messages {
            if let sid = m.session {
                let d = dir.appendingPathComponent("claims/\(data.count)")
                try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
                try sid.write(to: d.appendingPathComponent("sid"), atomically: true, encoding: .utf8)
                if let at = m.at {
                    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(at) / 1000)],
                                                          ofItemAtPath: d.appendingPathComponent("sid").path)
                }
            }
            data.append(Data((m.text + "\n").utf8))
        }
        try data.write(to: dir.appendingPathComponent("inbox.log"))
    }

    func threads(_ pool: DatabasePool) throws -> [String: [Int64]] {
        try pool.read { db in
            var out: [String: [Int64]] = [:]
            for r in try Row.fetchAll(db, sql: "SELECT thread, seq FROM bus_messages ORDER BY seq") { out[r["thread"], default: []].append(r["seq"]) }
            return out
        }
    }

    @Test func receiptsReadTheSessionThatHeldEachMessageAtItsByteOffset() throws {
        let dir = tempDir()
        try writeInbox(dir, [
            ("2026-11-24 17:03 bob@app#aaaa1111>alice [app]: avis demandé, première ligne\nseconde ligne : é à ü", "cafe0001-0000-0000-0000-000000000000", 1_800_000_000_000),
            ("2026-11-24 bob@data#bbbb2222>alice: sans heure", nil, nil),
            ("2026-11-25 09:00 carol>alice: sans session, ignoré", nil, nil),
            ("2026-11-25 10:00 bob@data#bbbb2222>alice [data]: réponse", "feed0002-0000-0000-0000-000000000000", nil),
        ])
        let r = BusReceipts.read(bus(dir))
        #expect(r.lines.map(\.thread) == ["aaaa1111", "bbbb2222", "bbbb2222"])
        #expect(r.lines.map(\.session) == ["cafe0001-0000-0000-0000-000000000000", nil, "feed0002-0000-0000-0000-000000000000"])
        #expect(r.lines.allSatisfy { $0.sender == "bob" })
        #expect(r.lines[0].at == 1_800_000_000_000, "la réservation porte sa date")
        #expect(r.lines[1].at == nil)
        #expect(r.lastReceived(from: "bob", by: "cafe0001", at: .max) == .init(thread: "aaaa1111", at: 1_800_000_000_000))
        #expect(r.firstReceipt == r.lines[0].ts)
        #expect(BusReceipts.read(bus(tempDir())).lines.isEmpty)
    }

    /// The inbox only records the day: the claim's date is what tells what a session had in hand.
    @Test func receptionsAreDatedByTheirReservationNotByTheDayOfTheLine() {
        let day: Int64 = 1_800_000_000_000, hour: Int64 = 3_600_000, sid = "cafe0001-0000-0000-0000-000000000000"
        let r = BusReceipts(lines: [
            .init(ts: day, sender: "bob", thread: "aaaa1111", session: sid, at: day + 10 * hour),
            .init(ts: day, sender: "bob", thread: "bbbb2222", session: sid, at: day + 12 * hour),
        ])
        #expect(r.lastReceived(from: "bob", by: "cafe0001", at: day + 11 * hour)?.thread == "aaaa1111")
        #expect(r.lastReceived(from: "bob", by: "cafe0001", at: day + 13 * hour)?.thread == "bbbb2222")
        #expect(r.lastReceived(from: "bob", by: "cafe0001", at: day + hour) == nil)
        #expect(r.lastReceived(from: "bob", by: "feed0002", at: day + hour, held: ["bbbb2222"])?.thread == "bbbb2222", "fil tenu : au jour près")
        #expect(r.lastReceived(from: "carol", by: "cafe0001", at: day + 13 * hour) == nil)
        #expect(r.receivedLater(from: "bob", by: "cafe0001", after: day + 11 * hour).map(\.thread) == ["bbbb2222"])
    }

    @Test func anOutgoingMessageNeverFallsIntoAnotherSessionsThread() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        func put(_ seq: Int64, _ ts: Int64, _ text: String, hint: String? = nil, receipts: BusReceipts = .none) throws -> String? {
            let e = try #require(BusEnvelope.parse(text))
            return try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: ts, env: e, hint: hint, receipts: receipts) }
        }
        // Bob leads a topic with session cafe0001, which holds it.
        #expect(try put(1, 1000, "2026-11-24 bob@app#aaaa1111>alice [app]: design system ?") == "aaaa1111")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("threads"), withIntermediateDirectories: true)
        try "cafe0001-0000-0000-0000-000000000000\n".write(to: dir.appendingPathComponent("threads/aaaa1111"), atomically: true, encoding: .utf8)
        try BusStore.refreshClaims(pool, bus: c)
        #expect(try put(2, 2000, "2026-11-24 alice@app#cafe0001>bob [app]: réponse design system") == "aaaa1111")
        // Another session writes to Bob on another topic: its own thread, not "Bob's last thread".
        #expect(try put(3, 3000, "2026-11-24 alice@data#feed0002>bob [data]: des workers en plus ?") == "feed0002bob")
        #expect(try put(4, 3500, "2026-11-24 alice@data#feed0002>bob [data]: complément") == "feed0002bob")
        // Broadcast from the same session: its broadcast thread, a separate one.
        #expect(try put(5, 3600, "2026-11-24 alice@data#feed0002>all: info") == "feed0002")
        // Bob replies from another session, which feed0002 receives (drain claim) and then replies to.
        #expect(try put(6, 4000, "2026-11-24 bob@data#bbbb2222>alice [data]: oui, 2000 docs par lot") == "bbbb2222")
        let receipts = BusReceipts(lines: [.init(ts: 0, sender: "bob", thread: "bbbb2222", session: "feed0002-0000-0000-0000-000000000000", at: 4500)])
        #expect(try put(7, 5000, "2026-11-24 alice@data#feed0002>bob [data]: parfait", receipts: receipts) == "bbbb2222")
        // Its first messages, left pending, join the conversation that answers them.
        #expect(try threads(pool) == ["aaaa1111": [1, 2], "bbbb2222": [3, 4, 6, 7], "feed0002": [5]])
        // The follow-up stays in this thread with no other proof: that is where this session last wrote to Bob.
        #expect(try put(8, 6000, "2026-11-24 alice@data#feed0002>bob: suite") == "bbbb2222")
        // Thread designated by the app when sending: it takes precedence, even for a session that holds nothing.
        #expect(try put(9, 7000, "2026-11-24 alice@x#0ddba11>bob: réponse depuis l'app", hint: "aaaa1111") == "aaaa1111")
        #expect(try put(10, 7100, "2026-11-24 alice@x#0ddba11>bob: fil inconnu", hint: "inconnu") == "0ddba11bob",
                "indice sans fil, et le fil où elle a écrit est tenu par une autre session : un fil à elle")
        // No sending session: one thread per correspondent.
        #expect(try put(11, 8000, "2026-11-24 alice>bob: sans session") == "bob")
    }

    /// Lacking a field to say so, agents quote the session they are replying to.
    @Test func aMessageThatCitesAThreadBelongsToIt() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        func put(_ seq: Int64, _ ts: Int64, _ text: String) throws -> String? {
            let e = try #require(BusEnvelope.parse(text))
            return try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: ts, env: e) }
        }
        #expect(BusStore.cited("↩ victor#83c191b1 « texte »") == ["83c191b1"])
        #expect(BusStore.cited("[fil 31a79d86] d'accord, voir aussi #db9830fe") == ["31a79d86"], "further on, a mention")
        #expect(BusStore.cited("Re #30a5b17c [info] ton message (« Re #663a9a84 test »)") == ["30a5b17c"])
        #expect(BusStore.cited("[info] Re #30a5b17c, #cafe0001 : vu") == ["30a5b17c", "cafe0001"])
        #expect(BusStore.cited("Retour sur #663a9a84") == [])
        #expect(BusStore.cited("commit #25536b5fe, ticket #1234, file d'attente") == [])
        #expect(try put(1, 1000, "2026-11-24 bob@app#aaaa1111>alice: demande A") == "aaaa1111")
        #expect(try put(2, 2000, "2026-11-24 carol@app#cccc3333>alice: demande de Carol") == "cccc3333")
        // A session that received nothing replies by quoting the thread: it joins it. Another correspondent's thread: no.
        #expect(try put(3, 3000, "2026-11-24 alice@x#0ddba11e>bob: Re #aaaa1111 : voici") == "aaaa1111")
        #expect(try put(4, 3500, "2026-11-24 alice@x#0ddba11e>bob: à propos de #cccc3333") == "aaaa1111", "pas un fil de Bob : la suite de la session")
        // The correspondent quotes a session on this machine: the waiting question joins its answer.
        #expect(try put(5, 4000, "2026-11-24 alice@data#feed0002>bob [data]: question") == "feed0002bob")
        // The answer cites the session of this Mac that asked: it is filed in that session's thread, whichever
        // session of the correspondent answers.
        #expect(try put(6, 5000, "2026-11-24 bob@infra#bbbb2222>alice [infra]: [fil feed0002] réponse") == "feed0002bob")
        // Another session of the correspondent replies in one of its threads by citing it.
        #expect(try put(7, 6000, "2026-11-24 bob@app#dddd4444>alice: Re #aaaa1111 la suite") == "aaaa1111")
        // Citing nothing known: the thread of the session that wrote.
        #expect(try put(8, 7000, "2026-11-24 bob@app#dddd4444>alice: Re #99999999 autre chose") == "dddd4444")
        #expect(try threads(pool) == ["aaaa1111": [1, 3, 4, 7], "cccc3333": [2], "feed0002bob": [5, 6], "dddd4444": [8]])
    }

    /// A reply that cites, at its opening, a session with no thread here and then talks about other threads stays in
    /// the thread of the session that sent it (seen on 2026-11-29: filed in the Crawler thread it only mentioned).
    @Test func threadsMentionedFurtherOnDoNotFileAReply() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        func put(_ seq: Int64, _ ts: Int64, _ text: String) throws -> String? {
            let e = try #require(BusEnvelope.parse(text))
            return try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: ts, env: e) }
        }
        #expect(try put(1, 1000, "2026-11-29 bob@data#663a9a84>alice [data]: crawler : besoin d'un dossier") == "663a9a84")
        #expect(try put(2, 2000, "2026-11-29 bob@app#5f08f037>alice: test de réveil") == "5f08f037")
        #expect(try put(3, 3000, "2026-11-29 bob@app#5f08f037>alice: Re #30a5b17c la vue Bus : #663a9a84 affiche just now") == "5f08f037")
        #expect(try put(4, 4000, "2026-11-29 bob@app#5f08f037>alice: Re #30a5b17c [info] ton message (« Re #663a9a84 test ») est rangé") == "5f08f037")
        #expect(try put(5, 5000, "2026-11-29 bob@app#5f08f037>alice: Re #663a9a84 suite du crawler") == "663a9a84")
        #expect(try threads(pool) == ["663a9a84": [1, 5], "5f08f037": [2, 3, 4]])
    }

    /// A topic named at the start of a message is followed from one session to another.
    @Test func aNamedSubjectIsFollowedAcrossSessions() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        func put(_ seq: Int64, _ ts: Int64, _ text: String) throws -> String? {
            let e = try #require(BusEnvelope.parse(text))
            return try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: ts, env: e) }
        }
        #expect(BusStore.label("  [landing-hero] ton avis ?") == "landing-hero")
        #expect(BusStore.label("[info] rien à faire") == nil)
        #expect(BusStore.label("[data] promotion à 16:30") == nil, "un mot seul dit le domaine, pas le sujet")
        #expect(BusStore.label("[fil 31a79d86] d'accord") == nil)
        #expect(BusStore.label("un texte [landing-hero] au milieu") == nil)
        #expect(try put(1, 1000, "2026-11-24 alice@l#feed0002>bob: [landing-hero] ton avis sur le titre ?") == "feed0002bob")
        #expect(try put(2, 1500, "2026-11-24 alice@d#dead0003>bob: [promotion-prod] autre sujet") == "dead0003bob")
        // Bob replies from some session, picking up the topic: the question joins it, the other does not.
        #expect(try put(3, 2000, "2026-11-24 bob@l#bbbb2222>alice: [landing-hero] je préfère attendre") == "bbbb2222")
        #expect(try threads(pool) == ["bbbb2222": [1, 3], "dead0003bob": [2]])
        // Another session on this machine picks up the topic: same thread. With no named topic, it has its own thread.
        #expect(try put(4, 3000, "2026-11-24 alice@l#0ddba11e>bob: [landing-hero] entendu, on attend") == "bbbb2222")
        #expect(try put(5, 3500, "2026-11-24 alice@l#0ddba11f>bob: tout autre chose") == "0ddba11fbob")
    }

    /// The thread a session on this machine opens carries its label and the correspondent's name: the app recognizes
    /// it by its name, and does not mistake it for one of the correspondent's sessions.
    @Test func aThreadOpenedByALocalSessionIsRecognisedByItsName() {
        #expect(BusThreads.own(tag: "cafe0001", remote: "bob") == "cafe0001bob")
        #expect(BusThreads.own(tag: "cafe0001", remote: "zoé.k") == "cafe0001zok")
        #expect(BusThreads.ownTag("cafe0001bob", remote: "bob") == "cafe0001")
        #expect(BusThreads.ownTag("cafe0001", remote: "bob") == nil, "fil d'une session du correspondant")
        #expect(BusThreads.ownTag("cafe0001bob", remote: "alice") == nil)
    }

    /// A reply in a thread opened by another session (the correspondent's, or another session of this Mac) opens by
    /// citing that session, so that the other Mac files it in the same thread.
    @Test func aReplyCitesTheSessionThatOpenedItsThread() {
        #expect(BusThreads.citingThread("vu", thread: "663a9a84", to: "victor", sessionTag: "30a5b17c") == "Re #663a9a84 vu")
        #expect(BusThreads.citingThread("vu", thread: "cafe0001victor", to: "victor", sessionTag: "30a5b17c") == "Re #cafe0001 vu")
        #expect(BusThreads.citingThread("vu", thread: "30a5b17cvictor", to: "victor", sessionTag: "30a5b17c") == "vu",
                "its own thread: the other Mac already files it by the sending session")
        #expect(BusThreads.citingThread("Re #663a9a84 vu", thread: "663a9a84", to: "victor", sessionTag: "30a5b17c") == "Re #663a9a84 vu")
        #expect(BusThreads.citingThread("vu", thread: nil, to: "victor", sessionTag: "30a5b17c") == "vu")
        let info = BusThreads.citingThread("[info] vu", thread: "663a9a84", to: "victor", sessionTag: "30a5b17c")
        #expect(info == "[info] Re #663a9a84 vu", "the marker stays first: older versions look for it there")
        #expect(BusThreads.openingCitations(info) == ["663a9a84"])
        #expect(BusThreads.citingThread("vu", thread: "663a9a84", to: "all", sessionTag: "30a5b17c") == "vu")
        #expect(BusThreads.citingThread("vu", thread: "victor", to: "victor", sessionTag: nil) == "vu", "a thread per correspondent cites no session")
    }

    /// A merge request named at the opening counts as a topic; mentioned further on, it means nothing.
    @Test func aMergeRequestNamedInTheOpeningIsASubject() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        func put(_ seq: Int64, _ ts: Int64, _ text: String) throws -> String? {
            let e = try #require(BusEnvelope.parse(text))
            return try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: ts, env: e) }
        }
        let filler = String(repeating: "contexte ", count: 20)
        #expect(BusStore.subjects("Re !45 / app!2036 : OK sur le fond") == ["!45", "!2036"])
        #expect(BusStore.subjects("Re promotion : \(filler)(a) data!530 a été mergée") == [])
        let now = nowMs(), sid = "cafe0001-0000-0000-0000-000000000000"
        // The request names its merge requests far into the text; another conversation follows.
        #expect(try put(1, now - 60_000, "2026-11-24 bob@app#aaaa1111>alice: Demande de relecture. \(filler)Les deux : app!2036 et data!45.") == "aaaa1111")
        #expect(try put(2, now - 50_000, "2026-11-24 bob@app#bbbb2222>alice: autre chose") == "bbbb2222")
        // A session that received nothing replies by naming the merge requests: that is the request's thread.
        #expect(try put(3, now - 2000, "2026-11-24 alice@app#cafe0001>bob: Re !45 / !2036 : OK sur le fond") == "aaaa1111")
        // Mentioned in passing, a merge request files nothing.
        #expect(try put(4, now - 1500, "2026-11-24 alice@app#0ddba11e>bob: Point du soir. \(filler)Au passage, data!45 est mergée.") == "0ddba11ebob")
        // The script's binding only knows the last received message: it does not pull the message out of its topic.
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("threads"), withIntermediateDirectories: true)
        try "\(sid)\n".write(to: dir.appendingPathComponent("threads/bbbb2222"), atomically: true, encoding: .utf8)
        #expect(try BusStore.refreshClaims(pool, bus: c))
        #expect(try BusStore.followBinding(pool, bus: c, stream: "AGENTS", seq: 3) == nil)
        #expect(try threads(pool) == ["aaaa1111": [1, 3], "bbbb2222": [2], "0ddba11ebob": [4]])
    }

    /// The script publishes then binds the thread it picked: that binding, dated at sending, wins over the app's computation.
    @Test func theBindingWrittenAtSendTimeNamesTheThread() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        func put(_ seq: Int64, _ ts: Int64, _ text: String, receipts: BusReceipts = .none) throws -> String? {
            let e = try #require(BusEnvelope.parse(text))
            return try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: ts, env: e, receipts: receipts) }
        }
        let now = nowMs(), sid = "cafe0001-0000-0000-0000-000000000000"
        #expect(try put(1, now - 60_000, "2026-11-24 bob@app#aaaa1111>alice: sujet A") == "aaaa1111")
        #expect(try put(2, now - 50_000, "2026-11-24 bob@app#bbbb2222>alice: sujet B") == "bbbb2222")
        // The session had both in hand, B last, but it replies to A with --thread.
        let receipts = BusReceipts(lines: [
            .init(ts: 0, sender: "bob", thread: "aaaa1111", session: sid, at: now - 55_000),
            .init(ts: 0, sender: "bob", thread: "bbbb2222", session: sid, at: now - 45_000),
        ])
        #expect(try put(3, now - 1000, "2026-11-24 alice@app#cafe0001>bob: réponse à A", receipts: receipts) == "bbbb2222")
        #expect(try BusStore.followBinding(pool, bus: c, stream: "AGENTS", seq: 3) == nil, "pas encore de liaison")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("threads"), withIntermediateDirectories: true)
        try "\(sid)\n".write(to: dir.appendingPathComponent("threads/aaaa1111"), atomically: true, encoding: .utf8)
        #expect(try BusStore.refreshClaims(pool, bus: c))
        #expect(try BusStore.followBinding(pool, bus: c, stream: "AGENTS", seq: 3) == "aaaa1111")
        #expect(try threads(pool) == ["aaaa1111": [1, 3], "bbbb2222": [2]])
        #expect(try BusStore.followBinding(pool, bus: c, stream: "AGENTS", seq: 3) == nil, "déjà en place")
        // A message quoting its thread does not move from it, and an old binding moves nothing.
        #expect(try put(4, now - 500, "2026-11-24 alice@app#cafe0001>bob: Re #bbbb2222 : et pour B") == "bbbb2222")
        #expect(try BusStore.followBinding(pool, bus: c, stream: "AGENTS", seq: 4) == nil)
        #expect(try put(5, now - 30_000_000, "2026-11-24 alice@app#cafe0001>bob: vieux message") == "aaaa1111", "le fil qu'elle tient")
        try "\(sid)\n".write(to: dir.appendingPathComponent("threads/bbbb2222"), atomically: true, encoding: .utf8)
        #expect(try BusStore.refreshClaims(pool, bus: c))
        #expect(try BusStore.followBinding(pool, bus: c, stream: "AGENTS", seq: 5) == nil)
    }

    /// Question, answer, and nothing else: the question joins the answer as soon as its session has had it in hand.
    @Test func aPendingQuestionJoinsTheAnswerItsSessionReceived() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        func put(_ seq: Int64, _ ts: Int64, _ text: String) throws -> String? {
            let e = try #require(BusEnvelope.parse(text))
            return try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: ts, env: e) }
        }
        let now = nowMs(), week = now - 7 * 86_400_000
        #expect(try put(1, now - 600_000, "2026-11-24 alice@data#feed0002>bob [data]: question") == "feed0002bob")
        #expect(try put(2, now - 500_000, "2026-11-24 alice@infra#dead0003>bob [infra]: autre question") == "dead0003bob")
        #expect(try put(3, now - 300_000, "2026-11-24 bob@data#bbbb2222>alice [data]: réponse") == "bbbb2222")
        #expect(try BusStore.adoptAnswered(pool, bus: c, since: week) == 0, "personne ne l'a encore eue en main")
        // Both sessions have it in hand in turn: only the one whose scope matches sees its answer there.
        try writeInbox(dir, [("2026-11-24 bob@data#bbbb2222>alice [data]: réponse", "dead0003-0000-0000-0000-000000000000", now - 200_000)])
        #expect(try BusStore.adoptAnswered(pool, bus: c, since: week) == 0, "portée contraire")
        try writeInbox(dir, [("2026-11-24 bob@data#bbbb2222>alice [data]: réponse", "feed0002-0000-0000-0000-000000000000", now - 200_000)])
        #expect(try BusStore.adoptAnswered(pool, bus: c, since: week) == 1)
        #expect(try threads(pool) == ["bbbb2222": [1, 3], "dead0003bob": [2]])
        #expect(try BusStore.adoptAnswered(pool, bus: c, since: week) == 0)
    }

    @Test func pendingMessagesOnlyJoinAThreadThatAnswersThem() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        func put(_ seq: Int64, _ ts: Int64, _ text: String) throws -> String? {
            let e = try #require(BusEnvelope.parse(text))
            return try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: ts, env: e) }
        }
        let now = nowMs()
        #expect(try put(1, now - 600_000, "2026-11-24 bob@app#aaaa1111>alice [app]: ancien sujet") == "aaaa1111")
        #expect(try put(2, now - 500_000, "2026-11-24 alice@data#feed0002>bob [data]: question sans rapport") == "feed0002bob")
        // The session takes the thread of another topic (ten-minute-old binding): its question does not go in,
        // nothing has arrived there since, and the scopes differ.
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("threads"), withIntermediateDirectories: true)
        let f = dir.appendingPathComponent("threads/aaaa1111")
        try "feed0002-0000-0000-0000-000000000000\n".write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(now - 100_000) / 1000)], ofItemAtPath: f.path)
        try BusStore.refreshClaims(pool, bus: c)
        #expect(try threads(pool) == ["aaaa1111": [1], "feed0002bob": [2]])
        // A reply sent with --thread by a session that received nothing: filed apart until the script binds the
        // thread, then put back into that thread (the binding is dated at sending).
        #expect(try put(3, now - 50_000, "2026-11-24 bob@infra#cccc3333>alice: autre fil") == "cccc3333")
        #expect(try put(4, now - 1000, "2026-11-24 alice@x#0ddba11e>bob: réponse à l'autre sujet") == "0ddba11ebob")
        try "0ddba11e-0000-0000-0000-000000000000\n".write(to: dir.appendingPathComponent("threads/cccc3333"), atomically: true, encoding: .utf8)
        try BusStore.refreshClaims(pool, bus: c)
        #expect(try threads(pool) == ["aaaa1111": [1], "feed0002bob": [2], "cccc3333": [3, 4]])
        #expect(try pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM bus_threads WHERE thread='0ddba11ebob'") } == 0, "le fil vidé disparaît")
    }

    @Test func refilingOnlyMovesWhatIsProvenMisfiled() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        // Database as the old rule left it: what goes to Bob is in his last thread.
        let rows: [(Int64, Int64, String, String, String, String?, String?)] = [
            (1, 1_000_000, "bob@app#aaaa1111", "alice", "aaaa1111", "app", nil),
            (2, 2_000_000, "alice@app#cafe0001", "bob", "aaaa1111", "app", nil),      // real reply: its session had the thread in hand
            (3, 3_000_000, "alice@infra#dead0003", "bob", "aaaa1111", nil, nil),      // intruder, never answered
            (4, 4_000_000, "alice@data#feed0002", "bob", "aaaa1111", "data", nil),    // intruder, Bob will answer it in bbbb2222
            (5, 5_000_000, "bob@data#bbbb2222", "alice", "bbbb2222", "data", nil),
            (6, 4_500_000, "alice@data#feed0002", "bob", "aaaa1111", "data", nil),    // follow-up, misfiled as well
            (7, 500_000, "alice@old#01d00000", "bob", "aaaa1111", nil, nil),          // before any claim: left alone
            (8, 6_500_000, "bob@x#cccc3333", "alice", "cccc3333", nil, nil),
            (9, 7_000_000, "alice@x#0ddba11e", "bob", "cccc3333", nil, nil),          // thread nobody had in hand: no proof, left alone
            (10, 7_500_000, "alice@l#1abe1000", "bob", "aaaa1111", nil, "[landing-hero] ton avis ?"),   // intruder, named topic
            (11, 8_000_000, "bob@l#dddd4444", "alice", "dddd4444", nil, "[landing-hero] je préfère attendre"),
            (12, 8_500_000, "alice@z#5eed0005", "bob", "aaaa1111", nil, "Re #cccc3333 : vu"),   // quotes another thread
        ]
        try pool.write { db in
            for r in rows {
                try db.execute(sql: "INSERT INTO bus_messages(bus_id, stream, seq, sender, recipient, thread, kind, ts, text, scope) VALUES(?,?,?,?,?,?,?,?,?,?)",
                               arguments: [c.name, "AGENTS", r.0, r.2, r.3, r.4, "demande", r.1, r.6 ?? "message \(r.0)", r.5])
            }
            for t in ["aaaa1111", "bbbb2222", "cccc3333", "dddd4444"] {
                try db.execute(sql: "INSERT INTO bus_threads(bus_id, thread, remote, last_read_seq) VALUES(?,?,?,0)", arguments: [c.name, t, "bob"])
                try BusStore.rebuild(db, bus: c, thread: t)
            }
        }
        let receipts = BusReceipts(lines: [
            .init(ts: 1_000_000, sender: "bob", thread: "aaaa1111", session: "cafe0001-0000-0000-0000-000000000000", at: 1_500_000),
            .init(ts: 1_000_000, sender: "bob", thread: "bbbb2222", session: "feed0002-0000-0000-0000-000000000000", at: 5_500_000),
            .init(ts: 1_000_000, sender: "bob", thread: "cccc3333", session: nil),
            // Conversation aaaa1111 continues with the same session after all these messages.
            .init(ts: 1_000_000, sender: "bob", thread: "aaaa1111", session: "cafe0001-0000-0000-0000-000000000000", at: 9_000_000),
        ])
        let plan = try pool.read { try BusStore.refilePlan($0, bus: c, receipts: receipts) }
        #expect(plan.map { "\($0.seq):\($0.from)>\($0.to)" } == [
            "3:aaaa1111>dead0003bob", "4:aaaa1111>bbbb2222", "6:aaaa1111>bbbb2222", "10:aaaa1111>dddd4444", "12:aaaa1111>cccc3333",
        ])
        #expect(plan.map(\.why) == [.unfiled, .answered, .answered, .subject, .cited])
        try pool.write { try BusStore.refile($0, bus: c, receipts: receipts) }
        #expect(try threads(pool) == ["aaaa1111": [1, 2, 7], "bbbb2222": [4, 5, 6], "cccc3333": [8, 9, 12], "dddd4444": [10, 11], "dead0003bob": [3]])
        #expect(try pool.read { try String.fetchOne($0, sql: "SELECT remote FROM bus_threads WHERE thread='dead0003bob'") } == "bob")
        #expect(try pool.read { try BusStore.refilePlan($0, bus: c, receipts: receipts) }.isEmpty, "rejouer ne déplace plus rien")
        #expect(try pool.read { try BusStore.refilePlan($0, bus: c, receipts: .none) }.isEmpty, "sans réservation, rien n'est touché")
    }

    @Test func coldStartLogsGiveWayToStream() throws {
        let dir = tempDir()
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        let c = bus(dir)
        // The drain claimed Bob's message for the session replying to him.
        let claimed = try #require(ISO8601DateFormatter().date(from: "2026-11-21T08:00:00Z"))
        try writeInbox(dir, [("2026-11-21 bob@data#1234abcd>alice: depuis le journal", "cafe0001-0000-0000-0000-000000000000",
                              Int64(claimed.timeIntervalSince1970 * 1000))])
        try "2026-11-21 10:00 alice@p#cafe0001>bob: réponse notée\n".write(to: dir.appendingPathComponent("sent.log"), atomically: true, encoding: .utf8)
        #expect(try pool.write { try BusStore.importLogs($0, bus: c) } == 2)
        #expect(try pool.read { try Int.fetchOne($0, sql: "SELECT count(DISTINCT thread) FROM bus_messages") } == 1)
        #expect(try pool.read { try BusStore.nextSeq($0, bus: c) } == nil)
        let env = try #require(BusEnvelope.parse("2026-11-21 bob@data#1234abcd>alice: depuis le journal"))
        try pool.write { db in
            try BusStore.dropLogRows(db, bus: c)
            try BusStore.insert(db, bus: c, stream: "AGENTS", seq: 7, subject: nil, ts: 5000, env: env)
        }
        #expect(try pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM bus_messages") } == 1)
        #expect(try pool.read { try BusStore.nextSeq($0, bus: c) } == 8)
        #expect(try pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM bus_fts WHERE bus_fts MATCH 'journal'") } == 1)
    }

    /// A session that only picked up a message from a thread where another session on this machine leads the
    /// conversation does not file its information on another topic there. Moved out by hand, a follow-up leaves the thread.
    @Test func aSessionThatOnlyPickedUpAMessageDoesNotTakeAnotherSessionsThread() throws {
        let dir = tempDir(), c = bus(dir)
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir.appendingPathComponent("db")))
        func put(_ seq: Int64, _ ts: Int64, _ text: String, receipts: BusReceipts = .none) throws -> String? {
            let e = try #require(BusEnvelope.parse(text))
            return try pool.write { try BusStore.insert($0, bus: c, stream: "AGENTS", seq: seq, subject: nil, ts: ts, env: e, receipts: receipts) }
        }
        #expect(try put(1, 1000, "2026-11-27 bob@data#aaaa1111>alice: migration demain ?") == "aaaa1111")
        #expect(try put(2, 2000, "2026-11-27 alice@data#dead0001>bob: Re #aaaa1111 oui à 9 h 30") == "aaaa1111")
        #expect(try put(3, 3000, "2026-11-27 bob@data#aaaa1111>alice: noté") == "aaaa1111")
        // Alice's second session picks up Bob's last message, then writes to him about something else.
        let receipts = BusReceipts(lines: [.init(ts: 0, sender: "bob", thread: "aaaa1111", session: "cafe0001-0000-0000-0000-000000000000", at: 3500)])
        #expect(try put(4, 4000, "2026-11-27 alice@data#cafe0001>bob: la doc est en ligne", receipts: receipts) == "cafe0001bob")
        // Moving a misfiled message out by hand.
        #expect(try put(5, 5000, "2026-11-27 alice@data#dead0001>bob: Re #aaaa1111 autre sujet") == "aaaa1111")
        let to = try pool.write { try BusStore.detach($0, bus: c, stream: "AGENTS", seq: 5) }
        #expect(try threads(pool)["aaaa1111"] == [1, 2, 3])
        #expect(try threads(pool)[to] == [5])
        #expect(throws: BusStoreError.self) { try pool.write { try BusStore.detach($0, bus: c, stream: "AGENTS", seq: 1) } }
    }
}
