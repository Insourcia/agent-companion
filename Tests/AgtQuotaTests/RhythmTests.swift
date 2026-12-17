import AgtCore
@testable import AgtQuota
import Foundation
import GRDB
import Testing

/// Adaptive projection: pace measured hour by hour and early reset. Made-up values, in UTC.
@Suite struct RhythmTests {
    let utc = TimeZone(identifier: "UTC")!
    /// Lundi 2027-01-04 00:00 UTC.
    let day0 = Date(timeIntervalSince1970: 1_799_020_800)

    func ms(_ d: Date) -> Int64 { Int64((d.timeIntervalSince1970 * 1000).rounded()) }
    func at(_ hours: Double) -> Date { day0.addingTimeInterval(hours * 3_600) }

    /// One point per hour from 9:00 to 18:00, nothing at night: two days read every 30 min.
    func workingDays(_ days: Int, from used: Double = 0) -> [QuotaReading] {
        var out: [QuotaReading] = []
        var u = used
        for step in 0...(days * 48) {
            let h = Double(step) / 2
            out.append(QuotaReading(readAt: ms(at(h)), utilization: u, resetsAt: nil))
            let hour = Int(h) % 24
            if (9..<18).contains(hour) { u += 0.5 }
        }
        return out
    }

    @Test func theMeasuredRhythmFollowsTheWorkingHours() throws {
        let r = try #require(QuotaRhythm.measured(workingDays(2), now: at(48), timeZone: utc))
        #expect(abs(r.perHour[10] - 1) < 1e-9)
        #expect(abs(r.perHour[17] - 1) < 1e-9)
        #expect(r.perHour[3] == 0 && r.perHour[18] == 0 && r.perHour[8] == 0)
        // The next day: 3 points from 8:00 to 12:00, and 2 points reached at 11:00.
        #expect(abs(r.use(from: at(56), to: at(60)) - 3) < 1e-9)
        #expect(r.date(reaching: 2, from: at(56), until: at(72)) == at(59))
        #expect(r.date(reaching: 50, from: at(56), until: at(72)) == nil)
        // Less than a day of readings: no pace.
        #expect(QuotaRhythm.measured(Array(workingDays(2).prefix(40)), now: at(20), timeZone: utc) == nil)
    }

