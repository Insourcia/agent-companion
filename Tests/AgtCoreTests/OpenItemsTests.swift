@testable import AgtCore
import Foundation
import GRDB
import Testing

/// “Work through these” (`OpenItems`): what the session receives, and when.
@Suite struct OpenItemsTests {
    static let skill = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/bundle/skills/open-items/SKILL.md")
    let points = [OpenPoint(id: 4, text: "écrire les tests", origin: "machine", done: true),
                  OpenPoint(id: 7, text: "pousser la branche", origin: "machine", done: false),
                  OpenPoint(id: 9, text: "rappeler Paul", origin: "user", done: false)]

    func item(_ id: Int64, _ source: String, _ text: String = "Salut") -> RoomInbox.Pending {
        RoomInbox.Pending(id: id, room: source, author: "bob", text: text, createdAt: id * 1000, source: source)
    }

    @Test func requestCarriesTheStepsOfTheBundledSkillAndTheListItself() throws {
        let skill = try String(contentsOf: Self.skill, encoding: .utf8)
        let text = try #require(OpenItems.request(skill: skill, listing: OpenItems.listing(points, readAt: nil)))
        #expect(text.contains("[ ] id 7  pousser la branche\n[ ] id 9  rappeler Paul"))
        #expect(!text.contains("écrire les tests"))
        #expect(text.contains("## 1. Check each item") && text.contains("agco point --self done --id <id>"))
        // Nothing left of what only Claude Code interprets, and short enough for a hook's output.
        #expect(!text.contains("$ARGUMENTS") && !text.contains("!`") && !text.contains("allowed-tools"))
        #expect(text.count < 7000)
        #expect(OpenItems.request(skill: "no front matter", listing: "x") == nil)
        #expect(OpenItems.request(skill: "---\nname: x\n---\nno list", listing: "x") == nil)
    }

    @Test func onlyASessionAtRestGetsItAloneAndWithoutTheSafeguard() throws {
        let ask = item(3, RoomInbox.openItemsSource, "THE LIST"), bus = item(2, "bus")
        let w = try #require(RoomInbox.wakeContext([bus, ask]))
        #expect(w.ids == [3])
        #expect(w.text.hasPrefix("☑️ ") && w.text.hasSuffix("\nTHE LIST") && !w.text.contains(RoomInbox.wakeNotice))
        // At work, or in front of a permission request: it waits, and does not hold the other messages back.
        #expect(RoomInbox.wakeContext([ask], working: true, atRest: false) == nil)
        #expect(RoomInbox.wakeContext([ask], working: false, atRest: false) == nil)
        #expect(RoomInbox.wakeContext([bus, ask], working: true, atRest: false)?.ids == [2])
        #expect(RoomInbox.wakeContext([item(1, "bus", RoomInbox.infoMarker + " merged"), ask], working: true, atRest: false) == nil)
        // The user types: their prompt goes first, the request stays in the queue.
        #expect(RoomInbox.context([ask]) == nil)
        #expect(RoomInbox.context([bus, ask])?.ids == [2])
    }

    @Test func numbersCopiedInFrontOfStoredItemsAreRemoved() throws {
        let q = try DatabaseQueue()
        let before = AgtSchema.extraMigrations.firstIndex { $0.0 == "v40-open-points-prefix" }!
        try AgtSchema.migrator(upTo: before + 1).migrate(q)
        try q.write { db in
            for (origin, text) in [("machine", "[20418] Review the MR"), ("machine", "[7] [12] Deploy"), ("machine", "[WIP] Ship"),
                                   ("machine", "Read [12] again"), ("machine", "[3a] Check"), ("user", "[42] Mine")] {
                try db.execute(sql: "INSERT INTO open_points(session_id, text, origin) VALUES('s', ?, ?)", arguments: [text, origin])
            }
        }
        try AgtSchema.migrator.migrate(q)
        #expect(try q.read { try Queries.openPoints($0, session: "s").map(\.text) }
            == ["Review the MR", "Deploy", "[WIP] Ship", "Read [12] again", "[3a] Check", "[42] Mine"])
    }

    @Test func theButtonFollowsTheRequest() {
        func stage(_ r: OpenItems.Request?, live: Bool = true, atRest: Bool = true, listening: Bool = true) -> OpenItems.Stage {
            OpenItems.stage(r, live: live, atRest: atRest, listening: listening, now: 100_000)
        }
        #expect(stage(nil) == .ready)
        #expect(stage(nil, listening: false) == .reopen, "at rest without a watch, it would never hear the request")
        #expect(stage(nil, atRest: false, listening: false) == .ready, "the end of its turn starts a watch")
        #expect(stage(nil, live: false) == .reopen)
        #expect(stage(.init(askedAt: 1)) == .queued)
        #expect(stage(.init(askedAt: 1, takenAt: 2), atRest: false) == .working)
        #expect(stage(.init(askedAt: 1, takenAt: 90_000)) == .working, "just taken, the turn is about to start")
        #expect(stage(.init(askedAt: 1, takenAt: 2)) == .ready)
        #expect(stage(.init(askedAt: 1, takenAt: 2, ended: true), atRest: false) == .ready, "another turn is running")
        #expect(stage(.init(askedAt: 1, takenAt: 2, ended: true), live: false) == .reopen)
    }

    @Test func oneRequestAtATimeAndItCanBeTakenBack() throws {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        try q.write { db in
            #expect(try OpenItems.lastRequest(db, session: "s1") == nil)
            try OpenItems.ask(db, session: "s1", now: 1000)
            try OpenItems.ask(db, session: "s1", now: 2000)
            #expect(try RoomInbox.pending(db, session: "s1").count == 1)
            #expect(try OpenItems.lastRequest(db, session: "s1") == .init(askedAt: 2000))
            #expect(try OpenItems.cancel(db, session: "s1"))
            #expect(try !OpenItems.cancel(db, session: "s1"))
            try OpenItems.ask(db, session: "s1", now: 3000)
            try RoomInbox.markDelivered(db, ids: try RoomInbox.pending(db, session: "s1").map(\.id), now: 4000)
            #expect(try OpenItems.lastRequest(db, session: "s1") == .init(askedAt: 3000, takenAt: 4000))
            // Its turn ends with the first Stop recorded after that.
            for (stop, ended) in [(3500, false), (9000, true)] {
                var h = HookState(sessionID: "s1"); h.stopAt = Int64(stop)
                try h.save(db)
                #expect(try OpenItems.lastRequest(db, session: "s1")?.ended == ended)
            }
            // Taken: no longer cancellable, and a new one can be asked.
            #expect(try !OpenItems.cancel(db, session: "s1"))
            try OpenItems.ask(db, session: "s1", now: 5000)
            #expect(try OpenItems.lastRequest(db, session: "s1") == .init(askedAt: 5000))
        }
    }
}
