import AgtCore
@testable import AgtQuota
import Foundation
import GRDB
import Testing

/// Fusion des sources et alertes. Valeurs inventées.
@Suite struct FusionTests {
    let now: Int64 = 1_800_000_000_000
    func w(_ name: String, _ u: Double, _ reset: Int64? = nil) -> QuotaWindow { QuotaWindow(window: name, utilization: u, resetsAt: reset) }

    @Test func aStatuslineEventKeepsTheWindowsItDoesNotCarry() throws {
        let future = now + 3_600_000
        let obs: [QuotaFusion.Observation] = [
            .init(w("five_hour", 40, future), source: "endpoint", readAt: now - 30 * 60_000),
            .init(w("seven_day", 20, future * 2), source: "endpoint", readAt: now - 30 * 60_000),
            .init(w("seven_day:Fable", 5, future * 2), source: "endpoint", readAt: now - 30 * 60_000),
            // La statusline ne porte que la fenêtre de 5 h.
            .init(w("five_hour", 55, future), source: "statusline", readAt: now - 60_000),
        ]
        let m = try #require(QuotaFusion.merge(obs, now: now))
        #expect(m.windows.map(\.window) == ["five_hour", "seven_day", "seven_day:Fable"])
        #expect(m.windows[0].utilization == 55, "la statusline plus récente l'emporte sur sa fenêtre")
        #expect(m.windows[1].utilization == 20, "la semaine garde la dernière valeur connue")
        #expect(m.source == "statusline" && m.latest == now - 60_000)
        #expect(m.readAt["seven_day"] == now - 30 * 60_000)
    }

    @Test func aFullSnapshotReplacesEverything() throws {
        let future = now + 3_600_000
        let obs: [QuotaFusion.Observation] = [
            .init(w("five_hour", 90, future), source: "statusline", readAt: now - 3_600_000),
            .init(w("seven_day:Opus", 50, future), source: "statusline", readAt: now - 3_600_000),
            .init(w("five_hour", 10, future), source: "endpoint", readAt: now - 20 * 60_000),
            .init(w("seven_day", 30, future), source: "endpoint", readAt: now - 20 * 60_000),
        ]
        let m = try #require(QuotaFusion.merge(obs, now: now))
        #expect(m.windows.map(\.window) == ["five_hour", "seven_day"], "une fenêtre absente de l'instantané disparaît")
        #expect(m.windows[0].utilization == 10)
    }

    @Test func aFreshEndpointIsNotOverriddenByAReplayedStatusline() throws {
        let future = now + 3_600_000
        let obs: [QuotaFusion.Observation] = [
            .init(w("five_hour", 30, future), source: "endpoint", readAt: now - 5 * 60_000),
            .init(w("five_hour", 95, future), source: "statusline", readAt: now - 60_000),
            .init(w("seven_day:Opus", 50, future), source: "statusline", readAt: now - 60_000),
        ]
        let m = try #require(QuotaFusion.merge(obs, now: now))
        #expect(m.windows.map(\.window) == ["five_hour"] && m.windows[0].utilization == 30 && m.source == "endpoint")
    }

    @Test func aKeptValueExpiresWithItsCycle() throws {
        let obs: [QuotaFusion.Observation] = [
            .init(w("seven_day", 100, now - 60_000), source: "statusline", readAt: now - 2 * 3_600_000),
            .init(w("five_hour", 12, now + 3_600_000), source: "statusline", readAt: now - 60_000),
        ]
        let m = try #require(QuotaFusion.merge(obs, now: now))
        #expect(m.windows.map(\.window) == ["five_hour"], "un 100 % gardé d'un cycle fini ne compte plus")
        #expect(QuotaFusion.merge([], now: now) == nil)
    }

