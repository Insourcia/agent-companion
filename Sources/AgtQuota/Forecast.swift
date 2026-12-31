// Ported from Agent Burn (MIT, see THIRD_PARTY_NOTICES.md): `Forecast` and the curve helpers from
// apps/macos/Sources/AgentBurn/Usage.swift, the verdict and the rhythm from ClaudeAccountView.swift.
// Rewritten for this codebase; the mechanics (projection, steady pace, ahead and behind segments) are the same.
import AgtCore
import Foundation

/// A reading as the curve plots it: what remains, in percent.
public struct QuotaSample: Equatable, Sendable {
    public var date: Date
    public var remaining: Double
    public init(date: Date, remaining: Double) { self.date = date; self.remaining = remaining }
}

/// A quota window at the time of the reading: what remains, the gap to the steady pace and the projection
/// up to the reset. Agent Burn's philosophy: show what **remains**, not what is consumed.
public struct QuotaForecast: Equatable, Sendable {
    public var window: String
    public var used: Double
    public var observedAt: Date
    public var reset: Date
    public var duration: TimeInterval
    /// Early reset (Anthropic's doing: the reset date does not move); the cycle restarts from there.
    public var cycleStart: Date?
    /// Rhythm measured over past days. Without it (less than a day of readings, 5 h window), the projection
    /// extends the average of the current cycle.
    public var rhythm: QuotaRhythm?
    /// Uncertainty of the projection at the reset, in points: within it of 100 %, the limit is "tight" rather than
    /// "lasts" or "runs out". The daemon sends the error it measured on this profile's past weeks; without it,
    /// `QuotaMargin.standard` applies. Zero for the 5 h window: its error was never measured.
    public var margin: Double?

    /// 5 h for the session, one week for the weekly limit and per-model limits.
    public static func duration(of window: String) -> TimeInterval { window == "five_hour" ? 5 * 3_600 : 7 * 86_400 }

    public init(window: String, used: Double, observedAt: Date, reset: Date, cycleStart: Date? = nil, rhythm: QuotaRhythm? = nil) {
        self.window = window
        self.used = used
        self.observedAt = observedAt
        self.reset = reset
        duration = Self.duration(of: window)
        self.cycleStart = cycleStart
        self.rhythm = rhythm
    }

    /// Without a reset time (window not open yet), there is nothing to project. `cycleStart` and
    /// `rhythm` come from the daemon (`quota.status`), which computes them from the readings stored in the database.
    public init?(window: String, utilization: Double, resetsAt: Int64?, readAt: Int64, cycleStart: Int64? = nil, rhythm: [Double]? = nil,
                 margin: Double? = nil) {
        guard let r = resetsAt else { return nil }
        self.init(window: window, used: utilization, observedAt: Date(ms: readAt), reset: Date(ms: r),
                  cycleStart: cycleStart.map { Date(ms: $0) }, rhythm: rhythm.flatMap { $0.count == 24 ? QuotaRhythm(perHour: $0) : nil })
        self.margin = margin
    }

