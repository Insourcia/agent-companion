@testable import AgtCore
import GRDB
import Testing

/// Wrap-up request before a usage limit (`RoomInbox.headsUpSource`): delivered only to a session at work.
struct LimitHeadsUpTests {
    func item(_ id: Int64, _ text: String, source: String = RoomInbox.headsUpSource) -> RoomInbox.Pending {
        RoomInbox.Pending(id: id, room: "headsup", author: "Agent Companion", text: text, createdAt: id * 1000, source: source)
    }

    @Test func onlyASessionAtWorkGetsTheRequestAndOnlyTheLatest() throws {
        let old = item(1, "USAGE NOTICE 91%"), new = item(2, "USAGE NOTICE 95%")
        // Idle, it would start a turn for nothing; and the next prompt is the user's, who has taken over.
        #expect(RoomInbox.wakeContext([old, new]) == nil)
        #expect(RoomInbox.context([old, new]) == nil)
        let (text, ids) = try #require(RoomInbox.wakeContext([old, new], working: true))
        #expect(ids == [1, 2])
        #expect(text.hasPrefix("⚠️ ") && text.hasSuffix("USAGE NOTICE 95%") && !text.contains("91%"))
    }

    @Test func otherMessagesKeepTheirOwnPath() throws {
        let ask = item(3, "Tu peux relancer ?", source: "room"), h = item(4, "USAGE NOTICE 92%")
        let w = try #require(RoomInbox.wakeContext([ask, h]))
        #expect(w.ids == [3] && !w.text.contains("USAGE NOTICE"))
        #expect(RoomInbox.context([ask, h])?.ids == [3])
    }

    @Test func typingDropsAPendingRequest() throws {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        try q.write { db in
            _ = try RoomInbox.post(db, room: "headsup", session: "s1", author: "Agent Companion", text: "USAGE NOTICE",
                                   now: 1000, source: RoomInbox.headsUpSource)
            _ = try RoomInbox.post(db, room: "r", session: "s1", author: "bob", text: "Salut", now: 1000)
            try RoomInbox.dropHeadsUps(db, session: "s1", now: 2000)
            #expect(try RoomInbox.pending(db, session: "s1").map(\.text) == ["Salut"])
        }
    }
}
