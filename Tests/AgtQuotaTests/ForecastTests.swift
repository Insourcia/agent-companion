import AgtCore
@testable import AgtQuota
import Foundation
import GRDB
import Testing

/// Logic ported from Agent Burn: projection, pace, verdict, curve, pricing, plan and advice. Made-up values.
@Suite struct ForecastTests {
    let reset = Date(timeIntervalSince1970: 1_800_000_000)

    /// A week open since `elapsed` (from 0 to 1), with `used` percent consumed.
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
        #expect(v?.headline.hasPrefix("The session runs out around") == true)
        #expect(v?.detail.hasPrefix("Slow down to 10%/h") == true, "10 % restants pour 1 h")

        let quiet = week(used: 10, elapsed: 0.5)
        let calm = QuotaVerdicts.verdict(session: nil, weekly: quiet, now: quiet.observedAt)
        #expect(calm == QuotaVerdict(level: .ok, headline: "On track.", detail: "At this pace, the limit lasts until it resets."))

        let empty = QuotaVerdicts.verdict(session: nil, weekly: week(used: 100, elapsed: 0.9), now: now)
        #expect(empty?.headline == "Weekly limit reached.")
        #expect(QuotaVerdicts.verdict(session: nil, weekly: nil, now: now) == nil)
    }

    /// A colleague's card said "On track" from a reading 34 h old, with 59.5% left, while 9.8% was left.
    @Test func anOldReadingGetsItsDateAndTheReasonInsteadOfAVerdict() {
        let f = week(used: 40, elapsed: 0.5)
        let verdict = { (f: QuotaForecast, after: TimeInterval, reason: String?) in
            QuotaVerdicts.verdict(session: nil, weekly: f, now: f.observedAt.addingTimeInterval(after), reason: reason)
        }
        #expect(verdict(f, 3_600, "token expired")?.level == .ok, "one hour old: still a verdict, without the reason")
        #expect(verdict(f, 3_600, "token expired")?.detail.contains("oken expired") == false)

        let old = verdict(f, 34 * 3_600, "token expired")
        let read = QuotaText.readDate(f.observedAt, now: f.observedAt.addingTimeInterval(34 * 3_600))
        #expect(old == QuotaVerdict(level: .old, headline: "Old reading.",
                                    detail: "Last read \(read), the quota may have been used since. Token expired."))
        #expect(verdict(f, 34 * 3_600, nil)?.detail == "Last read \(read), the quota may have been used since.")
        #expect(verdict(week(used: 80, elapsed: 0.5), 7_200, nil)?.level == .old, "nor a run-out projected from an old reading")
        #expect(verdict(f, 4 * 86_400, nil)?.detail.hasSuffix("before the reset.") == true)
    }

    @Test func aLimitUsedUpStaysSoOnAnOldReadingUntilItsReset() {
        let f = week(used: 100, elapsed: 0.5)
        let at = { (s: TimeInterval) in QuotaVerdicts.verdict(session: nil, weekly: f, now: f.observedAt.addingTimeInterval(s)) }
        #expect(at(34 * 3_600)?.headline == "Weekly limit reached.")
        #expect(at(4 * 86_400)?.level == .old, "after the reset, the old reading says nothing more")

        // The session was on course to run out: that no longer counts, the week used up does.
        let now = f.observedAt.addingTimeInterval(7_200)
        let session = QuotaForecast(window: "five_hour", used: 80, observedAt: f.observedAt, reset: now.addingTimeInterval(3_600))
        #expect(QuotaVerdicts.verdict(session: session, weekly: f, now: now)?.headline == "Weekly limit reached.")
    }

    @Test func aReadingFromAnotherDayShowsItsDay() {
        let d = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(QuotaText.readDate(d, now: d.addingTimeInterval(60)) == QuotaText.format(d, "HH:mm"))
        #expect(QuotaText.readDate(d, now: d.addingTimeInterval(2 * 86_400)) == QuotaText.format(d, "EEE d HH:mm"))
    }

    @Test func curveKeepsTheCurrentCycleAnchoredAtTheWindowStart() {
        let f = week(used: 40, elapsed: 0.5)
        let ms = { (d: Date) in Int64(d.timeIntervalSince1970 * 1000) }
        let r = ms(f.reset)
        let readings = [
            QuotaReading(readAt: ms(f.start.addingTimeInterval(-86_400)), utilization: 95, resetsAt: r - 7 * 86_400_000),  // previous cycle
            QuotaReading(readAt: ms(f.start.addingTimeInterval(86_400)), utilization: 10, resetsAt: r + 400),             // endpoint noise on the reset
            QuotaReading(readAt: ms(f.start.addingTimeInterval(2 * 86_400)), utilization: 20, resetsAt: r),
            QuotaReading(readAt: ms(f.observedAt), utilization: 40, resetsAt: r),
        ]
        let s = QuotaCurve.samples(readings, forecast: f)
        #expect(s.map(\.remaining) == [100, 90, 80, 60])
        #expect(s.first?.date == f.start)

        // A rise (reset or correction) clears what came before.
        let up = QuotaCurve.cycle([QuotaSample(date: f.start, remaining: 50), QuotaSample(date: f.observedAt, remaining: 90)])
        #expect(up.map(\.remaining) == [90])

    }

    @Test func theCurveFollowsChangesAndStaysFlatDuringAPause() {
        let t0 = Date(timeIntervalSince1970: 1_795_000_000)
        func at(_ minutes: Double, _ v: Double) -> QuotaSample { QuotaSample(date: t0.addingTimeInterval(minutes * 60), remaining: v) }
        // During heavy activity: one point per change, identical readings disappear.
        #expect(QuotaCurve.smoothed([at(0, 100), at(5, 100), at(10, 99), at(15, 99), at(20, 98)]) == [at(0, 100), at(10, 99), at(20, 98)])
        // After a night without usage: the curve stays flat until the last reading before usage resumes.
        #expect(QuotaCurve.smoothed([at(0, 80), at(60, 80), at(480, 80), at(485, 79)]) == [at(0, 80), at(480, 80), at(485, 79)])
        // The last reading stays, even unchanged: the curve runs up to now.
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

    @Test func textsAreEnglishWithoutTable() {
        #expect(QuotaText.percent(96.5) == "96.5%")
        #expect(QuotaText.percent(90) == "90%")
        #expect(QuotaText.duration(2 * 3_600 + 22 * 60) == "2 h 22")
        #expect(QuotaText.duration(45 * 60) == "45 min")
        #expect(QuotaText.duration(28 * 3_600) == "1 d 4 h")
        #expect(QuotaText.pace(10) == "+10 pts ahead")
        #expect(QuotaText.pace(-18.25) == "−18.2 pts behind" || QuotaText.pace(-18.25) == "−18.3 pts behind")
        #expect(QuotaText.pace(0.01) == "On pace")
    }

    @Test func pricingSplitsCacheWritesByLifetime() throws {
        let opus = try #require(ApiPricing.price("claude-opus-5-5"))
        #expect(opus.input == 4 && opus.output == 20 && opus.cacheRead == 0.20 && opus.cacheWrite5m == 5 && opus.cacheWrite1h == 8)
        // 1 M of each: 4 + 20 + 5 + 8 + 0.20 dollars.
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
        // A Pro account: the `default_claude_ai` tier does not name a plan, the organization type does.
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

    /// Taken from Agent Burn Custom's tests (6c85e2e): above pace, heavy thinking at high effort
    /// makes the default advice medium, with the estimated effect on the projection.
    @Test func adviceLowersTheEffortWhenHighEffortThinkingDrivesTheProjection() {
        let w = week(used: 80, elapsed: 0.5)
        let efforts: [UsageMix.EffortLine] = [.init(effort: "low", cost: 40, thinkingCost: 1, turns: 50),
                                             .init(effort: "max", cost: 60, thinkingCost: 40, turns: 5)]
        // 5 % Opus: below the Sonnet advice threshold, only effort matters.
        let a = QuotaAdvisor.advice(weekly: w, session: nil, scoped: [], mix: mix(opus: 5, sonnet: 95, efforts: efforts), now: w.observedAt)
        #expect(a.map(\.kind) == [.lowerEffort])
        // 160 % projected; half of the 40 % of thinking saved: 160 × (1 − 0.5 × 0.4) = 128 %.
        #expect(a.first?.detail.contains("Thinking at max effort accounted for 40%") == true)
        #expect(a.first?.detail.contains("from 160% down to about 128%") == true)

        // Little thinking at high effort: nothing to lower, and the frugal advice says so.
        let light: [UsageMix.EffortLine] = [.init(effort: "medium", cost: 90, thinkingCost: 5, turns: 80),
                                            .init(effort: "high", cost: 10, thinkingCost: 4, turns: 3)]
        let lean = QuotaAdvisor.advice(weekly: w, session: nil, scoped: [], mix: mix(opus: 1, sonnet: 99, efforts: light), now: w.observedAt)
        #expect(lean.map(\.kind) == [.lean])
        #expect(lean.first?.headline == "Your models and effort are already economical.")
        let unknown = QuotaAdvisor.advice(weekly: w, session: nil, scoped: [], mix: mix(opus: 1, sonnet: 99), now: w.observedAt)
        #expect(unknown.first?.headline == "Your models are already economical.", "sans effort noté, rien n'est dit de l'effort")
    }

    @Test func headroomAlsoCountsWorkDoneAtLowEffort() {
        let w = week(used: 20, elapsed: 0.5)
        // Lots of Opus, but at low or medium effort: the margin is still there to take.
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
            // Opus 5.5: $20 per million output. 1 M of output with 0.5 M of thinking at xhigh, 1 M without thinking
            // at medium, 1 M from a Claude Code that did not record effort.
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
        // 160 % projected; moving half of the Opus turns to Sonnet removes 0.5 × 45 / 100 of the pressure.
        #expect(a.first?.detail.contains("from 160% down to about 124%") == true)

        let lean = QuotaAdvisor.advice(weekly: w, session: nil, scoped: [], mix: mix(opus: 1, sonnet: 99), now: w.observedAt)
        #expect(lean.map(\.kind) == [.lean])
    }

    @Test func adviceWarnsBeforeAModelScopedCapAndShowsHeadroom() {
        let w = week(used: 20, elapsed: 0.5)
        let fable = week(used: 70, elapsed: 0.5, window: "seven_day:Fable")
        let a = QuotaAdvisor.advice(weekly: w, session: nil, scoped: [fable], mix: mix(opus: 1, sonnet: 99), now: w.observedAt)
        #expect(a.map(\.kind).contains(.leaveScopedModel))
        #expect(a.first { $0.kind == .leaveScopedModel }?.headline == "Move off Fable before it hits its cap.")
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
            // 1 M of plain input, 1 M written for 1 h, 1 M read, 1 M of output on Opus 5.5: 4 + 8 + 0.20 + 20 = $32.20.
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

    @Test func aProjectionCloseTo100IsTightAndTheColoursFollow() {
        let now = reset.addingTimeInterval(-2 * 86_400)
        // Projected at 104 %, 48 h before the reset: inside the standard margin of 14.25 points.
        let tight = week(used: 74.3, elapsed: 5.0 / 7.0)
        #expect(tight.uncertainty == 14.25)
        #expect(tight.outlook == .tight)
        #expect(!tight.runsOut)
        let v = QuotaVerdicts.verdict(session: nil, weekly: tight, now: now)
        #expect(v?.level == .tight)
        #expect(v?.headline == "Tight.")
        // The same projection with a measured margin of 3 points runs out.
        var sure = tight
        sure.margin = 3
        #expect(sure.outlook == .runsOut)
        #expect(QuotaVerdicts.verdict(session: nil, weekly: sure, now: now)?.level == .risk)
        // Far below: lasts. The 5 h window keeps its binary verdict.
        #expect(week(used: 40, elapsed: 5.0 / 7.0).outlook == .lasts)
        #expect(QuotaMargin.standard(window: "five_hour", hoursLeft: 2) == 0)
    }

    @Test func recordedProjectionsGiveTheMeasuredMarginOnceThreeWeeksAreOver() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-margin-\(UUID().uuidString)")
        let pool = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir))
        let week: Int64 = 7 * 86_400_000, hour: Int64 = 3_600_000
        let now = Int64(reset.timeIntervalSince1970 * 1000)
        try pool.write { db in
            try db.execute(sql: "INSERT INTO profiles(id, config_dir, label) VALUES(1, '/tmp/p1', 'p1')")
            for k: Int64 in 1...3 {
                let r = now - k * week
                // 48 h before the reset: 70 % used, projected at 110 %. The week ends at 90 %: 10 points too pessimistic.
                try db.execute(sql: "INSERT INTO quota_projections(profile_id, \"window\", made_at, resets_at, used, projected_use) VALUES(1, 'seven_day', ?, ?, 70, 110)",
                               arguments: [r - 48 * hour, r])
                for (h, u) in [(40, 75.0), (20, 85.0), (2, 90.0)] {
                    try db.execute(sql: "INSERT INTO quota_readings(profile_id, \"window\", utilization, resets_at, source, read_at) VALUES(1, 'seven_day', ?, ?, 'endpoint', ?)",
                                   arguments: [u, r + 400, r - Int64(h) * hour])
                }
            }
            // A week still running does not count.
            try db.execute(sql: "INSERT INTO quota_projections(profile_id, \"window\", made_at, resets_at, used, projected_use) VALUES(1, 'seven_day', ?, ?, 50, 90)",
                           arguments: [now - hour, now + 2 * 86_400_000])
        }
        let o = try pool.read { try QuotaQueries.outcomes($0, now: now) }[1]?["seven_day"] ?? []
        #expect(o.count == 3)
        #expect(o.allSatisfy { abs($0.error + 10) < 1e-9 })
        #expect(QuotaMargin.measured(o, hoursLeft: 50) == 15)
        #expect(QuotaMargin.measured(o, hoursLeft: 10) == nil, "no week measured in the last day")
        #expect(QuotaMargin.measured(Array(o.prefix(2)), hoursLeft: 50) == nil, "two weeks are not enough")

        // Recording keeps one projection an hour.
        let f = QuotaForecast(window: "seven_day", used: 40, observedAt: reset, reset: reset.addingTimeInterval(86_400))
        let later = QuotaForecast(window: "seven_day", used: 41, observedAt: reset.addingTimeInterval(600), reset: f.reset)
        try pool.write { db in
            try QuotaQueries.recordProjection(db, profile: 1, forecast: f)
            try QuotaQueries.recordProjection(db, profile: 1, forecast: later)
        }
        let n = try pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM quota_projections WHERE made_at >= ?", arguments: [now]) }
        #expect(n == 1)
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
