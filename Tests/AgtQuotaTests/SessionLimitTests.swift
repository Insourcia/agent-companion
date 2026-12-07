import AgtCore
@testable import AgtQuota
import Foundation
import Testing

/// Session blocked by a limit. Transcript lines trimmed to what matters, made-up values.
@Suite struct SessionLimitTests {
    let now: Int64 = 1_795_800_000_000

    @Test func readsTheLimitMessageOfTheTranscript() throws {
        let old = #"{"type":"assistant","timestamp":"2026-10-01T12:50:56.694Z","message":{"model":"<synthetic>","content":[{"type":"text","text":"You've hit your session limit · resets 3:50pm"}]},"quotaLimits":{"status":"rejected","resetsAt":1790862600,"rateLimitType":"five_hour"}}"#
        let h = try #require(SessionLimit.parse(old))
        #expect(h.resetsAt == 1_790_862_600_000 && h.window == "five_hour" && h.at == 1_790_859_056_694)
        let new = #"{"type":"assistant","timestamp":"2026-11-24T16:24:20.372Z","apiError":"usage_limit_reached","apiErrorParams":{"rate_limit_info":{"status":"rejected","resetsAt":1795809600,"rateLimitType":"seven_day"}},"quotaLimits":{"status":"rejected","resetsAt":1795809600}}"#
        #expect(SessionLimit.parse(new)?.window == "seven_day")
        // An accepted reading (allowed) is not a block.
        #expect(SessionLimit.parse(#"{"quotaLimits":{"status":"allowed","resetsAt":1795809600}}"#) == nil)
        #expect(SessionLimit.parse(#"{"type":"assistant","message":{}}"#) == nil)
    }

    @Test func aNewTurnOrAPassedResetLiftsTheBlock() {
        let hit = SessionLimit.Hit(at: now - 60_000, resetsAt: now + 3_600_000, window: "five_hour")
        let b = SessionLimit.block(hit: hit, lastPromptAt: now - 61_000, windows: [], readAt: nil, now: now)
        #expect(b == SessionLimit.Block(window: "five_hour", resetsAt: now + 3_600_000, source: .event))
        #expect(SessionLimit.block(hit: hit, lastPromptAt: now - 1_000, windows: [], readAt: nil, now: now) == nil, "nouveau tour")
        #expect(SessionLimit.block(hit: hit, lastPromptAt: nil, windows: [], readAt: nil, now: now + 3_700_000) == nil, "réinitialisée")
        // A later reading shows the window is back (early reset).
        let back = [QuotaWindow(window: "five_hour", utilization: 3, resetsAt: now + 5 * 3_600_000)]
        #expect(SessionLimit.block(hit: hit, lastPromptAt: nil, windows: back, readAt: now - 10_000, now: now) == nil)
    }

    @Test func anExhaustedAccountBlocksWithoutAMessage() {
        let ws = [QuotaWindow(window: "five_hour", utilization: 100, resetsAt: now + 600_000),
                  QuotaWindow(window: "seven_day", utilization: 100, resetsAt: now + 86_400_000),
                  QuotaWindow(window: "seven_day:Opus", utilization: 100, resetsAt: now + 2 * 86_400_000)]
        let b = SessionLimit.block(hit: nil, lastPromptAt: nil, windows: ws, readAt: now - 60_000, now: now)
        #expect(b == SessionLimit.Block(window: "seven_day", resetsAt: now + 86_400_000, source: .account), "la fenêtre qui bloque le plus longtemps")
        #expect(SessionLimit.block(hit: nil, lastPromptAt: nil, windows: ws, readAt: now - 2 * 3_600_000, now: now) == nil, "relevé trop vieux")
    }

    @Test func theMoveTargetIsAnotherAccountWithRoom() {
        func c(_ id: Int64, _ five: Double, _ week: Double, readAt: Int64? = nil) -> QuotaQueries.Current {
            QuotaQueries.Current(profileID: id, windows: [QuotaWindow(window: "five_hour", utilization: five, resetsAt: nil),
                                                          QuotaWindow(window: "seven_day", utilization: week, resetsAt: nil)],
                                 source: "endpoint", readAt: readAt ?? now - 60_000)
        }
        let cur = [c(1, 100, 40), c(2, 0, 10), c(3, 20, 30), c(4, 0, 0, readAt: now - 2 * 3_600_000), c(5, 95, 10)]
        let accounts: [Int64: String] = [1: "A", 2: "A", 3: "B", 4: "C", 5: "D"]
        let t = SessionLimit.moveTarget(from: 1, candidates: [1, 2, 3, 4, 5], current: cur, accounts: accounts, now: now)
        #expect(t?.profileID == 3 && t?.headroom == 70, "le même compte, un relevé vieux et un compte presque épuisé sont écartés")
        #expect(SessionLimit.moveTarget(from: 1, candidates: [1, 2], current: cur, accounts: accounts, now: now) == nil)
    }

    @Test func aWakeFiresAtTheResetUnlessTheUserCameBack() {
        let p = LimitWake.Plan(session: "s", at: now, createdAt: now - 3_600_000)
        #expect(LimitWake.decide(p, lastPromptAt: now - 3_700_000, now: now - 1) == .wait)
        #expect(LimitWake.decide(p, lastPromptAt: now - 3_700_000, now: now) == .fire)
        #expect(LimitWake.decide(p, lastPromptAt: now - 1_000, now: now) == .cancel, "nouveau tour après la demande")
        #expect(LimitWake.decide(p, lastPromptAt: nil, now: now + 7 * 3_600_000) == .cancel, "réveil manqué depuis trop longtemps")
    }

    @Test func theAutomaticResumePlansOnlySessionsStoppedMidTask() {
        let hit = SessionLimit.Hit(at: now - 60_000, resetsAt: now + 3_600_000, window: "five_hour")
        let hits = ["a": hit, "b": hit, "c": hit, "d": hit,
                    "e": SessionLimit.Hit(at: now - 7_200_000, resetsAt: now - 60_000, window: "five_hour")]
        let plans = LimitWake.autoPlans(hits: hits, lastPrompts: ["a": now - 120_000, "b": now - 1_000],
                                        planned: ["c"], dismissed: [LimitWake.dismissKey(session: "d", hitAt: hit.at)], now: now)
        #expect(plans == [LimitWake.Plan(session: "a", at: hit.resetsAt + LimitWake.delayMs, createdAt: now, auto: true, hitAt: hit.at)],
                "b: the user came back; c: already planned; d: cancelled for this limit; e: already reset")
        #expect(LimitWake.interrupted(hit: hit, lastPromptAt: nil))
        #expect(!LimitWake.interrupted(hit: nil, lastPromptAt: nil))
    }

    @Test func aPlanWrittenBeforeTheAutomaticResumeStillDecodes() throws {
        let old = #"[{"session":"s","at":1,"createdAt":0}]"#
        let plans = try JSONDecoder().decode([LimitWake.Plan].self, from: Data(old.utf8))
        #expect(plans.first?.auto == nil && plans.first?.hitAt == nil)
    }
}
