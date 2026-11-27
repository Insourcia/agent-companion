// Porté d'Agent Burn (MIT, voir THIRD_PARTY_NOTICES.md) : `Forecast` et les aides des courbes de
// apps/macos/Sources/AgentBurn/Usage.swift, le verdict et le rythme de ClaudeAccountView.swift.
// Réécrit en français ; la mécanique (projection, rythme régulier, segments d'avance et de retard) est la même.
import AgtCore
import Foundation

/// Un relevé tel que la courbe le trace : ce qui reste, en pour cent.
public struct QuotaSample: Equatable, Sendable {
    public var date: Date
    public var remaining: Double
    public init(date: Date, remaining: Double) { self.date = date; self.remaining = remaining }
}

/// Une fenêtre de quota à l'instant du relevé : ce qui reste, l'écart au rythme régulier et la projection
/// jusqu'à la réinitialisation. La philosophie d'Agent Burn : on montre ce qui **reste**, pas ce qui est consommé.
public struct QuotaForecast: Equatable, Sendable {
    public var window: String
    public var used: Double
    public var observedAt: Date
    public var reset: Date
    public var duration: TimeInterval
    /// Remise à zéro anticipée (geste d'Anthropic : la date de réinitialisation ne bouge pas) ; le cycle repart de là.
    public var cycleStart: Date?
    /// Rythme mesuré sur les jours passés. Sans lui (moins d'une journée de relevés, fenêtre de 5 h), la projection
    /// prolonge la moyenne du cycle en cours.
    public var rhythm: QuotaRhythm?

    /// 5 h pour la session, une semaine pour la limite hebdomadaire et les limites par modèle.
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

    /// Sans heure de réinitialisation (fenêtre pas encore ouverte), il n'y a rien à projeter. `cycleStart` et
    /// `rhythm` viennent du démon (`quota.status`), qui les calcule sur les relevés gardés en base.
    public init?(window: String, utilization: Double, resetsAt: Int64?, readAt: Int64, cycleStart: Int64? = nil, rhythm: [Double]? = nil) {
        guard let r = resetsAt else { return nil }
        self.init(window: window, used: utilization, observedAt: Date(ms: readAt), reset: Date(ms: r),
                  cycleStart: cycleStart.map { Date(ms: $0) }, rhythm: rhythm.flatMap { $0.count == 24 ? QuotaRhythm(perHour: $0) : nil })
    }

    public var remaining: Double { max(0, min(100, 100 - used)) }
    /// Ouverture nominale de la fenêtre : la réinitialisation moins sa durée.
    public var start: Date { reset.addingTimeInterval(-duration) }
    /// Début du cycle en cours : l'ouverture de la fenêtre, ou la remise à zéro anticipée.
    public var cycleOpen: Date { cycleStart.map { min(max($0, start), reset) } ?? start }
    var span: TimeInterval { max(1, reset.timeIntervalSince(cycleOpen)) }
    /// Part écoulée du cycle au moment du relevé, de 0 à 1.
    public var elapsed: Double { max(0, min(1, observedAt.timeIntervalSince(cycleOpen) / span)) }
    /// Consommation projetée à la réinitialisation (peut dépasser 100) : au rythme mesuré heure par heure, ou à
    /// défaut à la moyenne du cycle en cours.
    public var projectedUse: Double? {
        if let rhythm { return used + rhythm.use(from: observedAt, to: reset) }
        guard elapsed > 0, used > 0 else { return nil }
        return used / elapsed
    }
    /// Heure où le quota s'épuise à ce rythme, ou la réinitialisation s'il tient.
    public var projectedEnd: Date {
        guard let p = projectedUse, p > 100 else { return reset }
        if let rhythm { return rhythm.date(reaching: remaining, from: observedAt, until: reset) ?? reset }
        return cycleOpen.addingTimeInterval(span * 100 / p)
    }
    public var projectedRemaining: Double { max(0, 100 - (projectedUse ?? 0)) }
    public var runsOut: Bool { remaining <= 0 || projectedEnd < reset }
    /// Le relevé est récent (le démon relève toutes les 5 min) et la fenêtre n'est pas close.
    public func isFresh(at now: Date) -> Bool {
        let age = now.timeIntervalSince(observedAt)
        return age >= -60 && age <= 15 * 60 && now < reset
    }

