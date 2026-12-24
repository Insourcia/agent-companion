@testable import AgtQuota
import GRDB
import Testing

struct LimitResetReminderTests {
    let hour: Int64 = 3_600_000

    func database() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try q.write { try $0.execute(sql: "CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)") }
        return q
    }

    @Test func remindsOncePerLeadThenForgets() throws {
        try database().write { db in
            let end = 100 * hour
            try LimitResetReminder.set(db, profile: 1, expiresAt: end, now: 0)
            func due(_ at: Int64) throws -> [Int64] { try LimitResetReminder.takeDue(db, now: at).map(\.profile) }
            #expect(try due(end - 25 * hour).isEmpty)
            #expect(try due(end - 24 * hour) == [1])
            #expect(try due(end - 20 * hour).isEmpty)
            #expect(try due(end - 2 * hour) == [1])
            #expect(try due(end - hour).isEmpty)
            #expect(try LimitResetReminder.read(db)[1] != nil)
            #expect(try due(end).isEmpty)
            #expect(try LimitResetReminder.read(db).isEmpty)
        }
    }

    @Test func aLeadAlreadyPastWhenEnteredIsNotAnnounced() throws {
        try database().write { db in
            try LimitResetReminder.set(db, profile: 1, expiresAt: 20 * hour, now: 0)
            try LimitResetReminder.set(db, profile: 2, expiresAt: 200 * hour, now: 0)
            #expect(try LimitResetReminder.takeDue(db, now: hour).isEmpty)
            #expect(try LimitResetReminder.takeDue(db, now: 17 * hour).map(\.profile) == [1])
            try LimitResetReminder.set(db, profile: 2, expiresAt: nil, now: hour)
            #expect(try LimitResetReminder.read(db).keys.sorted() == [1])
        }
    }
}
