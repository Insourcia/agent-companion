@testable import AgtCore
import Foundation
import Testing

// MARK: Stall decision

private let min15: Int64 = 15 * 60_000
private let now: Int64 = 1_800_000_000_000

@Test func workingSessionSilentAndIdleIsStalled() {
    #expect(StallDetector.isStalled(status: "busy", lastOutputAt: now - min15, cpuMs: 2_000, now: now, thresholdMs: min15))
    #expect(StallDetector.isStalled(status: "busy", lastOutputAt: now - 40 * 60_000, cpuMs: 0, now: now, thresholdMs: min15))
}

@Test func recentOutputIsNotStalled() {
    #expect(!StallDetector.isStalled(status: "busy", lastOutputAt: now - min15 + 1, cpuMs: 0, now: now, thresholdMs: min15))
}

@Test func busyProcessTreeIsNotStalled() {
    // A build keeps a core busy: 60 s of CPU per minute, far over 3 s per minute.
    #expect(!StallDetector.isStalled(status: "busy", lastOutputAt: now - min15, cpuMs: 15 * 60_000, now: now, thresholdMs: min15))
    // Just over the cut-off for 15 minutes.
    #expect(!StallDetector.isStalled(status: "busy", lastOutputAt: now - min15, cpuMs: 15 * StallDetector.idleCPUMsPerMinute + 1,
                                     now: now, thresholdMs: min15))
    #expect(StallDetector.isStalled(status: "busy", lastOutputAt: now - min15, cpuMs: 15 * StallDetector.idleCPUMsPerMinute,
                                    now: now, thresholdMs: min15))
}

@Test func onlyWorkingSessionsCanBeStalled() {
    for status in ["idle", "waiting", "shell", nil] as [String?] {
        #expect(!StallDetector.isStalled(status: status, lastOutputAt: now - 2 * min15, cpuMs: 0, now: now, thresholdMs: min15))
    }
}

@Test func noVerdictWithoutAFullCPUWindowOrATranscript() {
    #expect(!StallDetector.isStalled(status: "busy", lastOutputAt: now - 2 * min15, cpuMs: nil, now: now, thresholdMs: min15))
    #expect(!StallDetector.isStalled(status: "busy", lastOutputAt: nil, cpuMs: 0, now: now, thresholdMs: min15))
}

@Test func idleTimeBeforeTheTurnDoesNotCount() {
    // Transcript untouched for an hour, but the session only started working 5 minutes ago.
    #expect(!StallDetector.isStalled(status: "busy", lastOutputAt: now - 60 * 60_000, workingSince: now - 5 * 60_000,
                                     cpuMs: 0, now: now, thresholdMs: min15))
    #expect(StallDetector.isStalled(status: "busy", lastOutputAt: now - 60 * 60_000, workingSince: now - 20 * 60_000,
                                    cpuMs: 0, now: now, thresholdMs: min15))
}

@Test func thresholdIsClampedToItsRange() {
    #expect(StallDetector.minutes(nil) == 15)
    #expect(StallDetector.minutes(2) == 5)
    #expect(StallDetector.minutes(90) == 60)
    #expect(StallDetector.minutes(30) == 30)
}

@Test func labelsSayHowLongNothingCameOut() {
    #expect(StallDetector.label(since: now - 14 * 60_000 - 30_000, now: now) == "No output for 14 min")
    #expect(StallDetector.label(since: now - 125 * 60_000, now: now) == "No output for 2 h")
    #expect(StallDetector.short(since: now - 14 * 60_000, now: now) == "no output · 14 min")
}

// MARK: Once per episode

@Test func oneNotificationPerEpisode() {
    var e = StallEpisodes()
    let write = now - min15
    let r1 = e.shouldNotify(session: "a", stalled: true, lastOutputAt: write)
    #expect(r1)
    let r2 = e.shouldNotify(session: "a", stalled: true, lastOutputAt: write)
    #expect(!r2)
    // Stops looking stuck (a CPU spike, a wait for the user), then looks stuck again: same episode.
    let r3 = e.shouldNotify(session: "a", stalled: false, lastOutputAt: write)
    #expect(!r3)
    let r4 = e.shouldNotify(session: "a", stalled: true, lastOutputAt: write)
    #expect(!r4)
    // Another session has its own episode.
    let r5 = e.shouldNotify(session: "b", stalled: true, lastOutputAt: write)
    #expect(r5)
}

@Test func newEpisodeOnlyAfterTheTranscriptMoves() {
    var e = StallEpisodes()
    let r6 = e.shouldNotify(session: "a", stalled: true, lastOutputAt: 1_000)
    #expect(r6)
    // The transcript moved: not stuck any more, then stuck again with a new last output.
    let r7 = e.shouldNotify(session: "a", stalled: false, lastOutputAt: 5_000)
    #expect(!r7)
    let r8 = e.shouldNotify(session: "a", stalled: true, lastOutputAt: 5_000)
    #expect(r8)
    let r9 = e.shouldNotify(session: "a", stalled: true, lastOutputAt: 5_000)
    #expect(!r9)
}

@Test func endedSessionsAreForgotten() {
    var e = StallEpisodes()
    let r10 = e.shouldNotify(session: "a", stalled: true, lastOutputAt: 1_000)
    #expect(r10)
    e.keep(only: [])
    let r11 = e.shouldNotify(session: "a", stalled: true, lastOutputAt: 1_000)
    #expect(r11)
}

// MARK: CPU window

@Test func cpuWindowSumsEachProcessGrowth() {
    var w = TreeCPUWindow()
    let t0: Int64 = 0
    w.record(session: "s", at: t0, processes: ["1:1": 10_000, "2:2": 500])
    // Not enough history for a 60 s window yet.
    #expect(w.used(session: "s", windowMs: 60_000, now: t0 + 30_000) == nil)
    w.record(session: "s", at: t0 + 30_000, processes: ["1:1": 10_400, "2:2": 600])
    // A child exits (its time vanishes from the tree) and a new one appears: no negative step, the new one counts in full.
    w.record(session: "s", at: t0 + 60_000, processes: ["1:1": 10_500, "3:3": 2_000])
    let minute: Int64? = w.used(session: "s", windowMs: 60_000, now: t0 + 60_000)
    let half: Int64? = w.used(session: "s", windowMs: 30_000, now: t0 + 60_000)
    #expect(minute == Int64(400 + 100 + 100 + 2_000))
    #expect(half == Int64(100 + 2_000))
    w.forget("s")
    #expect(w.used(session: "s", windowMs: 30_000, now: t0 + 60_000) == nil)
}

@Test func cpuWindowKeepsOnlyWhatItNeeds() {
    var w = TreeCPUWindow(keepMs: 60_000)
    for i in 0..<20 { w.record(session: "s", at: Int64(i) * 15_000, processes: ["1:1": Int64(i) * 100]) }
    #expect((w.samples["s"]?.count ?? 0) <= 6)
    let used: Int64? = w.used(session: "s", windowMs: 60_000, now: 19 * 15_000)
    #expect(used == Int64(400))
}
