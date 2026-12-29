@testable import AgtCore
import Foundation
import GRDB
import Testing

@Suite struct WakeDeliveryTests {
    static let marker = "📬 Message received by Agent Companion [22:31]"

    static func enqueue() -> String {
        #"{"type":"queue-operation","operation":"enqueue","timestamp":"2026-12-05T21:31:40.226Z","content":"<task-notification>\n<summary>📬 Message received by Agent Companion</summary>\n</task-notification>\n<system-reminder>\nWoken: 📬 Message received by Agent Companion [22:31]\n"}"#
    }
    static let dequeue = #"{"type":"queue-operation","operation":"dequeue","timestamp":"2026-12-05T21:31:40.248Z"}"#
    static let turn = #"{"type":"user","message":{"role":"user","content":"<task-notification>\n📬 Message received by Agent Companion [22:31]\n"}}"#
    static let absorbed = #"{"type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":"📬 Message received by Agent Companion [22:31]"}"#
    static let other = #"{"type":"assistant","message":{"role":"assistant","content":"working"}}"#

    @Test func aTurnCarryingTheMessagesConfirmsDelivery() {
        #expect(WakeDelivery.verdict(lines: [Self.enqueue(), Self.dequeue, Self.turn], marker: Self.marker, elapsed: 5) == .confirmed)
        #expect(WakeDelivery.verdict(lines: [Self.enqueue(), Self.absorbed], marker: Self.marker, elapsed: 5) == .confirmed)
    }

    /// 2026-12-05: queued, taken out of the queue 22 ms later, and no turn.
    @Test func leavingTheQueueWithoutATurnIsLostAfterTheGrace() {
        let lines = [Self.enqueue(), Self.dequeue, Self.other]
        #expect(WakeDelivery.verdict(lines: lines, marker: Self.marker, elapsed: 10) == .waiting)
        #expect(WakeDelivery.verdict(lines: lines, marker: Self.marker, elapsed: WakeDelivery.grace) == .lost)
    }

    /// 2026-12-05: a watch started on a resume whose output never reached Claude Code's queue.
    @Test func neverQueuedIsLostAfterTheGrace() {
        #expect(WakeDelivery.verdict(lines: [], marker: Self.marker, elapsed: 10) == .waiting)
        #expect(WakeDelivery.verdict(lines: [Self.other], marker: Self.marker, elapsed: 61) == .lost)
    }

    @Test func stillQueuedBehindABusyTurnWaitsUpToTheLimit() {
        let lines = [Self.enqueue(), Self.other, Self.other]
        #expect(WakeDelivery.verdict(lines: lines, marker: Self.marker, elapsed: 600) == .waiting)
        #expect(WakeDelivery.verdict(lines: lines, marker: Self.marker, elapsed: WakeDelivery.maxWait) == .lost)
    }

    @Test func anEscapedMarkerStillConfirms() {
        let escaped = #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"\ud83d\udcec Message received by Agent Companion [22:31]"}]}}"#
        #expect(WakeDelivery.verdict(lines: [escaped], marker: Self.marker, elapsed: 5) == .confirmed)
    }

    @Test func aDequeueOfAnotherEntryBeforeOursIsIgnored() {
        #expect(WakeDelivery.verdict(lines: [Self.dequeue, Self.enqueue()], marker: Self.marker, elapsed: 120) == .waiting)
    }

    @Test func linesReadsOnlyCompleteLinesAfterTheOffset() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wake-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("old\n".utf8).write(to: url)
        let offset = try #require(WakeDelivery.size(path: url.path))
        let h = try FileHandle(forWritingTo: url)
        try h.seekToEnd()
        try h.write(contentsOf: Data("a\nb\npart".utf8))
        try h.close()
        #expect(WakeDelivery.lines(path: url.path, from: offset) == ["a", "b"])
        #expect(WakeDelivery.lines(path: url.path + ".missing", from: 0).isEmpty)
    }

    @Test func requeueTakesBackOnlyWhatThisAcknowledgementDelivered() throws {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        let (a, b): (Int64, Int64) = try q.write { db -> (Int64, Int64) in
            let a = try RoomInbox.post(db, room: "r", session: "s", author: "x", text: "one", source: "bus")
            let b = try RoomInbox.post(db, room: "r", session: "s", author: "x", text: "two", source: "bus")
            try RoomInbox.markDelivered(db, ids: [a], now: 1000)
            try RoomInbox.markDelivered(db, ids: [b], now: 2000)
            return (a, b)
        }
        let n = try q.write { try WakeDelivery.requeue($0, ids: [a, b], deliveredAt: 1000) }
        #expect(n == 1)
        let pending = try q.read { try RoomInbox.pending($0, session: "s") }
        #expect(pending.map(\.id) == [a])
        #expect(try q.read { try Int64.fetchOne($0, sql: "SELECT delivered_at FROM room_inbox WHERE id=?", arguments: [b]) } == 2000)
    }
}
