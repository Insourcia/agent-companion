import AgtCore
@testable import AgtQuota
import Foundation
import GRDB
import Testing

/// Logique portée d'Agent Burn : projection, rythme, verdict, courbe, tarifs, offre et conseils. Valeurs inventées.
@Suite struct ForecastTests {
    let reset = Date(timeIntervalSince1970: 1_800_000_000)

    /// Une semaine ouverte depuis `elapsed` (de 0 à 1), avec `used` pour cent consommés.
    func week(used: Double, elapsed: Double, window: String = "seven_day") -> QuotaForecast {
        let d = QuotaForecast.duration(of: window)
        return QuotaForecast(window: window, used: used, observedAt: reset.addingTimeInterval(-d * (1 - elapsed)), reset: reset)
    }

    @Test func projectionAndPaceFollowAgentBurn() {
        let f = week(used: 30, elapsed: 0.5)
        #expect(f.remaining == 70)
        #expect(f.projectedUse == 60)
        #expect(f.projectedRemaining == 40)
        #expect(f.projectedEnd == f.reset)
        #expect(abs(f.paceDelta - 20) < 1e-9, "70 % restants contre 50 % à rythme régulier")
        #expect(!f.runsOut)

        let hot = week(used: 80, elapsed: 0.5)
        #expect(hot.projectedUse == 160)
        #expect(hot.runsOut)
        #expect(abs(hot.projectedEnd.timeIntervalSince(hot.start) - hot.duration * 100 / 160) < 1e-6)
        #expect(hot.behindPace)
    }

    @Test func verdictPutsTheSessionFirstAndSaysHowToLast() {
        let now = reset.addingTimeInterval(-3_600)
        let session = QuotaForecast(window: "five_hour", used: 90, observedAt: now, reset: reset)
        let v = QuotaVerdicts.verdict(session: session, weekly: week(used: 10, elapsed: 0.5), now: now)
        #expect(v?.atRisk == true)
        #expect(v?.headline.hasPrefix("La session s'épuise vers") == true)
        #expect(v?.detail.hasPrefix("Ralentis à 10 %/h") == true, "10 % restants pour 1 h")

        let calm = QuotaVerdicts.verdict(session: nil, weekly: week(used: 10, elapsed: 0.5), now: now)
        #expect(calm == QuotaVerdict(atRisk: false, headline: "Dans les temps.", detail: "À ce rythme, la limite tient jusqu'à sa réinitialisation."))

        let empty = QuotaVerdicts.verdict(session: nil, weekly: week(used: 100, elapsed: 0.9), now: now)
        #expect(empty?.headline == "Limite hebdomadaire atteinte.")
        #expect(QuotaVerdicts.verdict(session: nil, weekly: nil, now: now) == nil)
    }

    @Test func curveKeepsTheCurrentCycleAnchoredAtTheWindowStart() {
        let f = week(used: 40, elapsed: 0.5)
        let ms = { (d: Date) in Int64(d.timeIntervalSince1970 * 1000) }
        let r = ms(f.reset)
        let readings = [
            QuotaReading(readAt: ms(f.start.addingTimeInterval(-86_400)), utilization: 95, resetsAt: r - 7 * 86_400_000),  // cycle précédent
            QuotaReading(readAt: ms(f.start.addingTimeInterval(86_400)), utilization: 10, resetsAt: r + 400),             // bruit de l'endpoint sur la réinitialisation
            QuotaReading(readAt: ms(f.start.addingTimeInterval(2 * 86_400)), utilization: 20, resetsAt: r),
            QuotaReading(readAt: ms(f.observedAt), utilization: 40, resetsAt: r),
        ]
        let s = QuotaCurve.samples(readings, forecast: f)
        #expect(s.map(\.remaining) == [100, 90, 80, 60])
        #expect(s.first?.date == f.start)

        // Une remontée (réinitialisation ou correction) efface ce qui précède.
        let up = QuotaCurve.cycle([QuotaSample(date: f.start, remaining: 50), QuotaSample(date: f.observedAt, remaining: 90)])
        #expect(up.map(\.remaining) == [90])

    }