    public var remaining: Double { max(0, min(100, 100 - used)) }
    /// Nominal opening of the window: the reset minus its duration.
    public var start: Date { reset.addingTimeInterval(-duration) }
    /// Start of the current cycle: the opening of the window, or the early reset.
    public var cycleOpen: Date { cycleStart.map { min(max($0, start), reset) } ?? start }
    var span: TimeInterval { max(1, reset.timeIntervalSince(cycleOpen)) }
    /// Elapsed share of the cycle at the time of the reading, from 0 to 1.
    public var elapsed: Double { max(0, min(1, observedAt.timeIntervalSince(cycleOpen) / span)) }
    /// Projected consumption at the reset (may exceed 100): at the rhythm measured hour by hour, or failing that
    /// at the average of the current cycle.
    public var projectedUse: Double? {
        if let rhythm { return used + rhythm.use(from: observedAt, to: reset) }
        guard elapsed > 0, used > 0 else { return nil }
        return used / elapsed
    }
    /// Time at which the quota runs out at this rhythm, or the reset if it holds.
    public var projectedEnd: Date {
        guard let p = projectedUse, p > 100 else { return reset }
        if let rhythm { return rhythm.date(reaching: remaining, from: observedAt, until: reset) ?? reset }
        return cycleOpen.addingTimeInterval(span * 100 / p)
    }
    public var projectedRemaining: Double { max(0, 100 - (projectedUse ?? 0)) }
    /// Whether the limit holds until its reset, given the measured uncertainty of the projection.
    public enum Outlook: Sendable { case lasts, tight, runsOut }
    /// Points of uncertainty at this reading's distance from the reset.
    public var uncertainty: Double {
        margin ?? QuotaMargin.standard(window: window, hoursLeft: reset.timeIntervalSince(observedAt) / 3_600)
    }
    public var outlook: Outlook {
        if remaining <= 0 { return .runsOut }
        guard let p = projectedUse else { return .lasts }
        if p > 100 + uncertainty, projectedEnd < reset { return .runsOut }
        return p >= 100 - uncertainty ? .tight : .lasts
    }
    /// Runs out before the reset even allowing for the uncertainty: the verdict the colours follow.
    public var runsOut: Bool { outlook == .runsOut }
    /// The reading is recent (the daemon reads every 5 min) and the window is not closed.
    public func isFresh(at now: Date) -> Bool {
        let age = now.timeIntervalSince(observedAt)
        return age >= -60 && age <= 15 * 60 && now < reset
    }
    /// Beyond this age a reading no longer says where the quota stands.
    public static let oldAfter: TimeInterval = 3_600
    /// The reading is over an hour old: the account may have been used since, from this Mac or another one, so neither
    /// the pace nor the projection holds. A limit already used up is the exception: it stays so until its reset.
    public func isOld(at now: Date) -> Bool {
        now.timeIntervalSince(observedAt) > Self.oldAfter && !(remaining <= 0 && now < reset)
    }

    /// What would remain at a steady pace: 100% at the opening of the cycle, 0% at the reset. Before an
    /// early reset, the steady pace of the nominal window.
    public func idealRemaining(at date: Date) -> Double {
        if date < cycleOpen { return nominalIdealRemaining(at: date) }
        return max(0, min(100, 100 * (1 - date.timeIntervalSince(cycleOpen) / span)))
    }

    /// Steady pace of the nominal window, from its opening to its reset.
    public func nominalIdealRemaining(at date: Date) -> Double {
        max(0, min(100, 100 * (1 - date.timeIntervalSince(start) / duration)))
    }

    /// What remains minus the steady pace, in points: positive when ahead, negative when behind.
    public var paceDelta: Double { remaining - idealRemaining(at: observedAt) }
    public var behindPace: Bool { paceDelta < -0.05 }

    /// What would remain at a given date, on the line from the reading to the projected exhaustion or reset.
    /// The line keeps the end computed at the measured rhythm (exhaustion time, remainder at the reset) without
    /// drawing its overnight plateaus: they taught nothing more.
    public func forecastRemaining(at date: Date) -> Double? {
        guard projectedUse != nil, date >= observedAt else { return nil }
        if date >= projectedEnd { return projectedRemaining }
        let span = projectedEnd.timeIntervalSince(observedAt)
        guard span > 0 else { return projectedRemaining }
        return remaining + (projectedRemaining - remaining) * date.timeIntervalSince(observedAt) / span
    }

}

extension Date {
    public init(ms: Int64) { self.init(timeIntervalSince1970: Double(ms) / 1000) }
}

// MARK: - Curve up to the reset

public enum QuotaCurve {
    /// Readings of the current cycle, ready to plot: keeps those of this window (same reset, within an hour:
    /// the endpoint gives it to the millisecond, with noise) since the opening of the cycle, restarts from
    /// zero after a rise (reset or correction), and anchors the curve at 100% at the opening of the cycle.
    public static func samples(_ readings: [QuotaReading], forecast f: QuotaForecast) -> [QuotaSample] {
        let since = f.cycleOpen.addingTimeInterval(-60)
        return anchored(cycle(window(readings, forecast: f).filter { $0.date >= since }), at: f.cycleOpen)
    }

