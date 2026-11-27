@testable import AgtLifecycle
import Foundation
import Testing

/// Hibernation adaptative (écart 93) : pression continue et effet sur une passe. Valeurs inventées.
@Suite struct MemoryPressureTests {
    typealias P = MemoryPressure

    @Test func freeMemoryMapsLinearlyBetweenCalmAndFull() {
        // Normale : 0 au-dessus de 50 % libre, 1 sous 15 %.
        #expect(P.instant(freePct: 70, level: 1, sensitivity: .normale) == 0)
        #expect(P.instant(freePct: 50, level: 1, sensitivity: .normale) == 0)
        #expect(abs(P.instant(freePct: 29, level: 1, sensitivity: .normale) - 0.6) < 1e-9, "le Mac de Nina le 23/11")
        #expect(P.instant(freePct: 15, level: 1, sensitivity: .normale) == 1)
        #expect(P.instant(freePct: 5, level: 1, sensitivity: .normale) == 1)
    }

    @Test func sensitivityMovesTheThresholds() {
        let douce = P.instant(freePct: 40, level: 1, sensitivity: .douce)
        let normale = P.instant(freePct: 40, level: 1, sensitivity: .normale)
        let forte = P.instant(freePct: 40, level: 1, sensitivity: .forte)
        #expect(douce == 0)
        #expect(douce < normale && normale < forte)
    }

    @Test func macOSAlertsSetAFloor() {
        #expect(P.instant(freePct: 60, level: 2, sensitivity: .normale) == 0.5, "alerte : 0,5 au moins")
        #expect(abs(P.instant(freePct: 22, level: 2, sensitivity: .normale) - 0.8) < 1e-9, "au-dessus de 0,5, la mémoire libre décide")
        #expect(P.instant(freePct: 60, level: 4, sensitivity: .douce) == 1, "alerte critique : pleine")
        #expect(P.instant(freePct: nil, level: 1, sensitivity: .normale) == 0, "sans relevé : calme")
    }

    @Test func atRestTheSettingsApplyAsIs() {
        let e = P.effect(pressure: 0, calmHours: 2, floorMinutes: 30, keepRecent: 10, keepFloor: 3, intervalMinutes: 10)
        #expect(e == .init(thresholdHours: 2, budgetFactor: 1, keepRecent: 10, intervalMinutes: 10))
    }

    @Test func underFullPressureEverythingReachesItsFloor() {
        let e = P.effect(pressure: 1, calmHours: 2, floorMinutes: 30, keepRecent: 10, keepFloor: 3, intervalMinutes: 10)
        #expect(abs(e.thresholdHours - 0.5) < 1e-9)
        #expect(abs(e.budgetFactor - 0.4) < 1e-9)
        #expect(e.keepRecent == 3)
        #expect(e.intervalMinutes == 2)
    }

    @Test func theDelayShrinksGeometrically() {
        // 2 h → 30 min : à mi-pression, 1 h (moyenne géométrique), pas 1 h 15 (moyenne arithmétique).
        let e = P.effect(pressure: 0.5, calmHours: 2, floorMinutes: 30, keepRecent: 10, keepFloor: 3, intervalMinutes: 10)
        #expect(abs(e.thresholdHours - 1) < 1e-9)
        #expect(e.keepRecent == 6, "10 − 3,5 arrondi")
        #expect(e.intervalMinutes == 6)
        // Délais fixes de 24 h : à mi-pression, environ 3 h 30, proche des 4 h de l'ancienne règle.
        let h = P.effect(pressure: 0.5, calmHours: 24, floorMinutes: 30, keepRecent: 5, keepFloor: 3, intervalMinutes: 10)
        #expect(abs(h.thresholdHours - 24 * (0.5 / 24).squareRoot()) < 1e-9)
    }

    @Test func floorsNeverRaiseTheCalmValues() {
        // Plancher au-dessus du réglage de calme : le réglage l'emporte ; N déjà sous le plancher : inchangé.
        let e = P.effect(pressure: 1, calmHours: 1, floorMinutes: 120, keepRecent: 2, keepFloor: 3, intervalMinutes: 10)
        #expect(e.thresholdHours == 1)
        #expect(e.keepRecent == 2)
        #expect(P.effect(pressure: 1, calmHours: 2, floorMinutes: 0, keepRecent: 0, keepFloor: 0, intervalMinutes: 10).thresholdHours == 0.25,
                "jamais sous 15 min")
    }

    @Test func gaugeAveragesTheLastFiveMinutes() {
        let g = P.Gauge()
        var next: (Int?, Int) = (60, 1)
        g.reader = { next }
        let t0: Int64 = 10_000_000
        for i in 0..<4 { g.sample(now: t0 + Int64(i) * 60_000) }          // 4 relevés calmes
        next = (15, 1); g.sample(now: t0 + 4 * 60_000)                      // un pic
        let r = g.reading(.normale, now: t0 + 4 * 60_000)
        #expect(abs(r.pressure - 0.2) < 1e-9, "un pic sur cinq relevés : 0,2, pas 1")
        #expect(r.latest.freePct == 15)
        // Six minutes plus tard, les relevés calmes sont sortis de la fenêtre.
        g.sample(now: t0 + 10 * 60_000)
        #expect(g.reading(.normale, now: t0 + 10 * 60_000).pressure == 1)
    }

    @Test func aCriticalAlertCountsAtOnce() {
        let g = P.Gauge()
        var next: (Int?, Int) = (60, 1)
        g.reader = { next }
        for i in 0..<4 { g.sample(now: Int64(i) * 60_000) }
        next = (60, 4); g.sample(now: 4 * 60_000)
        #expect(g.reading(.douce, now: 4 * 60_000).pressure == 1)
    }

    @Test func anEmptyGaugeTakesAReading() {
        let g = P.Gauge()
        g.reader = { (29, 2) }
        let r = g.reading(.normale)
        #expect(abs(r.pressure - 0.6) < 1e-9)
        #expect(r.latest.level == 2)
    }
}