    @Test func aResetCountsFromZeroABlockedStretchDoesNotCountAndNoiseCountsOnce() throws {
        var readings: [QuotaReading] = []
        // One point per hour from 70 to 100 (30 h), stuck 3 h at 100, reset, then one point per hour.
        for h in 0...30 { readings.append(QuotaReading(readAt: ms(at(Double(h))), utilization: 70 + Double(h), resetsAt: nil)) }
        for h in 31...33 { readings.append(QuotaReading(readAt: ms(at(Double(h))), utilization: 100, resetsAt: nil)) }
        for h in 34...40 { readings.append(QuotaReading(readAt: ms(at(Double(h))), utilization: Double(h - 34), resetsAt: nil)) }
        // Noise: a half drop in the middle of an hour does not count extra.
        readings.append(QuotaReading(readAt: ms(at(10.5)), utilization: 79.5, resetsAt: nil))
        let r = try #require(QuotaRhythm.measured(readings, now: at(40), timeZone: utc))
        for h in 0..<24 { #expect(abs(r.perHour[h] - 1) < 0.01, "heure \(h) : \(r.perHour[h])") }
    }

    @Test func aRhythmProjectionSaysWhenItRunsOutAndIsDrawnStraight() throws {
        var perHour = Array(repeating: 0.0, count: 24)
        for h in 9..<18 { perHour[h] = 2 }
        let rhythm = QuotaRhythm(perHour: perHour, timeZone: utc)
        // Monday 20:00, 50 % used, reset Thursday 21:00: 18 points per working day.
        let f = QuotaForecast(window: "seven_day", used: 50, observedAt: at(20), reset: at(93), rhythm: rhythm)
        let projected: Double = f.projectedUse ?? 0
        #expect(abs(projected - 104) < 1e-9, "50 + 18 × 3")
        // 4 points over, within the standard margin 73 h before the reset: tight. With a measured margin of 2 points, it runs out.
        #expect(f.outlook == .tight)
        var measured = f
        measured.margin = 2
        #expect(measured.runsOut)
        // 50 left: 18 on Tuesday, 18 on Wednesday, the last 14 on Thursday at 16:00.
        #expect(f.projectedEnd == at(72 + 16))
        // Drawn as a straight line from the reading (50 %) to exhaustion (0 % Thursday 16:00): 68 h, so 25 points after 34 h.
        #expect(f.forecastRemaining(at: at(20)) == 50)
        #expect(abs((f.forecastRemaining(at: at(54)) ?? 0) - 25) < 1e-9)
        #expect(f.forecastRemaining(at: at(90)) == 0)
        // The daemon sends the pace as an array of 24 values.
        let json = try #require(QuotaForecast(window: "seven_day", utilization: 50, resetsAt: ms(at(93)), readAt: ms(at(20)), rhythm: perHour))
        #expect(json.rhythm?.perHour == perHour)
        #expect(QuotaForecast(window: "seven_day", utilization: 50, resetsAt: ms(at(93)), readAt: ms(at(20)), rhythm: [1, 2])?.rhythm == nil)
    }

    /// The 24/11 case: 100 % used Tuesday 16:53, reset at 17:28 without the reset date (Friday 21:00) moving,
    /// 6 % used three hours later. The average since the nominal opening predicted ~91 % at the
    /// reset.
    @Test func anEarlyResetRestartsTheCycleItsSteadyPaceAndItsCurve() throws {
        let reset = at(7 * 24 + 21)            // following Monday 21:00: the window opens Monday 21:00
        let r = ms(reset)
        var readings: [QuotaReading] = []
        for h in stride(from: 21.0, through: 21 + 92, by: 1) {   // from 0 to 92 % in 92 h
            readings.append(QuotaReading(readAt: ms(at(h)), utilization: h - 21, resetsAt: r))
        }
        readings.append(QuotaReading(readAt: ms(at(114)), utilization: 100, resetsAt: r))   // Friday 18:00, stuck
        readings.append(QuotaReading(readAt: ms(at(114.5)), utilization: 0, resetsAt: r))   // early reset
        readings.append(QuotaReading(readAt: ms(at(117.5)), utilization: 6, resetsAt: r))
        let plain = QuotaForecast(window: "seven_day", used: 6, observedAt: at(117.5), reset: reset)
        #expect(!plain.runsOut, "l'ancienne projection : tout va bien")

        let early = try #require(QuotaCurve.earlyReset(readings, forecast: plain))
        #expect(early == at(114))
        let f = QuotaForecast(window: "seven_day", used: 6, observedAt: at(117.5), reset: reset, cycleStart: early)
        #expect(f.cycleOpen == at(114))
        #expect(f.idealRemaining(at: at(114)) == 100)
        #expect(abs(f.paceDelta - (94 - 100 * (1 - 3.5 / 75))) < 1e-9, "en retard sur le rythme du cycle repris")
        #expect(f.runsOut, "6 points en 3 h 30 : la moyenne du cycle épuise la limite avant la réinitialisation")
        #expect(f.nominalIdealRemaining(at: plain.start) == 100)

        let samples = QuotaCurve.samples(readings, forecast: f)
        #expect(samples.first == QuotaSample(date: at(114), remaining: 100))
        #expect(samples.map(\.remaining) == [100, 100, 94])
        let before = QuotaCurve.earlier(readings, forecast: f)
        #expect(before.first?.date == plain.start && before.last == QuotaSample(date: at(114), remaining: 0))
        #expect(QuotaCurve.earlier(readings, forecast: plain).isEmpty)
        // The cursor reads the earlier curve, and its steady pace, before the reset.
        let reading = QuotaCurve.reading(at: at(21 + 46), samples, earlier: before, forecast: f)
        #expect(reading.value == 54)
        #expect(abs(reading.ideal - 100 * (1 - 46.0 / 168)) < 1e-9)

        // The daemon: pace and reset on the week, nothing on the 5 h window.
        let w = QuotaWindow(window: "seven_day", utilization: 6, resetsAt: r)
        let a = QuotaQueries.adaptation(w, readAt: ms(at(117.5)), history: readings, now: at(117.5))
        #expect(a.cycleStart == at(114))
        #expect(a.rhythm != nil)
        let five = QuotaQueries.adaptation(QuotaWindow(window: "five_hour", utilization: 6, resetsAt: r), readAt: ms(at(117.5)), history: readings, now: at(117.5))
        #expect(five.cycleStart == nil && five.rhythm == nil)
    }

    @Test func theHistoryKeepsTheReadingsOfTheCurrentAccount() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agco-rhythm-\(UUID().uuidString)")
        let db = try AgtDatabase.openWriter(paths: AgtPaths(supportDir: dir))
        let now = nowMs()
        try db.write { db in
            try db.execute(sql: "INSERT INTO profiles(id, config_dir, label, account_uuid) VALUES(1, '/p/.claude', 'claude', 'A')")
            try db.execute(sql: """
                INSERT INTO quota_readings(profile_id, "window", utilization, resets_at, source, read_at, account_uuid) VALUES
                  (1, 'seven_day', 10, NULL, 'endpoint', ?, 'A'), (1, 'seven_day', 50, NULL, 'endpoint', ?, 'B'),
                  (1, 'seven_day', 5, NULL, 'endpoint', ?, 'A')
                """, arguments: [now - 3_600_000, now - 1_800_000, now - 20 * 86_400_000])
        }
        let h = try db.read { try QuotaQueries.history($0, days: 14, now: now) }
        #expect(h[1]?["seven_day"]?.map(\.utilization) == [10], "l'autre compte et les relevés trop vieux ne comptent pas")
    }
}