    /// What the window consumed before an early reset, drawn faded; empty without a reset.
    public static func earlier(_ readings: [QuotaReading], forecast f: QuotaForecast) -> [QuotaSample] {
        guard f.cycleStart != nil, f.cycleOpen > f.start else { return [] }
        let before = cycle(window(readings, forecast: f).filter { $0.date <= f.cycleOpen })
        return before.isEmpty ? [] : anchored(before, at: f.start)
    }

    /// Early reset: within the current window (same announced reset), a rise of more than one
    /// point up to at least 90% remaining. Returns the time of the last reading before it, where the cycle restarts.
    public static func earlyReset(_ readings: [QuotaReading], forecast f: QuotaForecast) -> Date? {
        let s = window(readings, forecast: f)
        var found: Date?
        for (a, b) in zip(s, s.dropFirst()) where b.remaining >= 90 && b.remaining > a.remaining + 1 { found = a.date }
        return found
    }

    /// Readings of the nominal window up to the forecast's reading, sorted.
    static func window(_ readings: [QuotaReading], forecast f: QuotaForecast) -> [QuotaSample] {
        let since = f.start.addingTimeInterval(-60)
        return readings.compactMap { r -> QuotaSample? in
            let at = Date(ms: r.readAt)
            guard at >= since, at <= f.observedAt.addingTimeInterval(60) else { return nil }
            if let rs = r.resetsAt, abs(Date(ms: rs).timeIntervalSince(f.reset)) > 3_600 { return nil }
            return QuotaSample(date: at, remaining: max(0, min(100, 100 - r.utilization)))
        }.sorted { $0.date < $1.date }
    }

    /// A rise of more than one point signals a reset or a correction: only what follows is kept.
    static func cycle(_ samples: [QuotaSample]) -> [QuotaSample] {
        var out: [QuotaSample] = []
        for s in samples.sorted(by: { $0.date < $1.date }) {
            if let p = out.last, s.remaining > p.remaining + 1 { out.removeAll() }
            out.append(s)
        }
        return out
    }

    static func anchored(_ samples: [QuotaSample], at start: Date) -> [QuotaSample] {
        let anchor = QuotaSample(date: start, remaining: 100)
        guard let first = samples.first else { return [anchor] }
        if first.date <= start.addingTimeInterval(90) { return samples }
        return [anchor] + samples
    }

    /// Curve points: one point at each change of the reading, joined into a monotone curve by the view. The endpoint
    /// gives an integer percentage: plotted as is, the reading went down in steps. A long plateau (more than
    /// `idleGap` without change: a night, a break) stays flat until its last reading, so that the curve
    /// does not go down while nothing is being consumed.
    public static func smoothed(_ samples: [QuotaSample], idleGap: TimeInterval = 2 * 3_600) -> [QuotaSample] {
        let sorted = samples.sorted { $0.date < $1.date }
        guard var previous = sorted.first else { return [] }
        var kept = [previous]
        for s in sorted.dropFirst() {
            if abs(s.remaining - previous.remaining) >= 0.05 {
                if let last = kept.last, previous != last, s.date.timeIntervalSince(last.date) > idleGap { kept.append(previous) }
                kept.append(s)
            }
            previous = s
        }
        if let last = sorted.last, kept.last != last { kept.append(last) }
        return kept
    }

    public struct DeltaPoint: Equatable, Sendable {
        public var date: Date
        public var recorded: Double
        public var ideal: Double
        public var delta: Double { recorded - ideal }
    }

    public struct DeltaSegment: Equatable, Sendable {
        public var ahead: Bool
        public var points: [DeltaPoint]
    }

    /// Segments of the reading ahead of (green) or behind (red) the steady pace, split where they cross it.
    public static func deltaSegments(_ samples: [QuotaSample], forecast f: QuotaForecast) -> [DeltaSegment] {
        var points: [DeltaPoint] = []
        for s in samples.sorted(by: { $0.date < $1.date }) {
            let p = DeltaPoint(date: s.date, recorded: s.remaining, ideal: f.idealRemaining(at: s.date))
            if let q = points.last, q.delta * p.delta < 0 {
                // Pace and reading are linear between two points: the crossing is exact.
                let t = q.delta / (q.delta - p.delta)
                let at = q.date.addingTimeInterval(t * p.date.timeIntervalSince(q.date))
                let v = f.idealRemaining(at: at)
                points.append(DeltaPoint(date: at, recorded: v, ideal: v))
            }
            points.append(p)
        }
        guard points.count > 1 else { return [] }
        var segments: [DeltaSegment] = []
        for (q, p) in zip(points, points.dropFirst()) {
            let ahead = q.delta + p.delta >= 0
            if var last = segments.last, last.ahead == ahead {
                last.points.append(p)
                segments[segments.count - 1] = last
            } else {
                segments.append(DeltaSegment(ahead: ahead, points: [q, p]))
            }
        }
        return segments
    }

