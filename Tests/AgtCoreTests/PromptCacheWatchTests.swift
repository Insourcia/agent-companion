@testable import AgtCore
import Foundation
import GRDB
import Testing

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func session(_ id: String, status: String?, waiting: String? = nil, state: SessionState = .live) -> SessionSummary {
    SessionSummary(id: id, title: id, titleOrigin: .generated, state: state, project: nil, startedAt: nil, lastMessageAt: nil,
                   messageCount: 0, subagentCount: 0, model: nil, profiles: [], pinned: false, costUSD: nil, tokensIn: 0,
                   tokensOut: 0, gitBranch: nil, rssBytes: nil, pid: 1, tty: nil, itermSessionID: nil, itermWindow: nil,
                   itermTab: nil, liveStatus: status, sleptAt: nil, cwd: nil, waitingFor: waiting)
}

/// A cache whose last reply was `ago` seconds before `now`.
private func cache(ago: TimeInterval, long: Bool = true) -> PromptCache {
    PromptCache(lastAt: now.addingTimeInterval(-ago), ttl: long ? 3600 : 300, contextTokens: 200_000, model: "claude-opus-5-5")
}

@Test func sessionDoneWithItsTurnIsCountedDown() {
    // The case the countdown used to miss: a session idle after its turn, 9 minutes left on a 1-hour cache.
    let pick = PromptCacheWatch.current([session("a", status: "idle")], caches: ["a": cache(ago: 3060)], at: now)
    #expect(pick?.session.id == "a")
}

@Test func sessionWaitingForTheUserIsCountedDown() {
    let pick = PromptCacheWatch.current([session("a", status: "waiting", waiting: "permission prompt")],
                                        caches: ["a": cache(ago: 200, long: false)], at: now)
    #expect(pick?.session.id == "a")
}

@Test func workingOrClosedSessionsAreNotCountedDown() {
    let caches = ["busy": cache(ago: 3060), "asleep": cache(ago: 3060)]
    let sessions = [session("busy", status: "busy"), session("asleep", status: nil, state: .asleep)]
    #expect(PromptCacheWatch.current(sessions, caches: caches, at: now) == nil)
}

@Test func countdownStartsInTheLastStretch() {
    let s = [session("a", status: "idle")]
    // 1-hour cache: 10 minutes. 5-minute cache: 2 minutes.
    #expect(PromptCacheWatch.current(s, caches: ["a": cache(ago: 2990)], at: now) == nil)
    #expect(PromptCacheWatch.current(s, caches: ["a": cache(ago: 3000)], at: now) != nil)
    #expect(PromptCacheWatch.current(s, caches: ["a": cache(ago: 170, long: false)], at: now) == nil)
    #expect(PromptCacheWatch.current(s, caches: ["a": cache(ago: 180, long: false)], at: now) != nil)
    // Expired: nothing left to save.
    #expect(PromptCacheWatch.current(s, caches: ["a": cache(ago: 3600)], at: now) == nil)
}

@Test func earliestExpiryInItsLastStretchWins() {
    let s = [session("long", status: "idle"), session("short", status: "idle"), session("later", status: "idle")]
    // "short" expires first (4 min) but is not yet in its 2-minute stretch; "long" (8 min) is in its 10-minute one.
    let caches = ["long": cache(ago: 3120), "short": cache(ago: 60, long: false), "later": cache(ago: 3060)]
    #expect(PromptCacheWatch.current(s, caches: caches, at: now)?.session.id == "long")
}

@Test func nextCheckTicksOnTheSecondWhileCounting() throws {
    // 539.5 s left shows 9:00; it turns to 8:59 half a second later.
    let next = try #require(PromptCacheWatch.nextCheck([session("a", status: "idle")], caches: ["a": cache(ago: 3060.5)], at: now))
    #expect(abs(next.timeIntervalSince(now) - 0.51) < 0.001)
}

@Test func nextCheckWakesWhenTheNextStretchStarts() throws {
    // 1-hour cache written 20 minutes ago: its stretch starts in 30 minutes. A working session does not count.
    let s = [session("a", status: "idle"), session("b", status: "busy")]
    let next = try #require(PromptCacheWatch.nextCheck(s, caches: ["a": cache(ago: 1200), "b": cache(ago: 3000)], at: now))
    #expect(abs(next.timeIntervalSince(now) - 1800) < 0.001)
    #expect(PromptCacheWatch.nextCheck([session("b", status: "busy")], caches: ["b": cache(ago: 1200)], at: now) == nil)
}

// MARK: Idle compaction and the shared rule

@Test func aSessionWaitingForTheUserCountsEvenIfReportedWorking() {
    // A hook saw the question before the registry left `busy`: the user's answer still reads the cache.
    let pick = PromptCacheWatch.current([session("a", status: "busy", waiting: "input needed")], caches: ["a": cache(ago: 3060)], at: now)
    #expect(pick?.session.id == "a")
}

@Test func aCompactionComingCountsDownToIt() {
    var c = cache(ago: 2700)
    c.compactsAt = c.lastAt.addingTimeInterval(3240)
    // 54 minutes after the last request, 9 minutes from now: inside the 10-minute stretch, 6 minutes before expiry.
    #expect(c.deadline == now.addingTimeInterval(540))
    #expect(c.endsInCompaction)
    #expect(c.inCountdown(at: now))
    #expect(c.remaining(at: now) == 540)
    // Once its time has passed the context no longer serves, even though the cache has 6 minutes left.
    #expect(!c.isWarm(at: now.addingTimeInterval(541)))
}

