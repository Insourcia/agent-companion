import AgtCore
@testable import AgtLifecycle
import Foundation
import Testing

/// Memory-budget hibernation (gap 89): pure choice, made-up sessions.
@Suite struct HibernationBudgetTests {
    let gb: Int64 = 1 << 30
    let hour: Int64 = 3_600_000

    /// Sessions from most idle to least idle: (idle hours, GB, reason already set).
    func run(_ rows: [(Double, Double, String?)], level: Hibernation.Level = .balanced, budget: Int64, total: Int64? = nil) -> [String] {
        var c = rows.enumerated().map { i, r in
            Hibernation.Candidate(session_id: "s\(i)", title: "s\(i)", idle_h: r.0, rss_bytes: Int64(r.1 * Double(gb)), reason: r.2)
        }
        let sum = total ?? c.reduce(0) { $0 + $1.rss_bytes }
        Hibernation.applyBudget(&c, idleMs: rows.map { Int64($0.0 * Double(hour)) }, level: level, budget: budget, total: sum)
        return c.filter { $0.reason == nil }.map(\.session_id)
    }

    @Test func budgetFollowsTheMachine() {
        #expect(Hibernation.budget(.balanced, ram: 8 * gb) == 2 * gb)
        #expect(Hibernation.budget(.balanced, ram: 64 * gb) == 16 * gb)
        #expect(Hibernation.budget(.balanced, ram: 24 * gb, factor: 0.4) == Int64(2.4 * Double(gb)), "pression pleine : 40 % du budget")
        #expect(Hibernation.budget(.frugal, ram: 100 * gb) == 15 * gb)
    }

    @Test func underBudgetNothingSleeps() {
        #expect(run([(48, 1, nil), (10, 1, nil)], budget: 4 * gb).isEmpty)
    }

    @Test func overBudgetTheMostIdleGoFirstDownTo80Percent() {
        // 6 GB for a budget of 4: we go below 3.2 GB, starting with the most idle.
        let slept = run([(30, 1, nil), (20, 2, nil), (10, 1, nil), (5, 2, nil)], budget: 4 * gb)
        #expect(slept == ["s0", "s1"], "6 → 5 → 3 Go : sous 3,2, on s'arrête")
    }

    @Test func protectedSessionsStayAndStillCount() {
        // The most idle one has a scheduled wakeup: it stays, and its memory still counts in the total.
        let slept = run([(30, 3, "réveil programmé"), (20, 1, nil), (10, 1, nil)], budget: 4 * gb)
        #expect(slept == ["s1", "s2"])
    }

    @Test func veryOldSessionsSleepEvenUnderBudget() {
        #expect(run([(200, 0.5, nil), (100, 0.5, nil)], level: .balanced, budget: 10 * gb) == ["s0"], "plus d'une semaine")
        #expect(run([(30, 0.5, nil), (2, 0.5, nil)], level: .frugal, budget: 10 * gb) == ["s0"], "économe : plus de 24 h")
        #expect(run([(900, 0.5, nil)], level: .large, budget: 10 * gb).isEmpty, "large : jamais sous le budget")
    }
}

@Suite struct HibernationLevelTests {
    @Test func oldRulesKeepTheirValues() {
        #expect(HibernationLevel(rawValue: "econome") == HibernationLevel(percent: 15))
        #expect(HibernationLevel.frugal.minIdleHours == 1 && HibernationLevel.frugal.maxIdleHours == 24)
        #expect(HibernationLevel.balanced.minIdleHours == 2 && HibernationLevel.balanced.maxIdleHours == 168)
        #expect(HibernationLevel.large.minIdleHours == 4 && HibernationLevel.large.maxIdleHours == nil)
        #expect(HibernationLevel(percent: 25).rawValue == "balanced")
        #expect(HibernationLevel(rawValue: "thrifty") == .frugal && HibernationLevel(rawValue: "wide") == .large)
        #expect(HibernationLevel(rawValue: "equilibre") == .balanced, "French name stored before v27")
    }

    @Test func policyTypedByHand() {
        #expect(HibernationLevel.policy("heures") == "hours" && HibernationLevel.policy("hours") == "hours")
        #expect(HibernationLevel.policy("econome") == "thrifty" && HibernationLevel.policy("budget-30") == "budget-30")
    }

    @Test func intermediateStepsRoundTrip() {
        let l = HibernationLevel(rawValue: "budget-30")
        #expect(l?.percent == 30 && l?.rawValue == "budget-30")
        #expect(l?.minIdleHours == 2.5 && l?.maxIdleHours == 336)
        #expect(HibernationLevel(percent: 50).maxIdleHours == nil)
        #expect(HibernationLevel(rawValue: "heures") == nil)
        #expect(HibernationLevel(rawValue: "budget-x") == nil)
    }
}