    /// Value read at a given date, interpolated between two readings.
    public static func recorded(at date: Date, _ samples: [QuotaSample]) -> Double? {
        let sorted = samples.sorted { $0.date < $1.date }
        guard let first = sorted.first else { return nil }
        if date <= first.date { return first.remaining }
        if let last = sorted.last, date >= last.date { return last.remaining }
        for (q, p) in zip(sorted, sorted.dropFirst()) where date <= p.date {
            let span = p.date.timeIntervalSince(q.date)
            guard span > 0 else { return p.remaining }
            return q.remaining + (p.remaining - q.remaining) * date.timeIntervalSince(q.date) / span
        }
        return nil
    }

    /// Cursor readout: reading before the last reading, projection after; gap to the steady pace.
    public struct Reading: Equatable, Sendable {
        public var value: Double?
        public var ideal: Double
        public var projected: Bool
        public var paceDelta: Double? { value.map { $0 - ideal } }
    }

    /// Before an early reset, the cursor reads the earlier curve (`earlier`).
    public static func reading(at date: Date, _ samples: [QuotaSample], earlier: [QuotaSample] = [], forecast f: QuotaForecast) -> Reading {
        let projected = date > f.observedAt
        let recorded = date < f.cycleOpen && !earlier.isEmpty ? recorded(at: date, earlier) : recorded(at: date, samples)
        return Reading(value: projected ? f.forecastRemaining(at: date) ?? recorded : recorded,
                       ideal: f.idealRemaining(at: date), projected: projected)
    }

    /// Vertical markers: every hour for the session, every day for the week.
    public static func gridDates(_ domain: ClosedRange<Date>, calendar: Calendar = .current) -> [Date] {
        let component: Calendar.Component = domain.upperBound.timeIntervalSince(domain.lowerBound) <= 86_400 ? .hour : .day
        guard var cursor = calendar.dateInterval(of: component, for: domain.lowerBound)?.start else { return [domain.lowerBound] }
        var out: [Date] = []
        while cursor <= domain.upperBound {
            if cursor >= domain.lowerBound { out.append(cursor) }
            guard let next = calendar.date(byAdding: component, value: 1, to: cursor), next > cursor else { break }
            cursor = next
        }
        return out
    }

    /// Where to place the "steady pace" label: in front of the reading, before a possible exhaustion, or behind it
    /// when too little of the window is left.
    public static func paceLabelDate(_ f: QuotaForecast) -> Date {
        let end = f.projectedEnd.timeIntervalSince(f.cycleOpen) / f.span
        let fraction = end - f.elapsed >= 0.25 ? f.elapsed + (end - f.elapsed) * 0.5 : f.elapsed * 0.5
        return f.cycleOpen.addingTimeInterval(f.span * fraction)
    }
}

// MARK: - Verdict

/// The sentence that says whether the limits hold until their reset.
public struct QuotaVerdict: Equatable, Sendable {
    /// `old`: the reading is too old for a verdict.
    public enum Level: String, Sendable { case ok, tight, risk, old }
    public var level: Level
    public var headline: String
    public var detail: String
    public var atRisk: Bool { level == .risk }
}

public enum QuotaText {
    /// "90 %", "96,5 %" in French; "90%", "96.5%" in English.
    public static func percent(_ v: Double) -> String { L(format: "%@%%", number(v)) }

    /// Number with at most one decimal, using the interface language's separator.
    public static func number(_ v: Double) -> String {
        v.formatted(.number.precision(.fractionLength(0...1)).locale(Lang.locale))
    }