@Test func theEarliestDeadlineWinsNotTheEarliestExpiry() {
    // "big" expires later (7 min) but is compacted in 1 minute; "small" expires in 3 minutes.
    var big = cache(ago: 3180)
    big.compactsAt = big.lastAt.addingTimeInterval(3240)
    let s = [session("small", status: "idle"), session("big", status: "idle")]
    #expect(PromptCacheWatch.current(s, caches: ["small": cache(ago: 3420), "big": big], at: now)?.session.id == "big")
}

// MARK: Reading the cache from the database

private func database(settings: String? = nil) throws -> (DatabaseQueue, String) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("prompt-cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    if let settings { try Data(settings.utf8).write(to: dir.appendingPathComponent("settings.json")) }
    let q = try DatabaseQueue()
    try AgtSchema.migrator.migrate(q)
    try q.write { db in
        try db.execute(sql: "INSERT INTO profiles(id, config_dir) VALUES (1, ?)", arguments: [dir.path])
        try db.execute(sql: "INSERT INTO sessions(id) VALUES ('s')")
    }
    return (q, dir.path)
}

private let t0: Int64 = 1_800_000_000_000

/// A prompt or tool result at `at`, and the reply to it `latency` ms later, carrying the usage.
private func exchange(_ db: Database, at: Int64, latency: Int64 = 4000, tokensIn: Int64, tokensOut: Int64 = 500) throws {
    try db.execute(sql: "INSERT INTO messages(uuid, session_id, type, role, ts) VALUES (?, 's', 'user', 'user', ?)",
                   arguments: [UUID().uuidString, at])
    try db.execute(sql: """
        INSERT INTO messages(uuid, session_id, type, role, ts, model, tokens_in, tokens_out, cache_read, cache_write, cache_write_1h)
        VALUES (?, 's', 'assistant', 'assistant', ?, 'claude-opus-5-5', ?, ?, ?, 100, 100)
        """, arguments: [UUID().uuidString, at + latency, tokensIn, tokensOut, tokensIn - 100])
}

private func live(_ db: Database, status: String) throws {
    try db.execute(sql: "INSERT INTO live_processes(pid, proc_start, session_id, profile_id, status, seen_at) VALUES (1, 1, 's', 1, ?, ?)",
                   arguments: [status, t0])
}

@Test func theCacheStartsWhenTheRequestLeftNotWhenTheReplyCame() throws {
    let (q, _) = try database()
    try q.write { db in try exchange(db, at: t0, latency: 30_000, tokensIn: 50_000) }
    let c = try #require(try q.read { try PromptCache.load($0, sessionID: "s") })
    #expect(c.lastAt == Date(timeIntervalSince1970: Double(t0) / 1000))
    #expect(c.compactsAt == nil)
}

@Test func anIdleSessionAboveTwoHundredThousandTokensIsCompactedAfter54Minutes() throws {
    let (q, _) = try database()
    try q.write { db in try exchange(db, at: t0, tokensIn: 199_800, tokensOut: 300); try live(db, status: "idle") }
    let c = try #require(try q.read { try PromptCache.load($0, sessionID: "s") })
    #expect(c.compactsAt == Date(timeIntervalSince1970: Double(t0) / 1000 + 3240))
}

@Test func noCompactionBelowTheThresholdWhileWaitingWithTheSettingOffOrWithoutAProcess() throws {
    // Below 200,000 tokens.
    var (q, _) = try database()
    try q.write { db in try exchange(db, at: t0, tokensIn: 150_000); try live(db, status: "idle") }
    #expect(try q.read { try PromptCache.load($0, sessionID: "s") }?.compactsAt == nil)
    // Waiting for an answer: Claude Code does not compact in the middle of a turn.
    (q, _) = try database()
    try q.write { db in try exchange(db, at: t0, tokensIn: 250_000); try live(db, status: "waiting") }
    #expect(try q.read { try PromptCache.load($0, sessionID: "s") }?.compactsAt == nil)
    // Turned off in the profile's settings.
    (q, _) = try database(settings: #"{"idleCompaction": false}"#)
    try q.write { db in try exchange(db, at: t0, tokensIn: 250_000); try live(db, status: "idle") }
    #expect(try q.read { try PromptCache.load($0, sessionID: "s") }?.compactsAt == nil)
    // Not running: only a live process compacts.
    (q, _) = try database()
    try q.write { db in try exchange(db, at: t0, tokensIn: 250_000) }
    #expect(try q.read { try PromptCache.load($0, sessionID: "s") }?.compactsAt == nil)
}

@Test func aCompactedSessionHasNoCacheLeftToSave() throws {
    let (q, _) = try database()
    try q.write { db in
        try exchange(db, at: t0, tokensIn: 235_000); try live(db, status: "idle")
        try db.execute(sql: "INSERT INTO messages(uuid, session_id, type, role, ts, is_meta) VALUES ('b', 's', 'system', 'compact_boundary', ?, 1)",
                       arguments: [t0 + 3_274_000])
    }
    #expect(try q.read { try PromptCache.load($0, sessionID: "s") } == nil)
    // The next reply starts a cache again.
    try q.write { db in try exchange(db, at: t0 + 4_000_000, tokensIn: 32_000) }
    #expect(try q.read { try PromptCache.load($0, sessionID: "s") }?.contextTokens == 32_000)
}