    @Test func theCurveFollowsChangesAndStaysFlatDuringAPause() {
        let t0 = Date(timeIntervalSince1970: 1_795_000_000)
        func at(_ minutes: Double, _ v: Double) -> QuotaSample { QuotaSample(date: t0.addingTimeInterval(minutes * 60), remaining: v) }
        // En pleine activité : un point par changement, les relevés identiques disparaissent.
        #expect(QuotaCurve.smoothed([at(0, 100), at(5, 100), at(10, 99), at(15, 99), at(20, 98)]) == [at(0, 100), at(10, 99), at(20, 98)])
        // Après une nuit sans consommation : la courbe reste plate jusqu'au dernier relevé avant la reprise.
        #expect(QuotaCurve.smoothed([at(0, 80), at(60, 80), at(480, 80), at(485, 79)]) == [at(0, 80), at(480, 80), at(485, 79)])
        // Le dernier relevé reste, même inchangé : la courbe va jusqu'à maintenant.
        #expect(QuotaCurve.smoothed([at(0, 70), at(10, 69), at(40, 69)]) == [at(0, 70), at(10, 69), at(40, 69)])
    }

    @Test func deltaSegmentsSplitExactlyWhereTheRecordCrossesThePace() {
        let f = week(used: 60, elapsed: 0.5)
        let samples = [QuotaSample(date: f.start, remaining: 100),
                       QuotaSample(date: f.start.addingTimeInterval(f.duration * 0.25), remaining: 85),
                       QuotaSample(date: f.observedAt, remaining: 40)]
        let seg = QuotaCurve.deltaSegments(samples, forecast: f)
        #expect(seg.map(\.ahead) == [true, false])
        let cross = seg[0].points.last!
        #expect(abs(cross.recorded - cross.ideal) < 1e-9)
        #expect(cross.date > samples[1].date && cross.date < samples[2].date)
    }

    @Test func textsAreFrench() {
        #expect(QuotaText.percent(96.5) == "96,5 %")
        #expect(QuotaText.percent(90) == "90 %")
        #expect(QuotaText.duration(2 * 3_600 + 22 * 60) == "2 h 22")
        #expect(QuotaText.duration(45 * 60) == "45 min")
        #expect(QuotaText.duration(28 * 3_600) == "1 j 4 h")
        #expect(QuotaText.pace(10) == "+10 pts d'avance")
        #expect(QuotaText.pace(-18.25) == "−18,2 pts de retard" || QuotaText.pace(-18.25) == "−18,3 pts de retard")
        #expect(QuotaText.pace(0.01) == "Au rythme")
    }

    @Test func pricingSplitsCacheWritesByLifetime() throws {
        let opus = try #require(ApiPricing.price("claude-opus-5-5"))
        #expect(opus.input == 4 && opus.output == 20 && opus.cacheRead == 0.20 && opus.cacheWrite5m == 5 && opus.cacheWrite1h == 8)
        // 1 M de chaque : 4 + 20 + 5 + 8 + 0,20 dollars.
        let c = ApiPricing.cost(opus, input: 1_000_000, output: 1_000_000, cacheWrite5m: 1_000_000, cacheWrite1h: 1_000_000, cacheRead: 1_000_000)
        #expect(abs(c - 37.2) < 1e-9)
        #expect(ApiPricing.price("claude-haiku-5-5", promptTokens: 200_000)?.input == 0.50)
        #expect(ApiPricing.price("claude-haiku-5-5", promptTokens: 1_000)?.input == 0.10)
        #expect(ApiPricing.price("claude-sonnet-5")?.cacheRead == 0.20 && ApiPricing.price("claude-sonnet-5-5")?.cacheRead == 0.10)
        #expect(ApiPricing.price("modele-inconnu") == nil)
        #expect(ApiPricing.family("claude-fable-5-2") == "fable")
    }