    /// "2 h 22", "45 min", "1 j 4 h".
    public static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int(max(0, seconds) / 60)
        let days = minutes / 1_440, hours = minutes % 1_440 / 60
        if days > 0 { return hours > 0 ? L(format: "%lld d %lld h", days, hours) : L(format: "%lld d", days) }
        if hours > 0 { return String(format: "%d h %02d", hours, minutes % 60) }
        return L(format: "%lld min", minutes)
    }

    /// The pattern is written for French; in English it serves as a template that macOS reorders for
    /// the language ("mer. 18" becomes "Wed 18", "18 nov." becomes "Nov 18").
    public static func format(_ d: Date, _ pattern: String) -> String {
        let f = DateFormatter()
        f.locale = Lang.locale
        if Lang.rendered == "fr" { f.dateFormat = pattern } else { f.setLocalizedDateFormatFromTemplate(pattern) }
        return f.string(from: d)
    }

    /// Labels at the edges of the curve: the time for the session, the day at the opening and the day with the time
    /// at the reset for the week.
    public static func edge(_ d: Date, isStart: Bool, forecast f: QuotaForecast) -> String {
        if f.duration <= 86_400 { return format(d, "HH:mm") }
        return format(d, isStart ? "EEE d" : "EEE d HH:mm")
    }

    public static func runOut(_ f: QuotaForecast) -> String {
        f.duration <= 86_400 ? format(f.projectedEnd, "HH:mm") : format(f.projectedEnd, "EEE HH:mm")
    }

    /// "+10 pts d'avance", "−18 pts de retard", "Au rythme".
    public static func pace(_ delta: Double) -> String {
        if abs(delta) < 0.05 { return L("On pace") }
        let m = number(abs(delta))
        return delta > 0 ? L(format: "+%@ pts ahead", m) : L(format: "−%@ pts behind", m)
    }

    /// When a reading was taken: 14:30, or Wed 30, 01:54 if it was not today.
    public static func readDate(_ d: Date, now: Date) -> String {
        Calendar.current.isDate(d, inSameDayAs: now) ? format(d, "HH:mm") : format(d, "EEE d HH:mm")
    }

    /// Friday 09:00, or 14:30 if it is today.
    public static func resetDate(_ d: Date, now: Date = Date()) -> String {
        Calendar.current.isDate(d, inSameDayAs: now) ? format(d, "HH:mm") : format(d, "EEEE d MMMM HH:mm")
    }
}

public enum QuotaVerdicts {
    /// The session comes first: it is the one that blocks earliest. An old reading gets no verdict, only its date and
    /// `reason`, why no newer one came (the profile's reading error).
    public static func verdict(session: QuotaForecast?, weekly: QuotaForecast?, now: Date, reason: String? = nil) -> QuotaVerdict? {
        let old = [weekly, session].compactMap { $0 }.first { $0.isOld(at: now) }
        let session = session.flatMap { $0.isOld(at: now) ? nil : $0 }
        let weekly = weekly.flatMap { $0.isOld(at: now) ? nil : $0 }
        if let s = session, let v = runOut(s, emptiesAt: { L(format: "The session runs out around %@.", $0) },
                                           reached: L("Session used up."), now: now) { return v }
        if let w = weekly, let v = runOut(w, emptiesAt: { L(format: "The weekly limit runs out around %@.", $0) },
                                          reached: L("Weekly limit reached."), now: now) { return v }
        if let w = weekly, let v = tight(w, now: now) { return v }
        if let old { return outdated(old, now: now, reason: reason) }
        guard session != nil || weekly != nil else { return nil }
        return QuotaVerdict(level: .ok, headline: L("On track."),
                            detail: session != nil && weekly != nil
                                ? L("At this pace, both limits last until they reset.")
                                : L("At this pace, the limit lasts until it resets."))
    }

    static func outdated(_ f: QuotaForecast, now: Date, reason: String?) -> QuotaVerdict {
        let read = QuotaText.readDate(f.observedAt, now: now)
        var detail = f.reset <= now ? L(format: "Last read %@, before the reset.", read)
                                    : L(format: "Last read %@, the quota may have been used since.", read)
        if let r = reason, let first = r.first { detail += " " + first.uppercased() + r.dropFirst() + "." }
        return QuotaVerdict(level: .old, headline: L("Old reading."), detail: detail)
    }

