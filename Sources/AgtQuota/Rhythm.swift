import AgtCore
import Foundation

/// Un relevé gardé en base : la part utilisée d'une fenêtre, sa réinitialisation annoncée et l'heure du relevé.
public struct QuotaReading: Hashable, Sendable {
    public var readAt: Int64
    public var utilization: Double
    public var resetsAt: Int64?
    public init(readAt: Int64, utilization: Double, resetsAt: Int64?) {
        self.readAt = readAt; self.utilization = utilization; self.resetsAt = resetsAt
    }
}

/// Le rythme de consommation mesuré : points de quota par heure, pour chaque heure de la journée.
///
/// La projection hebdomadaire s'en sert à la place de la moyenne depuis l'ouverture de la fenêtre. Mesuré le
/// 24/11 sur 45 jours de relevés (historique d'Agent Burn, deux profils) : erreur moyenne à 48 h de 8,2 points
/// contre 11,1, à 72 h de 10,1 contre 15,2. Le rythme compte ce qui a été consommé, pas le temps écoulé : une
/// remise à zéro anticipée par Anthropic ne le fausse pas, et il sert dès l'ouverture d'une nouvelle semaine.
/// Le rythme des dernières heures du créneau, seul ou mêlé à celui-ci, prédit moins bien (essayé le 24/11) : erreur
/// moyenne sur le reste à la réinitialisation de 17 à 25 points seul, de 10 à 14 points mêlé, contre 7,9 points ici.
public struct QuotaRhythm: Equatable, Sendable {
    /// 24 valeurs, de 0 h à 23 h (heure locale), en points par heure.
    public var perHour: [Double]
    public var timeZone: TimeZone

    /// Fenêtre de mesure et demi-vie du poids des jours : les meilleures du banc d'essai (14 j, 7 j).
    public static let days = 14.0
    public static let halfLife = 7.0 * 86_400
    /// Un écart plus long entre deux relevés (Mac éteint plusieurs jours) ne dit rien de l'heure de la consommation.
    static let maxGap = 12.0 * 3_600
    /// Au moins une journée observée, pour que chaque heure ait été vue.
    static let minimumCoverage = 24.0 * 3_600
    /// Une heure vue moins longtemps prend la moyenne de toutes les heures.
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

    /// Rythme des `days` derniers jours, les jours récents pesant plus. Nil sans une journée de relevés.
    ///
    /// Entre deux relevés, la consommation est répartie à parts égales sur l'intervalle. Elle se lit sur le plus haut
    /// atteint dans le cycle : un relevé qui baisse d'un point puis remonte ne compte pas deux fois. Une nouvelle date
    /// de réinitialisation, ou une chute à 10 % au plus, est une remise à zéro (date prévue ou geste d'Anthropic) :
    /// ce qui suit compte depuis zéro. Un
    /// intervalle commencé à 100 % ne compte pas : bloqué, on ne consommait pas parce qu'on ne pouvait pas.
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
                // Forte baisse sans remise à zéro visible (correction, ou remise suivie d'un long écart) : on repart
                // de ce niveau sans rien compter.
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

    /// Consommation attendue entre deux dates, heure par heure.
    public func use(from: Date, to: Date) -> Double {
        guard to > from else { return 0 }
        return Self.slices(from: from, to: to, calendar: calendar).reduce(0) { sum, s in
            sum + perHour[s.hour] * s.end.timeIntervalSince(s.start) / 3_600
        }
    }

    /// Heure où la consommation attendue depuis `from` atteint `amount`, ou nil si ce n'est pas avant `until`.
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

    /// Découpe un intervalle aux changements d'heure locale.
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