    @Test func currentFusesTheStoredReadings() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-fusion-\(UUID().uuidString)")
        let db = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir))
        let t = nowMs()
        let rows: [(String, Double, String, Int64)] = [
            ("five_hour", 40, "endpoint", t - 40 * 60_000), ("seven_day", 20, "endpoint", t - 40 * 60_000),
            ("five_hour", 50, "statusline", t - 10 * 60_000), ("five_hour", 60, "statusline", t - 60_000),
        ]
        let reset: Int64 = t + 3_600_000
        try db.write { db in
            try db.execute(sql: "INSERT INTO profiles(id, config_dir, label) VALUES(1, '/tmp/p1', 'p1')")
            for r in rows {
                let args: StatementArguments = [r.0, r.1, reset, r.2, r.3]
                try db.execute(sql: """
                    INSERT INTO quota_readings(profile_id, "window", utilization, resets_at, source, read_at) VALUES(1, ?, ?, ?, ?, ?)
                    """, arguments: args)
            }
        }
        let cur = try #require(try db.read { try QuotaQueries.current($0) }.first)
        #expect(cur.windows.map(\.utilization) == [60, 20])
        #expect(cur.source == "statusline" && cur.windowReadAt["seven_day"] == t - 40 * 60_000)
    }

    @Test func theCycleKeyIgnoresResetJitterAroundTheHour() {
        // Relevés réels du 24/11 : la même semaine annoncée à …:59:59.524 puis à …:00:00.253.
        let hour: Int64 = 498_836 * 3_600_000
        #expect(QuotaCycle.id(hour - 476) == QuotaCycle.id(hour + 253))
        let a = QuotaAlert(profileID: 3, window: "seven_day", threshold: 80, utilization: 81, resetsAt: hour - 476)
        let b = QuotaAlert(profileID: 3, window: "seven_day", threshold: 80, utilization: 82, resetsAt: hour + 253)
        #expect(a.key == b.key)
        // Une alerte envoyée sous l'ancien repère ne repart pas.
        let crossed = QuotaAlerts.crossed(profile: 3, windows: [w("seven_day", 82, hour + 253)], thresholds: [80, 95], sent: ["3|seven_day|498836|80"])
        #expect(crossed.isEmpty)
    }

    @Test func eachThresholdAlertsOncePerCycleWhicheverSourceCarriesIt() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-alert-\(UUID().uuidString)")
        let db = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir))
        try db.write { try $0.execute(sql: "INSERT INTO profiles(id, config_dir, label) VALUES(1, '/tmp/p1', 'p1')") }
        let svc = QuotaService(db: db)
        svc.profiles = { [.init(id: 1, configDir: "/tmp/p1", label: "p1")] }
        nonisolated(unsafe) var alerts: [QuotaAlert] = []
        svc.onAlert = { alerts.append($0) }
        let reset: Int64 = 498_836 * 3_600_000
        svc.store(1, [w("five_hour", 91, reset - 400)], source: "endpoint", at: nowMs())
        svc.store(1, [w("five_hour", 92, reset + 200)], source: "statusline", at: nowMs())
        svc.store(1, [w("five_hour", 96, reset + 200)], source: "statusline", at: nowMs())
        #expect(alerts.map(\.threshold) == [80, 95])
    }
}

/// Notification « compte de nouveau disponible ». Valeurs inventées.
@Suite struct RecoveryTests {
    let now: Int64 = 1_800_000_000_000
    func cur(_ id: Int64, _ ws: [QuotaWindow], readAt: Int64) -> QuotaQueries.Current {
        QuotaQueries.Current(profileID: id, windows: ws, source: "endpoint", readAt: readAt)
    }

    @Test func notifiesOnceWhenAnExhaustedWindowResets() {
        let reset = now - 2 * 60_000
        let cycles = [QuotaRecovery.Cycle(profileID: 2, window: "five_hour", resetsAt: reset)]
        let stale = [cur(2, [QuotaWindow(window: "five_hour", utilization: 100, resetsAt: reset)], readAt: reset - 600_000)]
        let e = QuotaRecovery.due(cycles: cycles, current: stale, accounts: [:], sent: [], now: now)
        #expect(e.count == 1 && e[0].profileID == 2 && e[0].window == "five_hour")
        // Relevés restés vieux : le repère envoyé empêche toute répétition.
        #expect(QuotaRecovery.due(cycles: cycles, current: stale, accounts: [:], sent: Set(e[0].keys), now: now + 60_000).isEmpty)
    }