    /// Ce qu'il resterait à rythme régulier : 100 % à l'ouverture du cycle, 0 % à la réinitialisation. Avant une
    /// remise à zéro anticipée, le rythme régulier de la fenêtre nominale.
    public func idealRemaining(at date: Date) -> Double {
        if date < cycleOpen { return nominalIdealRemaining(at: date) }
        return max(0, min(100, 100 * (1 - date.timeIntervalSince(cycleOpen) / span)))
    }

    /// Rythme régulier de la fenêtre nominale, de son ouverture à sa réinitialisation.
    public func nominalIdealRemaining(at date: Date) -> Double {
        max(0, min(100, 100 * (1 - date.timeIntervalSince(start) / duration)))
    }

    /// Ce qui reste moins le rythme régulier, en points : positif en avance, négatif en retard.
    public var paceDelta: Double { remaining - idealRemaining(at: observedAt) }
    public var behindPace: Bool { paceDelta < -0.05 }

    /// Ce qui resterait à une date, sur la droite qui va du relevé à l'épuisement ou à la réinitialisation projetés.
    /// La droite garde la fin calculée au rythme mesuré (heure d'épuisement, reste à la réinitialisation) sans en
    /// tracer les paliers de nuit : ils n'apprenaient rien de plus.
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

// MARK: - Courbe jusqu'à la réinitialisation

public enum QuotaCurve {
    /// Relevés du cycle en cours, prêts à tracer : on garde ceux de cette fenêtre (même réinitialisation, à une heure
    /// près : l'endpoint la donne à la milliseconde près, avec du bruit) depuis l'ouverture du cycle, on repart de
    /// zéro après une remontée (réinitialisation ou correction), et on ancre la courbe à 100 % à l'ouverture du cycle.
    public static func samples(_ readings: [QuotaReading], forecast f: QuotaForecast) -> [QuotaSample] {
        let since = f.cycleOpen.addingTimeInterval(-60)
        return anchored(cycle(window(readings, forecast: f).filter { $0.date >= since }), at: f.cycleOpen)
    }

    /// Ce que la fenêtre a consommé avant une remise à zéro anticipée, tracé en retrait ; vide sans remise.
    public static func earlier(_ readings: [QuotaReading], forecast f: QuotaForecast) -> [QuotaSample] {
        guard f.cycleStart != nil, f.cycleOpen > f.start else { return [] }
        let before = cycle(window(readings, forecast: f).filter { $0.date <= f.cycleOpen })
        return before.isEmpty ? [] : anchored(before, at: f.start)
    }

    /// Remise à zéro anticipée : dans la fenêtre en cours (même réinitialisation annoncée), une remontée de plus d'un
    /// point jusqu'à 90 % restants au moins. Rend l'heure du dernier relevé d'avant, d'où repart le cycle.
    public static func earlyReset(_ readings: [QuotaReading], forecast f: QuotaForecast) -> Date? {
        let s = window(readings, forecast: f)
        var found: Date?
        for (a, b) in zip(s, s.dropFirst()) where b.remaining >= 90 && b.remaining > a.remaining + 1 { found = a.date }
        return found
    }

    /// Relevés de la fenêtre nominale jusqu'au relevé de la prévision, triés.
    static func window(_ readings: [QuotaReading], forecast f: QuotaForecast) -> [QuotaSample] {
        let since = f.start.addingTimeInterval(-60)
        return readings.compactMap { r -> QuotaSample? in
            let at = Date(ms: r.readAt)
            guard at >= since, at <= f.observedAt.addingTimeInterval(60) else { return nil }
            if let rs = r.resetsAt, abs(Date(ms: rs).timeIntervalSince(f.reset)) > 3_600 { return nil }
            return QuotaSample(date: at, remaining: max(0, min(100, 100 - r.utilization)))
        }.sorted { $0.date < $1.date }
    }