    @Test func planFollowsTheAccountTierAndTheNewNames() throws {
        #expect(ClaudePlan.fromTier("default_claude_max_20x") == ClaudePlan(name: "Ultra", pricePerMonth: 200))
        #expect(ClaudePlan.fromTier("default_claude_max_5x") == ClaudePlan(name: "Max", pricePerMonth: 100))
        #expect(ClaudePlan.fromTier("claude_pro") == ClaudePlan(name: "Pro", pricePerMonth: 20))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-plan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Un compte Pro : le palier `default_claude_ai` ne nomme pas d'offre, le type d'organisation si.
        try #"{"oauthAccount":{"organizationRateLimitTier":"default_claude_ai","organizationType":"claude_pro"}}"#
            .write(to: dir.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
        #expect(ClaudePlan.detect(configDir: dir.path)?.name == "Pro")
        #expect(ClaudePlan.accountFile(configDir: NSHomeDirectory() + "/.claude") == NSHomeDirectory() + "/.claude.json")
    }

    func mix(opus: Double, sonnet: Double, efforts: [UsageMix.EffortLine] = []) -> UsageMix {
        func line(_ m: String, _ cost: Double, _ sonnetEq: Double) -> UsageMix.ModelLine {
            .init(model: m, family: ApiPricing.family(m), cost: cost, sonnetEquivalentCost: sonnetEq, input: 0, output: 0, cacheWrite: 0, cacheRead: 0, turns: 10)
        }
        return UsageMix(days: 7, models: [line("claude-opus-5-5", opus, opus / 2), line("claude-sonnet-5-5", sonnet, sonnet)], daily: [], unpriced: 0,
                        efforts: efforts)
    }

    /// Repris des essais d'Agent Burn Custom (6c85e2e) : au-dessus du rythme, une réflexion en effort élevé qui pèse
    /// lourd fait conseiller medium par défaut, avec l'effet estimé sur la projection.
    @Test func adviceLowersTheEffortWhenHighEffortThinkingDrivesTheProjection() {
        let w = week(used: 80, elapsed: 0.5)
        let efforts: [UsageMix.EffortLine] = [.init(effort: "low", cost: 40, thinkingCost: 1, turns: 50),
                                             .init(effort: "max", cost: 60, thinkingCost: 40, turns: 5)]
        // 5 % d'Opus : sous le seuil du conseil Sonnet, seul l'effort joue.
        let a = QuotaAdvisor.advice(weekly: w, session: nil, scoped: [], mix: mix(opus: 5, sonnet: 95, efforts: efforts), now: w.observedAt)
        #expect(a.map(\.kind) == [.lowerEffort])
        // 160 % projetés ; la moitié des 40 % de réflexion économisée : 160 × (1 − 0,5 × 0,4) = 128 %.
        #expect(a.first?.detail.contains("en effort max a fait 40 %") == true)
        #expect(a.first?.detail.contains("de 160 % à environ 128 %") == true)

        // Peu de réflexion en effort élevé : rien à baisser, et le conseil économe le dit.
        let light: [UsageMix.EffortLine] = [.init(effort: "medium", cost: 90, thinkingCost: 5, turns: 80),
                                            .init(effort: "high", cost: 10, thinkingCost: 4, turns: 3)]
        let lean = QuotaAdvisor.advice(weekly: w, session: nil, scoped: [], mix: mix(opus: 1, sonnet: 99, efforts: light), now: w.observedAt)
        #expect(lean.map(\.kind) == [.lean])
        #expect(lean.first?.headline == "Modèles et effort sont déjà économes.")
        let unknown = QuotaAdvisor.advice(weekly: w, session: nil, scoped: [], mix: mix(opus: 1, sonnet: 99), now: w.observedAt)
        #expect(unknown.first?.headline == "Les modèles sont déjà économes.", "sans effort noté, rien n'est dit de l'effort")
    }

    @Test func headroomAlsoCountsWorkDoneAtLowEffort() {
        let w = week(used: 20, elapsed: 0.5)
        // Beaucoup d'Opus, mais en effort low ou medium : la marge reste à prendre.
        let low: [UsageMix.EffortLine] = [.init(effort: "medium", cost: 85, thinkingCost: 3, turns: 60),
                                          .init(effort: "high", cost: 15, thinkingCost: 6, turns: 4)]
        let a = QuotaAdvisor.advice(weekly: w, session: nil, scoped: [], mix: mix(opus: 50, sonnet: 50, efforts: low), now: w.observedAt)
        #expect(a.map(\.kind).contains(.headroom))
        let heavy = QuotaAdvisor.advice(weekly: w, session: nil, scoped: [], mix: mix(opus: 50, sonnet: 50), now: w.observedAt)
        #expect(!heavy.map(\.kind).contains(.headroom), "beaucoup d'Opus et un effort inconnu : pas d'invitation à charger")
    }

    @Test func ledgerSplitsTheSpendByEffortAndPricesThinkingAsOutput() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-effort-\(UUID().uuidString)")
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir))
        let now = Date()
        let ts = Int64(now.timeIntervalSince1970 * 1000) - 60_000
        try pool.write { db in
            try db.execute(sql: "INSERT INTO profiles(id, config_dir, label) VALUES(1, '/tmp/p1', 'p1')")
            try db.execute(sql: "INSERT INTO sessions(id) VALUES('s')")
            try db.execute(sql: "INSERT INTO session_copies(id, session_id, profile_id, transcript_path, is_subagent) VALUES(1, 's', 1, '/tmp/s.jsonl', 0)")
            // Opus 5.5 : 20 $ le million en sortie. 1 M de sortie dont 0,5 M de réflexion en xhigh, 1 M sans réflexion
            // en medium, 1 M d'un Claude Code qui ne notait pas l'effort.
            try db.execute(sql: """
                INSERT INTO messages(uuid, session_id, type, ts, model, tokens_in, tokens_out, copy_id, cache_write, cache_write_1h, cache_read, effort, thinking_tokens)
                VALUES('a', 's', 'assistant', ?, 'claude-opus-5-5', 0, 1000000, 1, 0, 0, 0, 'xhigh', 500000),
                      ('b', 's', 'assistant', ?, 'claude-opus-5-5', 0, 1000000, 1, 0, 0, 0, 'medium', NULL),
                      ('c', 's', 'assistant', ?, 'claude-opus-5-5', 0, 1000000, 1, 0, 0, 0, NULL, NULL)
                """, arguments: [ts, ts, ts])
        }
        let m = try pool.read { try UsageLedger.load($0, profileID: 1, days: 30, now: now) }.mix(days: 7, now: now)
        #expect(abs(m.totalCost - 60) < 1e-6, "l'effort ne change rien au total")
        #expect(m.efforts.map(\.effort) == ["medium", "xhigh"], "du plus bas au plus haut, sans la réponse sans effort")
        let xhigh = try #require(m.efforts.first { $0.effort == "xhigh" })
        #expect(abs(xhigh.cost - 20) < 1e-6 && abs(xhigh.thinkingCost - 10) < 1e-6 && xhigh.turns == 1)
        #expect(m.highEfforts.map(\.effort) == ["xhigh"] && abs(m.lowEffortCost - 20) < 1e-6)
    }

    @Test func adviceSuggestsSonnetWhenOpusDrivesTheProjectionPastTheLimit() {
        let w = week(used: 80, elapsed: 0.5)
        let a = QuotaAdvisor.advice(weekly: w, session: nil, scoped: [], mix: mix(opus: 90, sonnet: 10), now: w.observedAt)
        #expect(a.first?.kind == .switchToSonnet)
        // 160 % projetés ; la moitié des tours Opus sur Sonnet retire 0,5 × 45 / 100 de la pression.
        #expect(a.first?.detail.contains("de 160 % à environ 124 %") == true)

        let lean = QuotaAdvisor.advice(weekly: w, session: nil, scoped: [], mix: mix(opus: 1, sonnet: 99), now: w.observedAt)
        #expect(lean.map(\.kind) == [.lean])
    }

    @Test func adviceWarnsBeforeAModelScopedCapAndShowsHeadroom() {
        let w = week(used: 20, elapsed: 0.5)
        let fable = week(used: 70, elapsed: 0.5, window: "seven_day:Fable")
        let a = QuotaAdvisor.advice(weekly: w, session: nil, scoped: [fable], mix: mix(opus: 1, sonnet: 99), now: w.observedAt)
        #expect(a.map(\.kind).contains(.leaveScopedModel))
        #expect(a.first { $0.kind == .leaveScopedModel }?.headline == "Quitte Fable avant son plafond.")
        #expect(a.map(\.kind).contains(.headroom), "40 % projetés, plus de deux jours avant la réinitialisation, peu d'Opus")
    }

    @Test func ledgerPricesSplitRowsAndCountsTheRest() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-ledger-\(UUID().uuidString)")
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir))
        let now = Date()
        let ts = Int64(now.timeIntervalSince1970 * 1000) - 60_000
        try pool.write { db in
            try db.execute(sql: "INSERT INTO profiles(id, config_dir, label) VALUES(1, '/tmp/p1', 'p1')")
            try db.execute(sql: "INSERT INTO sessions(id) VALUES('s')")
            try db.execute(sql: "INSERT INTO session_copies(id, session_id, profile_id, transcript_path, is_subagent) VALUES(1, 's', 1, '/tmp/s.jsonl', 0)")
            // 1 M d'entrée simple, 1 M écrit pour 1 h, 1 M lu, 1 M en sortie sur Opus 5.5 : 4 + 8 + 0,20 + 20 = 32,20 $.
            try db.execute(sql: """
                INSERT INTO messages(uuid, session_id, type, ts, model, tokens_in, tokens_out, copy_id, cache_write, cache_write_1h, cache_read)
                VALUES('a', 's', 'assistant', ?, 'claude-opus-5-5', 3000000, 1000000, 1, 1000000, 1000000, 1000000),
                      ('b', 's', 'assistant', ?, 'claude-opus-5-5', 500, 10, 1, NULL, NULL, NULL),
                      ('c', 's', 'assistant', ?, 'modele-inconnu', 100, 10, 1, 0, 0, 0)
                """, arguments: [ts, ts, ts])
        }
        let ledger = try pool.read { try UsageLedger.load($0, profileID: 1, days: 30, now: now) }
        let m = ledger.mix(days: 30, now: now)
        #expect(m.models.map(\.model) == ["claude-opus-5-5"])
        #expect(abs(m.totalCost - 32.2) < 1e-6)
        #expect(m.unpriced == 2, "une réponse sans ventilation, une sans tarif")
        #expect(m.input == 1_000_000 && m.cacheWrite == 1_000_000 && m.cacheRead == 1_000_000 && m.output == 1_000_000)
        #expect(m.daily.count == 30 && abs((m.daily.last?.cost ?? 0) - 32.2) < 1e-6)
    }
}

@Suite struct UsageEndpointTests {
    @Test func theReplacementAddressMustBeHttpsOrThisMachine() {
        #expect(UsageEndpoint.allowed("https://exemple.org/usage") == "https://exemple.org/usage")
        #expect(UsageEndpoint.allowed("http://127.0.0.1:8080/usage") == "http://127.0.0.1:8080/usage")
        #expect(UsageEndpoint.allowed("http://exemple.org/usage") == nil)
        #expect(UsageEndpoint.allowed("file:///tmp/x") == nil)
        #expect(UsageEndpoint.allowed(nil) == nil)
    }
}
