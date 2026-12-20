@testable import AgtCore
import Foundation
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