    /// Une remontée de plus d'un point signale une réinitialisation ou une correction : on ne garde que la suite.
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

    /// Points de la courbe : un point à chaque changement du relevé, reliés en courbe monotone par la vue. L'endpoint
    /// donne un pourcentage entier : tracé tel quel, le relevé descendait en marches. Un long palier (plus de
    /// `idleGap` sans changement : une nuit, une pause) reste plat jusqu'à son dernier relevé, pour que la courbe
    /// ne descende pas pendant qu'on ne consomme rien.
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

    /// Segments du relevé en avance (vert) ou en retard (rouge) sur le rythme régulier, coupés là où ils le croisent.
    public static func deltaSegments(_ samples: [QuotaSample], forecast f: QuotaForecast) -> [DeltaSegment] {
        var points: [DeltaPoint] = []
        for s in samples.sorted(by: { $0.date < $1.date }) {
            let p = DeltaPoint(date: s.date, recorded: s.remaining, ideal: f.idealRemaining(at: s.date))
            if let q = points.last, q.delta * p.delta < 0 {
                // Rythme et relevé sont linéaires entre deux points : le croisement est exact.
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

    /// Valeur relevée à une date, interpolée entre deux relevés.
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

    /// Lecture du curseur : relevé avant le dernier relevé, projection après ; écart au rythme régulier.
    public struct Reading: Equatable, Sendable {
        public var value: Double?
        public var ideal: Double
        public var projected: Bool
        public var paceDelta: Double? { value.map { $0 - ideal } }
    }

    /// Avant une remise à zéro anticipée, le curseur lit la courbe d'avant (`earlier`).
    public static func reading(at date: Date, _ samples: [QuotaSample], earlier: [QuotaSample] = [], forecast f: QuotaForecast) -> Reading {
        let projected = date > f.observedAt
        let recorded = date < f.cycleOpen && !earlier.isEmpty ? recorded(at: date, earlier) : recorded(at: date, samples)
        return Reading(value: projected ? f.forecastRemaining(at: date) ?? recorded : recorded,
                       ideal: f.idealRemaining(at: date), projected: projected)
    }

    /// Repères verticaux : chaque heure pour la session, chaque jour pour la semaine.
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

    /// Où poser l'étiquette « rythme régulier » : devant le relevé, avant un éventuel épuisement, ou derrière lui
    /// quand il reste trop peu de fenêtre.
    public static func paceLabelDate(_ f: QuotaForecast) -> Date {
        let end = f.projectedEnd.timeIntervalSince(f.cycleOpen) / f.span
        let fraction = end - f.elapsed >= 0.25 ? f.elapsed + (end - f.elapsed) * 0.5 : f.elapsed * 0.5
        return f.cycleOpen.addingTimeInterval(f.span * fraction)
    }
}

// MARK: - Verdict

/// La phrase qui dit si les limites tiennent jusqu'à leur réinitialisation.
public struct QuotaVerdict: Equatable, Sendable {
    public var atRisk: Bool
    public var headline: String
    public var detail: String
}

public enum QuotaText {
    /// « 90 % », « 96,5 % » ; « 90% », « 96.5% » en anglais.
    public static func percent(_ v: Double) -> String { L(format: "%@ %%", number(v)) }

    /// Nombre à une décimale au plus, avec le séparateur de la langue de l'interface.
    public static func number(_ v: Double) -> String {
        v.formatted(.number.precision(.fractionLength(0...1)).locale(Lang.locale))
    }

    /// « 2 h 22 », « 45 min », « 1 j 4 h ».
    public static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int(max(0, seconds) / 60)
        let days = minutes / 1_440, hours = minutes % 1_440 / 60
        if days > 0 { return hours > 0 ? L(format: "%lld j %lld h", days, hours) : L(format: "%lld j", days) }
        if hours > 0 { return String(format: "%d h %02d", hours, minutes % 60) }
        return L(format: "%lld min", minutes)
    }

    /// Le motif est écrit pour le français ; en anglais il sert de gabarit, que macOS remet dans l'ordre
    /// de la langue (« mer. 18 » devient « Wed 18 », « 18 nov. » devient « Nov 18 »).
    public static func format(_ d: Date, _ pattern: String) -> String {
        let f = DateFormatter()
        f.locale = Lang.locale
        if Lang.rendered == "fr" { f.dateFormat = pattern } else { f.setLocalizedDateFormatFromTemplate(pattern) }
        return f.string(from: d)
    }

    /// Étiquettes des bords de la courbe : l'heure pour la session, le jour à l'ouverture et le jour avec l'heure
    /// à la réinitialisation pour la semaine.
    public static func edge(_ d: Date, isStart: Bool, forecast f: QuotaForecast) -> String {
        if f.duration <= 86_400 { return format(d, "HH:mm") }
        return format(d, isStart ? "EEE d" : "EEE d HH:mm")
    }

    public static func runOut(_ f: QuotaForecast) -> String {
        f.duration <= 86_400 ? format(f.projectedEnd, "HH:mm") : format(f.projectedEnd, "EEE HH:mm")
    }

    /// « +10 pts d'avance », « −18 pts de retard », « Au rythme ».
    public static func pace(_ delta: Double) -> String {
        if abs(delta) < 0.05 { return L("Au rythme") }
        let m = number(abs(delta))
        return delta > 0 ? L(format: "+%@ pts d'avance", m) : L(format: "−%@ pts de retard", m)
    }

    /// Vendredi 09:00, ou 14:30 si c'est aujourd'hui.
    public static func resetDate(_ d: Date, now: Date = Date()) -> String {
        Calendar.current.isDate(d, inSameDayAs: now) ? format(d, "HH:mm") : format(d, "EEEE d MMMM HH:mm")
    }
}

public enum QuotaVerdicts {
    /// La session passe d'abord : c'est elle qui bloque le plus tôt.
    public static func verdict(session: QuotaForecast?, weekly: QuotaForecast?, now: Date) -> QuotaVerdict? {
        if let s = session, let v = runOut(s, emptiesAt: { L(format: "La session s'épuise vers %@.", $0) },
                                           reached: L("Session épuisée."), now: now) { return v }
        if let w = weekly, let v = runOut(w, emptiesAt: { L(format: "La limite hebdomadaire s'épuise vers %@.", $0) },
                                          reached: L("Limite hebdomadaire atteinte."), now: now) { return v }
        guard session != nil || weekly != nil else { return nil }
        return QuotaVerdict(atRisk: false, headline: L("Dans les temps."),
                            detail: session != nil && weekly != nil
                                ? L("À ce rythme, les deux limites tiennent jusqu'à leur réinitialisation.")
                                : L("À ce rythme, la limite tient jusqu'à sa réinitialisation."))
    }

    static func runOut(_ f: QuotaForecast, emptiesAt: (String) -> String, reached: String, now: Date) -> QuotaVerdict? {
        let reset = QuotaText.edge(f.reset, isStart: false, forecast: f)
        if f.remaining <= 0 {
            return QuotaVerdict(atRisk: true, headline: reached, detail: L(format: "Réinitialisation %@.", reset))
        }
        guard f.projectedEnd < f.reset else { return nil }
        let empty = QuotaText.edge(f.projectedEnd, isStart: false, forecast: f)
        let left = max(60, f.reset.timeIntervalSince(max(now, f.observedAt)))
        let detail = f.duration <= 86_400
            ? L(format: "Ralentis à %@/h pour tenir jusqu'à la réinitialisation de %@.", QuotaText.percent(f.remaining / (left / 3_600)), reset)
            : L(format: "Reste sous %@/jour pour tenir jusqu'à la réinitialisation de %@.", QuotaText.percent(f.remaining / (left / 86_400)), reset)
        return QuotaVerdict(atRisk: true, headline: emptiesAt(empty), detail: detail)
    }
}
