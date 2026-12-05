import AgtCore
import Foundation
import GRDB
import Testing

/// Weekly recap: aggregation over a made-up history in a temporary database.
@Suite struct WeeklyRecapTests {
    static let day: Int64 = 86_400_000
    static let now: Int64 = 1_796_000_000_000

    func pool() throws -> DatabasePool {
        let pool = try AgtDatabase.openWriter(paths: tempPaths())
        // The history starts long before the window: the week is complete.
        try pool.write { try $0.execute(sql: "UPDATE settings SET value='1000' WHERE key='sleep_history.since'") }
        return pool
    }

    func sleep(_ db: Database, at: Int64, reason: String, bytes: Int64?, session: String = "s") throws {
        try db.execute(sql: "INSERT INTO sleep_history(at, session_id, event, reason, freed_bytes) VALUES(?,?,?,?,?)",
                       arguments: [at, session, "sleep", reason, bytes])
    }

    func wake(_ db: Database, at: Int64) throws {
        try db.execute(sql: "INSERT INTO sleep_history(at, session_id, event) VALUES(?, 's', 'wake')", arguments: [at])
    }

    func kill(_ db: Database, at: Int64, reason: String, bytes: Int64, processes: Int) throws {
        try db.execute(sql: """
            INSERT INTO leftover_kills(at, pid, proc_start, name, freed_bytes, rss_bytes, processes, reason)
            VALUES(?, 4242, 1000, 'node', ?, ?, ?, ?)
            """, arguments: [at, bytes, bytes, processes, reason])
    }

    @Test func emptyWeek() throws {
        let r = try pool().read { try WeeklyRecap.compute($0, now: Self.now) }
        #expect(r.isEmpty)
        #expect(r.from == Self.now - 7 * Self.day && r.to == Self.now)
        #expect(r.sleeps == 0 && r.wakes == 0 && r.leftover_stops == 0 && r.freed_bytes == 0 && r.counted_since == nil)
        #expect(r.memoryLine.detail == nil && r.sleepLine.detail == nil)
    }

    @Test func manualAndAutomaticAreCountedApart() throws {
        let pool = try pool()
        try pool.write { db in
            try sleep(db, at: Self.now - Self.day, reason: "manual", bytes: 1_000)
            try sleep(db, at: Self.now - 2 * Self.day, reason: "auto", bytes: 2_000)
            try sleep(db, at: Self.now - 3 * Self.day, reason: "auto", bytes: 4_000)
            // A sleep with no measured memory still counts as a sleep.
            try sleep(db, at: Self.now - 3 * Self.day, reason: "manual", bytes: nil)
            try wake(db, at: Self.now - Self.day / 2)
            try kill(db, at: Self.now - Self.day, reason: "manual", bytes: 300, processes: 3)
            try kill(db, at: Self.now - 4 * Self.day, reason: "auto", bytes: 500, processes: 1)
        }
        let r = try pool.read { try WeeklyRecap.compute($0, now: Self.now) }
        #expect(r.sleeps == 4 && r.sleeps_manual == 2 && r.sleeps_auto == 2)
        #expect(r.sleep_freed_manual_bytes == 1_000 && r.sleep_freed_auto_bytes == 6_000 && r.sleep_freed_bytes == 7_000)
        #expect(r.wakes == 1)
        #expect(r.leftover_stops == 2 && r.leftover_stops_manual == 1 && r.leftover_stops_auto == 1)
        #expect(r.leftover_processes == 4 && r.leftover_freed_bytes == 800)
        #expect(r.freed_bytes == 7_800)
        #expect(!r.isEmpty)
        #expect(r.leftoverLine.value == WeeklyRecap.number(4))
        // The JSON the daemon sends decodes back to the same recap.
        let back = try JSONValue.from(r).decode(WeeklyRecap.self)
        #expect(back == r)
    }

    @Test func windowIsTheLastSevenDaysBothEndsIncluded() throws {
        let pool = try pool()
        let from = Self.now - 7 * Self.day
        try pool.write { db in
            try sleep(db, at: from, reason: "manual", bytes: 1)              // first instant: in
            try sleep(db, at: from - 1, reason: "manual", bytes: 10)         // one ms before: out
            try sleep(db, at: Self.now, reason: "auto", bytes: 100)          // last instant: in
            try sleep(db, at: Self.now + 1, reason: "auto", bytes: 1_000)    // after: out
            try wake(db, at: from - 1)
            try kill(db, at: from, reason: "auto", bytes: 7, processes: 2)
            try kill(db, at: from - 1, reason: "auto", bytes: 70, processes: 5)
        }
        let r = try pool.read { try WeeklyRecap.compute($0, now: Self.now) }
        #expect(r.sleeps == 2 && r.sleep_freed_bytes == 101)
        #expect(r.wakes == 0)
        #expect(r.leftover_stops == 1 && r.leftover_processes == 2 && r.leftover_freed_bytes == 7)
    }

    @Test func historyYoungerThanTheWindowIsSaid() throws {
        let pool = try pool()
        try pool.write { try $0.execute(sql: "UPDATE settings SET value=? WHERE key='sleep_history.since'", arguments: ["\(Self.now - 2 * Self.day)"]) }
        let r = try pool.read { try WeeklyRecap.compute($0, now: Self.now) }
        #expect(r.counted_since == Self.now - 2 * Self.day)
        #expect(r.partialNote != nil)
    }

    @Test func recordKeepsTwoWeeksAndMigrationCarriesSleepingSessionsOver() throws {
        let paths = tempPaths()
        // A database from before v31, with one session asleep with its memory, one left asleep after a restart.
        let before = Array(AgtSchema.migrationIDs.prefix(while: { $0 != "v31-sleep-history" }))
        var pool: DatabasePool? = try AgtDatabase.openWriter(paths: paths, knownMigrations: before)
        try pool!.write { db in
            try db.execute(sql: "INSERT INTO sleep_states(session_id, slept_at, reason, freed_bytes) VALUES('a', 5000, 'manual', 123)")
            try db.execute(sql: "INSERT INTO sleep_states(session_id, slept_at, reason, freed_bytes) VALUES('b', 6000, 'auto', NULL)")
        }
        try pool!.close()
        pool = try AgtDatabase.openWriter(paths: paths)
        let rows = try pool!.read { try Row.fetchAll($0, sql: "SELECT session_id, at, event, reason, freed_bytes FROM sleep_history") }
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row["session_id"] as String == "a")
        #expect(row["freed_bytes"] as Int64 == 123)
        #expect(row["event"] as String == "sleep")
        #expect(try pool!.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key='sleep_history.since'") }.flatMap { Int64($0) } != nil)

        try pool!.write { db in
            try SleepHistory.record(db, sessionID: "c", event: .sleep, reason: "auto", freedBytes: 9, at: Self.now)
            try SleepHistory.record(db, sessionID: "c", event: .wake, at: Self.now + 15 * Self.day)
        }
        // The row from 5000 and the sleep 15 days before the wake are past the retention.
        let left = try pool!.read { try Row.fetchAll($0, sql: "SELECT session_id, event FROM sleep_history") }
        #expect(left.count == 1)
        #expect(left.first.map { $0["event"] as String } == "wake")
    }
}
