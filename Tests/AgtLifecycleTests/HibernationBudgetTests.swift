import AgtCore
@testable import AgtLifecycle
import Foundation
import Testing

/// Hibernation à budget mémoire (écart 89) : choix pur, sessions inventées.
@Suite struct HibernationBudgetTests {
    let gb: Int64 = 1 << 30
    let hour: Int64 = 3_600_000

    /// Sessions de la plus inactive à la moins inactive : (heures d'inactivité, Go, raison déjà posée).
    func run(_ rows: [(Double, Double, String?)], level: Hibernation.Level = .equilibre, budget: Int64, total: Int64? = nil) -> [String] {
        var c = rows.enumerated().map { i, r in
            Hibernation.Candidate(session_id: "s\(i)", title: "s\(i)", idle_h: r.0, rss_bytes: Int64(r.1 * Double(gb)), reason: r.2)
        }
        let sum = total ?? c.reduce(0) { $0 + $1.rss_bytes }
        Hibernation.applyBudget(&c, idleMs: rows.map { Int64($0.0 * Double(hour)) }, level: level, budget: budget, total: sum)
        return c.filter { $0.reason == nil }.map(\.session_id)
    }

    @Test func budgetFollowsTheMachine() {
        #expect(Hibernation.budget(.equilibre, ram: 8 * gb) == 2 * gb)
        #expect(Hibernation.budget(.equilibre, ram: 64 * gb) == 16 * gb)
        #expect(Hibernation.budget(.equilibre, ram: 24 * gb, factor: 0.4) == Int64(2.4 * Double(gb)), "pression pleine : 40 % du budget")
        #expect(Hibernation.budget(.econome, ram: 100 * gb) == 15 * gb)
    }

    @Test func underBudgetNothingSleeps() {
        #expect(run([(48, 1, nil), (10, 1, nil)], budget: 4 * gb).isEmpty)
    }

    @Test func overBudgetTheMostIdleGoFirstDownTo80Percent() {
        // 6 Go pour un budget de 4 : on descend sous 3,2 Go, en commençant par la plus inactive.
        let slept = run([(30, 1, nil), (20, 2, nil), (10, 1, nil), (5, 2, nil)], budget: 4 * gb)
        #expect(slept == ["s0", "s1"], "6 → 5 → 3 Go : sous 3,2, on s'arrête")
    }

    @Test func protectedSessionsStayAndStillCount() {
        // La plus inactive a un réveil programmé : elle reste, sa mémoire compte toujours dans le total.
        let slept = run([(30, 3, "réveil programmé"), (20, 1, nil), (10, 1, nil)], budget: 4 * gb)
        #expect(slept == ["s1", "s2"])
    }

    @Test func veryOldSessionsSleepEvenUnderBudget() {
        #expect(run([(200, 0.5, nil), (100, 0.5, nil)], level: .equilibre, budget: 10 * gb) == ["s0"], "plus d'une semaine")
        #expect(run([(30, 0.5, nil), (2, 0.5, nil)], level: .econome, budget: 10 * gb) == ["s0"], "économe : plus de 24 h")
        #expect(run([(900, 0.5, nil)], level: .large, budget: 10 * gb).isEmpty, "large : jamais sous le budget")
    }
}

@Suite struct HibernationLevelTests {
    @Test func oldRulesKeepTheirValues() {
        #expect(HibernationLevel(rawValue: "econome") == HibernationLevel(percent: 15))
        #expect(HibernationLevel.econome.minIdleHours == 1 && HibernationLevel.econome.maxIdleHours == 24)
        #expect(HibernationLevel.equilibre.minIdleHours == 2 && HibernationLevel.equilibre.maxIdleHours == 168)
        #expect(HibernationLevel.large.minIdleHours == 4 && HibernationLevel.large.maxIdleHours == nil)
        #expect(HibernationLevel(percent: 25).rawValue == "equilibre")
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
