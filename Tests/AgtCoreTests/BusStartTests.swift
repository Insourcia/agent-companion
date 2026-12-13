import Foundation
import GRDB
import Testing
@testable import AgtCore

/// A new session for a bus thread (2026-12-13): a colleague's request had gone to a Remote Control session that only
/// reports messages, and the user wanted a session of their own to work on it.
struct BusStartTests {
    let bus = "peer-acme"
    let now: Int64 = 1_800_000_000_000
    let paris = TimeZone(identifier: "Europe/Paris")!

    func message(_ seq: Int64, _ sender: String, _ text: String, at ts: Int64) -> BusStart.Message {
        BusStart.Message(stream: "P2P", seq: seq, sender: sender, ts: ts, text: text)
    }

    @Test func thePromptCarriesTheThreadAndHowToReply() {
        let msgs = [message(194, "victor@acme#4ee044bc", "Peux-tu investiguer la charge de l'API ?", at: now),
                    message(195, "alice@app#11112222", "Je regarde.", at: now + 60_000)]
        let p = BusStart.prompt(bus: bus, busLabel: "Acme", thread: "4ee044bc", me: "alice", messages: msgs, timeZone: paris)
        #expect(p.text.contains("thread #4ee044bc of the bus “Acme” with victor"))
        let first = p.text.range(of: "investiguer")!.lowerBound, second = p.text.range(of: "Je regarde")!.lowerBound
        #expect(first < second, "oldest first")
        #expect(p.text.contains("you (alice)"))
        #expect(p.text.contains("agco bus send victor \"<reply>\" --bus peer-acme --thread #4ee044bc"))
        #expect(p.carried == ["peer-acme/P2P/194", "peer-acme/P2P/195"])
    }

    @Test func aLongThreadKeepsItsLatestMessages() {
        let msgs = (1...10).map { message(Int64($0), "victor@acme#aa", "message \($0) " + String(repeating: "x", count: 100), at: now + Int64($0)) }
        let p = BusStart.prompt(bus: bus, busLabel: "Acme", thread: "aa", me: "alice", messages: msgs, maxChars: 350, timeZone: paris)
        #expect(p.text.contains("message 10 "))
        #expect(!p.text.contains("message 1 "))
        #expect(p.text.contains("earlier messages left out: agco bus show #aa --bus peer-acme"))
        #expect(p.carried.count == 10, "the left-out messages are not delivered again either")
    }

    @Test func theLaunchCommandReadsThePromptFromItsFile() {
        let cmd = BusStart.launchCommand(cwd: "/Users/a/My Repo", configDir: "/Users/a/.claude-2", session: "abc", promptFile: "/tmp/agco-bus-abc.txt")
        #expect(cmd == "cd '/Users/a/My Repo' && CLAUDE_CONFIG_DIR=/Users/a/.claude-2 claude --session-id abc -- \"$(cat /tmp/agco-bus-abc.txt)\"")
        #expect(cmd.utf8.count < 1000)
    }

    @Test func aStartIsTakenOnceAndExpires() {
        let s = BusStarts()
        let p = BusStarts.Pending(bus: bus, identity: "alice", thread: "aa", carried: [], promptFile: nil, at: now)
        s.add("new", p)
        #expect(s.take("new", now: now + 1000) == p)
        #expect(s.take("new", now: now + 2000) == nil)
        s.add("late", p)
        #expect(s.take("late", now: now + BusStarts.ttl + 1) == nil, "a tab that never started leaves the thread where it was")
    }