    static func runOut(_ f: QuotaForecast, emptiesAt: (String) -> String, reached: String, now: Date) -> QuotaVerdict? {
        let reset = QuotaText.edge(f.reset, isStart: false, forecast: f)
        if f.remaining <= 0 {
            return QuotaVerdict(level: .risk, headline: reached, detail: L(format: "Resets %@.", reset))
        }
        guard f.runsOut else { return nil }
        let empty = QuotaText.edge(f.projectedEnd, isStart: false, forecast: f)
        let left = max(60, f.reset.timeIntervalSince(max(now, f.observedAt)))
        let detail = f.duration <= 86_400
            ? L(format: "Slow down to %@/h to last until the %@ reset.", QuotaText.percent(f.remaining / (left / 3_600)), reset)
            : L(format: "Stay under %@/day to last until the %@ reset.", QuotaText.percent(f.remaining / (left / 86_400)), reset)
        return QuotaVerdict(level: .risk, headline: emptiesAt(empty), detail: detail)
    }

    /// The projection ends within its uncertainty of 100 %: on your past weeks, it went either way.
    static func tight(_ f: QuotaForecast, now: Date) -> QuotaVerdict? {
        guard f.outlook == .tight else { return nil }
        let reset = QuotaText.edge(f.reset, isStart: false, forecast: f)
        let left = max(60, f.reset.timeIntervalSince(max(now, f.observedAt)))
        let pace = f.projectedEnd < f.reset
            ? L(format: "At this pace it would run out around %@, give or take %@ pts.", QuotaText.edge(f.projectedEnd, isStart: false, forecast: f), QuotaText.number(f.uncertainty.rounded()))
            : L(format: "At this pace about %@ would be left, give or take %@ pts.", QuotaText.percent(f.projectedRemaining.rounded()), QuotaText.number(f.uncertainty.rounded()))
        return QuotaVerdict(level: .tight, headline: L("Tight."),
                            detail: pace + " " + L(format: "Stay under %@/day to last until the %@ reset.", QuotaText.percent(f.remaining / (left / 86_400)), reset))
    }
}

/// Uncertainty of the weekly projection, in points of quota at the reset.
public enum QuotaMargin {
    /// 1.5 times the mean error measured on 14 weeks of two accounts (audit of 17/12/2026, 657 points): 6.5 points
    /// in the last day, 9.5 between one and three days, 8.5 beyond. With that margin, no week that ran out had been
    /// announced as lasting.
    public static func standard(window: String, hoursLeft: Double) -> Double {
        guard QuotaForecast.duration(of: window) > 86_400 else { return 0 }
        return 1.5 * (hoursLeft <= 24 ? 6.5 : hoursLeft <= 72 ? 9.5 : 8.5)
    }

    /// Horizon buckets the measured error is kept for, in hours before the reset.
    public static func bucket(hoursLeft: Double) -> Int { hoursLeft <= 24 ? 0 : hoursLeft <= 72 ? 1 : 2 }
    /// Weeks needed in a bucket before its measured error replaces the standard one.
    public static let minimumWeeks = 3

    /// Margin from the recorded projections whose week is over: 1.5 times their mean error in this bucket, between
    /// 3 and 25 points. Nil with fewer than `minimumWeeks` weeks.
    public static func measured(_ outcomes: [QuotaProjectionOutcome], hoursLeft: Double) -> Double? {
        let b = bucket(hoursLeft: hoursLeft)
        let sel = outcomes.filter { bucket(hoursLeft: $0.hoursLeft) == b }
        guard Set(sel.map(\.resetsAt)).count >= minimumWeeks else { return nil }
        let mae = sel.reduce(0) { $0 + abs($1.error) } / Double(sel.count)
        return min(25, max(3, 1.5 * mae))
    }
}

/// A recorded projection and what was left at its reset.
public struct QuotaProjectionOutcome: Equatable, Sendable {
    public var resetsAt: Int64
    public var hoursLeft: Double
    /// Projected remainder minus the real one, in points: positive when the projection was too optimistic.
    public var error: Double
    public init(resetsAt: Int64, hoursLeft: Double, error: Double) {
        self.resetsAt = resetsAt; self.hoursLeft = hoursLeft; self.error = error
    }
}