    @Test func nothingBeforeTheResetNorLongAfter() {
        let c = [QuotaRecovery.Cycle(profileID: 1, window: "seven_day", resetsAt: now + 60_000)]
        #expect(QuotaRecovery.due(cycles: c, current: [], accounts: [:], sent: [], now: now).isEmpty)
        #expect(QuotaRecovery.nextReset(cycles: c, now: now) == now + 60_000)
        // Démarrage du démon bien après la réinitialisation : pas de rafale.
        let old = [QuotaRecovery.Cycle(profileID: 1, window: "seven_day", resetsAt: now - 2 * 3_600_000)]
        #expect(QuotaRecovery.due(cycles: old, current: [], accounts: [:], sent: [], now: now).isEmpty)
        #expect(QuotaRecovery.nextReset(cycles: old, now: now) == nil)
    }

    @Test func theAccountStaysUnavailableWhileTheWeekIsExhausted() {
        let c = [QuotaRecovery.Cycle(profileID: 1, window: "five_hour", resetsAt: now - 60_000)]
        let week = [cur(1, [QuotaWindow(window: "seven_day", utilization: 100, resetsAt: now + 86_400_000)], readAt: now - 60_000)]
        #expect(QuotaRecovery.due(cycles: c, current: week, accounts: [:], sent: [], now: now).isEmpty)
        // Une limite propre à un modèle ne bloque pas le compte.
        let scoped = [cur(1, [QuotaWindow(window: "seven_day:Opus", utilization: 100, resetsAt: now + 86_400_000)], readAt: now - 60_000)]
        #expect(QuotaRecovery.due(cycles: c, current: scoped, accounts: [:], sent: [], now: now).count == 1)
    }

    @Test func twoProfilesOfOneAccountGiveOneNotification() {
        let c = [QuotaRecovery.Cycle(profileID: 1, window: "five_hour", resetsAt: now - 60_000),
                 QuotaRecovery.Cycle(profileID: 2, window: "five_hour", resetsAt: now - 59_000),
                 QuotaRecovery.Cycle(profileID: 2, window: "seven_day", resetsAt: now - 30_000)]
        let e = QuotaRecovery.due(cycles: c, current: [], accounts: [1: "A", 2: "A"], sent: [], now: now)
        #expect(e.count == 1 && e[0].profileID == 1)
        #expect(Set(e[0].keys).count == 2, "les deux fenêtres du compte sont marquées")
    }

    @Test func theServiceFindsTheCycleEvenAfterAFreshReadingShowsItReset() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-rec-\(UUID().uuidString)")
        let db = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir))
        let t = nowMs()
        var reset = t - 3 * 60_000
        // Loin de la demi-heure, où l'arrondi du cycle bascule : le test ne dépend pas de l'heure où il tourne.
        if abs(reset % 3_600_000 - 1_800_000) < 1_000 { reset -= 5_000 }
        let values: [Int64] = [reset - 300, reset - 600_000, reset + 200, reset - 300_000, t + 5 * 3_600_000, t - 60_000]
        try db.write { db in
            try db.execute(sql: "INSERT INTO profiles(id, config_dir, label) VALUES(1, '/tmp/p1', 'p1')")
            try db.execute(sql: """
                INSERT INTO quota_readings(profile_id, "window", utilization, resets_at, source, read_at)
                VALUES(1, 'five_hour', 100, ?, 'endpoint', ?), (1, 'five_hour', 100, ?, 'endpoint', ?), (1, 'five_hour', 2, ?, 'endpoint', ?)
                """, arguments: StatementArguments(values))
        }
        let svc = QuotaService(db: db)
        svc.profiles = { [.init(id: 1, configDir: "/tmp/p1", label: "p1")] }
        svc.directEnabled = { false }
        nonisolated(unsafe) var events: [QuotaRecovery.Event] = []
        svc.onRecovery = { events.append($0) }
        svc.refresh(force: true)
        svc.refresh(force: true)
        #expect(events.count == 1, "deux relevés du même cycle, une seule notification, même après un redémarrage")
        try db.write { try $0.execute(sql: "INSERT INTO settings(key, value) VALUES('quota.recovery.enabled', 'false')") }
        try db.write { try $0.execute(sql: "DELETE FROM settings WHERE key='quota.recovery.sent'") }
        svc.refresh(force: true)
        #expect(events.count == 1, "réglage coupé : rien")
    }
}
