@testable import AgtQuota
import GRDB
import Testing

struct WindowOpenerTests {
    let min: Int64 = 60_000
    let hour: Int64 = 3_600_000
    /// 10:00 on some day: the previous window has just reset.
    let reset: Int64 = 1_000 * 3_600_000

    func windows(reset: Int64?, week: Double = 40) -> [QuotaWindow] {
        [QuotaWindow(window: "five_hour", utilization: 0, resetsAt: reset), QuotaWindow(window: "seven_day", utilization: week, resetsAt: self.reset + 50 * hour)]
    }

    var on: WindowOpener.Entry { var e = WindowOpener.Entry(); e.enabled = true; return e }

    @Test func opensOnlyAFreeWindowOfAnAccountThatHasOne() {
        func due(_ e: WindowOpener.Entry, _ w: [QuotaWindow], at now: Int64) -> Bool { WindowOpener.isDue(e, windows: w, readAt: now, now: now) }
        #expect(due(on, windows(reset: reset), at: reset + min))
        #expect(due(on, windows(reset: nil), at: reset))
        #expect(!due(on, windows(reset: reset), at: reset - min))
        #expect(!due(on, windows(reset: reset), at: reset + 5_000))
        #expect(!due(WindowOpener.Entry(), windows(reset: nil), at: reset))
        // Accounts without a 5-hour limit.
        #expect(!due(on, [QuotaWindow(window: "seven_day", utilization: 10, resetsAt: nil)], at: reset))
        #expect(!due(on, [], at: reset))
    }

    @Test func leavesTheEndOfTheWeekToTheUser() {
        #expect(!WindowOpener.isDue(on, windows: windows(reset: nil, week: 95), readAt: reset, now: reset))
        #expect(WindowOpener.isDue(on, windows: windows(reset: nil, week: 94), readAt: reset, now: reset))
        // Old reading of a week that has reset since.
        #expect(WindowOpener.isDue(on, windows: windows(reset: nil, week: 100), readAt: reset, now: reset + 51 * hour))
    }

    @Test func retriesOnceThenWaitsAnHour() {
        var e = on
        e.tries = 1; e.lastTryAt = reset
        #expect(!WindowOpener.isDue(e, windows: windows(reset: nil), readAt: reset, now: reset + min))
        #expect(WindowOpener.isDue(e, windows: windows(reset: nil), readAt: reset, now: reset + 2 * min))
        e.tries = 2
        #expect(!WindowOpener.isDue(e, windows: windows(reset: nil), readAt: reset, now: reset + 30 * min))
        #expect(WindowOpener.isDue(e, windows: windows(reset: nil), readAt: reset, now: reset + hour))
    }

    @Test func aSentMessageCountsUntilAReadingSaysOtherwise() {
        var e = on
        e.tries = 1; e.lastTryAt = reset; e.sent = true
        #expect(!WindowOpener.isDue(e, windows: windows(reset: nil), readAt: reset - min, now: reset + 3 * hour))
        #expect(WindowOpener.isDue(e, windows: windows(reset: nil), readAt: reset + min, now: reset + 3 * min))
        #expect(WindowOpener.isDue(e, windows: windows(reset: nil), readAt: reset - min, now: reset + 5 * hour))
    }

    @Test func countsOnlyTheWindowsItOpened() {
        var e = on
        e.tries = 1; e.lastTryAt = reset + 7 * min; e.sent = true
        WindowOpener.settle(&e, windows: windows(reset: nil), now: reset + 8 * min)
        #expect(e.tries == 1)
        var other = e
        WindowOpener.settle(&e, windows: windows(reset: reset + 5 * hour), now: reset + 8 * min)
        #expect(e.openings.map(\.at) == [reset + 7 * min])
        #expect(e.tries == 0 && !e.sent)
        // Opened by the user two hours later, the message having failed to open one.
        WindowOpener.settle(&other, windows: windows(reset: reset + 7 * hour), now: reset + 2 * hour)
        #expect(other.openings.isEmpty && other.tries == 0)
    }

    @Test func measuresTheTimeGainedFromTheFirstUse() throws {
        let q = try DatabaseQueue()
        try q.write { db in
            try db.execute(sql: """
                CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT);
                CREATE TABLE session_copies(id INTEGER PRIMARY KEY, profile_id INTEGER);
                CREATE TABLE messages(ts INTEGER, copy_id INTEGER, tokens_in INTEGER);
                INSERT INTO session_copies VALUES(1, 2), (2, 3);
                """)
            try WindowOpener.update(db, account: "a") { e in
                e.enabled = true
                e.openings = [.init(at: reset, resetsAt: reset + 5 * hour), .init(at: reset + 5 * hour, resetsAt: reset + 10 * hour)]
            }
            for (ts, copy) in [(reset + hour, 2), (reset + 2 * hour, 1), (reset + 3 * hour, 1)] {
                try db.execute(sql: "INSERT INTO messages VALUES(?, ?, 10)", arguments: [ts, copy])
            }
            try WindowOpener.recordFirstUses(db, account: "a", profiles: [2])
            let s = WindowOpener.summary(try #require(try WindowOpener.read(db)["a"]))
            #expect(s == .init(opened: 2, used: 1, gainedMs: 2 * hour))
        }
    }
}