    /// The thread, held by `holder`, with the opening message delivered to it, one queued for an asleep session, and one
    /// that came while the new session was starting.
    func thread() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        try q.write { db in
            for (seq, text, ts) in [(194, "Peux-tu investiguer ?", now), (196, "Et aussi les robots.", now + 120_000)] as [(Int, String, Int64)] {
                try db.execute(sql: """
                    INSERT INTO bus_messages(bus_id, stream, seq, sender, recipient, thread, ts, text)
                    VALUES(?, 'P2P', ?, 'victor@acme#4ee044bc', 'alice', '4ee044bc', ?, ?)
                    """, arguments: [bus, seq, ts, text])
            }
            try db.execute(sql: "INSERT INTO bus_threads(bus_id, thread, claimed_by) VALUES(?, '4ee044bc', 'holder')", arguments: [bus])
            let room = "\(bus) #4ee044bc"
            let delivered = try RoomInbox.post(db, room: room, session: "holder", author: "victor", text: "Peux-tu investiguer ?",
                                               now: now, source: "bus", ref: "\(bus)/P2P/194")
            try RoomInbox.markDelivered(db, ids: [delivered], now: now + 1000)
            _ = try RoomInbox.post(db, room: room, session: "asleep", author: "victor", text: "Peux-tu investiguer ?",
                                   now: now, source: "bus", ref: "\(bus)/P2P/194")
            let later = try RoomInbox.post(db, room: room, session: "holder", author: "victor", text: "Et aussi les robots.",
                                           now: now + 120_000, source: "bus", ref: "\(bus)/P2P/196")
            try RoomInbox.markDelivered(db, ids: [later], now: now + 121_000)
        }
        return q
    }

    @Test func theStartedSessionTakesTheThreadWithoutRepeats() throws {
        let q = try thread()
        let queued = try q.write {
            try BusDelivery.handToStarted($0, bus: bus, identity: "alice", thread: "4ee044bc", to: "new",
                                          carried: ["\(bus)/P2P/194"], now: now + 200_000)
        }
        #expect(queued == 1, "only the message that came after the first prompt")
        let row = try q.read { try Row.fetchOne($0, sql: "SELECT claimed_by, handed_at FROM bus_threads WHERE thread='4ee044bc'") }
        #expect(row?["claimed_by"] == "new")
        #expect((row?["handed_at"] as Int64?) == now + 200_000)
        let pending = try q.read { try RoomInbox.pending($0, session: "new") }
        #expect(pending.map(\.text) == ["Et aussi les robots."])
        let asleep = try q.read { try RoomInbox.pending($0, session: "asleep") }
        #expect(asleep.isEmpty, "the first prompt carried it: nobody gets it again")
    }
}

/// Words a session is matched on (`BusElection.about`).
struct BusElectionAboutTests {
    @Test func theHomeFolderAndAProgramsPromptSayNothing() {
        let wake = "<task-notification><summary>📬 Message received by Agent Companion</summary></task-notification> pour cette session"
        let about = BusElection.about(title: nil, firstPrompt: wake, cwd: "/Users/alice/Perso/Insourcia", home: "/Users/alice")
        #expect(about == "Perso/Insourcia")
        let words = BusElection.words(about)
        #expect(!words.contains("alice") && !words.contains("users") && !words.contains("pour"))
    }

    @Test func theShownTitleComesFirst() {
        #expect(BusElection.about(title: "Bus Victor : cold email", firstPrompt: "Fix the build", cwd: "/Users/a/app", home: "/Users/a")
                == "Bus Victor : cold email app")
        #expect(BusElection.about(title: "  ", firstPrompt: "Fix the build", cwd: "/opt/app", home: "/Users/a") == "Fix the build /opt/app")
    }

    /// 2026-12-12: "Salut Alice" shared "alice" with every session through `/Users/alice`, and a request with no topic
    /// in common went to the most recent one instead of staying free.
    @Test func aGreetingNoLongerElectsASession() {
        let rival = BusElection.Rival(session: "s1", scopes: ["app"],
                                      about: BusElection.about(title: "Dark mode", firstPrompt: nil, cwd: "/Users/alice/Perso/app", home: "/Users/alice"),
                                      lastActive: 1)
        let text = "Salut Alice, une question sur les factures OCR"
        #expect(BusElection.election([rival], scope: nil, text: text) == nil)
        var before = rival
        before.about = "Dark mode /Users/alice/Perso/app"
        #expect(BusElection.election([before], scope: nil, text: text)?.session == "s1", "what the full path used to elect")
    }
}
