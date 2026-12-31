@testable import AgtCore
import Foundation
import GRDB
import Testing

/// Sleeping sessions reopened for their scheduled wake-up: what the daemon does and when, and how the plans are kept.
@Suite struct ScheduledWakeTests {
    let at: Int64 = 1_798_631_220_000
    let minute: Int64 = 60_000

    func plan(openingAt: Int64? = nil, failed: Bool? = nil) -> ScheduledWake.Plan {
        .init(session: "s1", at: at, createdAt: at - 5 * 3_600_000, openingAt: openingAt, failed: failed)
    }
    func decide(_ p: ScheduledWake.Plan, _ s: ScheduledWake.State, _ now: Int64) -> ScheduledWake.Decision {
        ScheduledWake.decide(p, state: s, now: now)
    }

    @Test func aSleepingSessionIsReopenedTwoMinutesBefore() {
        #expect(decide(plan(), .asleep, at - 3 * minute) == .wait)
        #expect(decide(plan(), .asleep, at - 2 * minute) == .reopen)
        #expect(decide(plan(), .asleep, at + 3 * 3_600_000) == .reopen, "the Mac was asleep: still worth running")
        #expect(decide(plan(), .asleep, at + 6 * 3_600_000 + 1) == .expire)
    }

    @Test func aReopeningGetsTimeBeforeBeingTriedAgain() {
        let p = plan(openingAt: at - 2 * minute)
        #expect(decide(p, .asleep, at) == .wait && decide(p, .asleep, at + 3 * minute) == .reopen)
        #expect(decide(p, .closed, at) == .wait && decide(p, .closed, at + 3 * minute) == .drop, "closed by the user since")
        #expect(decide(plan(), .closed, at - 3_600_000) == .opening, "being resumed by someone else")
    }

    @Test func aFailedReopeningIsNotRetriedButStillHandedOver() {
        let p = plan(openingAt: at - 2 * minute, failed: true)
        #expect(decide(p, .asleep, at + 10 * minute) == .wait && decide(p, .asleep, at + 7 * 3_600_000) == .drop)
        #expect(decide(p, .running(since: at + 20 * minute), at + 21 * minute) == .check)
    }

    @Test func claudeCodeRunsTheWakeupOfASessionResumedInTime() {
        #expect(decide(plan(), .running(since: at - minute), at + 4 * minute) == .wait)
        #expect(decide(plan(), .running(since: at - minute), at + 5 * minute) == .check, "has it run?")
        #expect(decide(plan(), .running(since: at + minute), at + 2 * minute) == .check, "resumed too late: lost")
    }

    @Test func plansAreKeptPerSession() throws {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        try q.write { db in
            #expect(try ScheduledWake.plans(db).isEmpty)
            #expect(try ScheduledWake.remove(db, session: "s1") == false)
            try ScheduledWake.set(db, plan())
            try ScheduledWake.set(db, .init(session: "s2", at: at + 1, createdAt: 1))
            try ScheduledWake.update(db, plan()) { $0.openingAt = 7 }
            #expect(try ScheduledWake.plans(db).first { $0.session == "s1" }?.openingAt == 7)
            // Put to sleep again since: the old plan's change is dropped.
            try ScheduledWake.set(db, .init(session: "s1", at: at + 9, createdAt: at))
            try ScheduledWake.update(db, plan()) { $0.failed = true }
            #expect(try ScheduledWake.plans(db).first { $0.session == "s1" } == .init(session: "s1", at: at + 9, createdAt: at))
            #expect(try ScheduledWake.times(db) == ["s1": at + 9, "s2": at + 1])
            #expect(try ScheduledWake.remove(db, session: "s1"))
            #expect(try ScheduledWake.plans(db).map(\.session) == ["s2"])
        }
    }

    @Test func onlyASleepingSessionShowsItsWakeup() throws {
        let q = try DatabaseQueue()
        try AgtSchema.migrator.migrate(q)
        let now = nowMs()
        try q.write { db in
            for id in ["asleep", "awake"] {
                try db.execute(sql: "INSERT INTO sessions(id, last_message_at, message_count) VALUES(?, ?, 3)", arguments: [id, now])
                try ScheduledWake.set(db, .init(session: id, at: at, createdAt: now))
            }
            try db.execute(sql: "INSERT INTO sleep_states(session_id, slept_at, reason) VALUES('asleep', ?, 'manual')", arguments: [now])
        }
        func shown(_ id: String) throws -> Int64? { try q.read { try Queries.summary($0, id: id)?.wakeAt } }
        #expect(try shown("asleep") == at)
        #expect(try shown("awake") == nil)
    }

    @Test func theTimeSaysTheDayWhenItIsNotToday() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try #require(TimeZone(identifier: "Europe/Paris"))
        func ms(_ d: Int, _ h: Int, _ m: Int) throws -> Int64 {
            Int64(try #require(cal.date(from: DateComponents(year: 2026, month: 12, day: d, hour: h, minute: m))).timeIntervalSince1970 * 1000)
        }
        let now = try ms(10, 23, 30)
        let today = ScheduledWake.time(try ms(10, 23, 47), now: now, calendar: cal)
        let tomorrow = ScheduledWake.time(try ms(11, 0, 5), now: now, calendar: cal)
        let later = ScheduledWake.time(try ms(24, 9, 0), now: now, calendar: cal)
        #expect(today == "23:47")
        #expect(tomorrow.hasSuffix(" 00:05") && tomorrow.count > 6, "past midnight, the day is said")
        #expect(later.hasPrefix("24 ") && later.hasSuffix(" 09:00"))
    }

    @Test func theMissedTextSaysHowLateEachOneIs() {
        let t = ScheduledWake.missedText([(at + 30 * minute, "second"), (at, "first")], now: at + 95 * minute)
        #expect(t.contains("1 h 35 late") && t.contains("1 h 05 late"))
        #expect(t.range(of: "first")!.lowerBound < t.range(of: "second")!.lowerBound)
        #expect(ScheduledWake.missedText([(at, "p")], now: at + 9 * minute).contains("9 min late"))
    }
}
