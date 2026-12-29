import AgtCore
import Foundation

/// A reading stored in the database: the used share of a window, its announced reset and the time of the reading.
public struct QuotaReading: Hashable, Sendable {
    public var readAt: Int64
    public var utilization: Double
    public var resetsAt: Int64?
    public init(readAt: Int64, utilization: Double, resetsAt: Int64?) {
        self.readAt = readAt; self.utilization = utilization; self.resetsAt = resetsAt
    }
}

/// The measured consumption rhythm: quota points per hour, for each hour of the day.
///
/// The weekly projection uses it instead of the average since the window opened. Measured on 24/11 over
/// 45 days of readings (Agent Burn history, two profiles): mean error at 48 h of 8.2 points versus 11.1,
/// at 72 h of 10.1 versus 15.2. The rhythm counts what was consumed, not elapsed time: an early reset by
/// Anthropic does not skew it, and it is usable as soon as a new week opens.
/// The rhythm of the last hours of the slot, alone or blended with this one, predicts worse (tried on 24/11): mean
/// error on the remainder at reset of 17 to 25 points alone, 10 to 14 points blended, versus 7.9 points here.
public struct QuotaRhythm: Equatable, Sendable {
    /// 24 values, from 0 h to 23 h (local time), in points per hour.
    public var perHour: [Double]
    public var timeZone: TimeZone

    /// Measurement window and half-life of the day weights: the best from the benchmark (14 d, 7 d).
    public static let days = 14.0
    public static let halfLife = 7.0 * 86_400
    /// A longer gap between two readings (Mac off for several days) says nothing about the hour of consumption.
    static let maxGap = 12.0 * 3_600
    /// At least one observed day, so that every hour has been seen.
    static let minimumCoverage = 24.0 * 3_600
    /// An hour seen for less time takes the average of all hours.
    static let minimumHourCoverage = 0.25

    public init(perHour: [Double], timeZone: TimeZone = .current) {
        self.perHour = perHour.count == 24 ? perHour : Array(repeating: 0, count: 24)
        self.timeZone = timeZone
    }

    var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = timeZone
        return c
    }

    /// Rhythm over the last `days` days, with recent days weighing more. Nil without a day of readings.
    ///
    /// Between two readings, consumption is spread evenly over the interval. It is read from the highest value
    /// reached in the cycle: a reading that drops one point and then climbs back is not counted twice. A new reset
    /// date, or a drop to 10% or less, is a reset (scheduled date or Anthropic's doing): what follows counts from
    /// zero. An interval starting at 100% does not count: while blocked, nothing was consumed because nothing could be.
    public static func measured(_ readings: [QuotaReading], now: Date, timeZone: TimeZone = .current) -> QuotaRhythm? {
        let sorted = readings.sorted { $0.readAt < $1.readAt }
        guard sorted.count > 1 else { return nil }
        var rhythm = QuotaRhythm(perHour: [], timeZone: timeZone)
        let cal = rhythm.calendar
        let since = now.addingTimeInterval(-days * 86_400)
        var used = Array(repeating: 0.0, count: 24), seen = Array(repeating: 0.0, count: 24)
        var covered = 0.0
        var peak = sorted[0].utilization
        for (a, b) in zip(sorted, sorted.dropFirst()) {
            let t0 = Date(ms: a.readAt), t1 = Date(ms: b.readAt)
            let consumed: Double
            let blocked = peak >= 99.5
            let newCycle: Bool = if let r0 = a.resetsAt, let r1 = b.resetsAt { abs(r1 - r0) > 3_600_000 } else { false }
            if newCycle || (b.utilization <= 10 && b.utilization + 1 < peak) {
                consumed = b.utilization
                peak = b.utilization
            } else if b.utilization + 1 < peak {
                // Sharp drop with no visible reset (correction, or reset followed by a long gap): restart
                // from this level without counting anything.
                consumed = 0
                peak = b.utilization
            } else {
                consumed = max(0, b.utilization - peak)
                peak = max(peak, b.utilization)
            }
            let span = t1.timeIntervalSince(t0)
            guard span > 0, span <= maxGap, !blocked, t1 > since, t0 < now else { continue }
            for slice in slices(from: max(t0, since), to: min(t1, now), calendar: cal) {
                let length = slice.end.timeIntervalSince(slice.start)
                let weight = pow(0.5, now.timeIntervalSince(slice.start) / halfLife)
                used[slice.hour] += weight * consumed * length / span
                seen[slice.hour] += weight * length / 3_600
                covered += length
            }
        }
        guard covered >= minimumCoverage else { return nil }
        let mean = used.reduce(0, +) / max(seen.reduce(0, +), 1e-9)
        rhythm.perHour = (0..<24).map { seen[$0] >= minimumHourCoverage ? used[$0] / seen[$0] : mean }
        return rhythm
    }

    /// Expected consumption between two dates, hour by hour.
    public func use(from: Date, to: Date) -> Double {
        guard to > from else { return 0 }
        return Self.slices(from: from, to: to, calendar: calendar).reduce(0) { sum, s in
            sum + perHour[s.hour] * s.end.timeIntervalSince(s.start) / 3_600
        }
    }

    /// Time at which the consumption expected since `from` reaches `amount`, or nil if not before `until`.
    public func date(reaching amount: Double, from: Date, until: Date) -> Date? {
        guard amount > 0 else { return from }
        var total = 0.0
        for s in Self.slices(from: from, to: until, calendar: calendar) {
            let rate = perHour[s.hour]
            let step = rate * s.end.timeIntervalSince(s.start) / 3_600
            if rate > 0, total + step >= amount { return s.start.addingTimeInterval((amount - total) / rate * 3_600) }
            total += step
        }
        return nil
    }

    struct Slice { var start: Date; var end: Date; var hour: Int }

    /// Splits an interval at local hour boundaries.
    static func slices(from: Date, to: Date, calendar: Calendar) -> [Slice] {
        var out: [Slice] = []
        var cursor = from
        while cursor < to {
            guard let hour = calendar.dateInterval(of: .hour, for: cursor) else { break }
            let end = min(to, hour.end)
            guard end > cursor else { break }
            out.append(Slice(start: cursor, end: end, hour: calendar.component(.hour, from: cursor)))
            cursor = end
        }
        return out
    }
}
