import AgtCore
import AgtLive
import Foundation

/// Pression mémoire continue, de 0 à 1, pour l'hibernation adaptative (écart 93).
///
/// La source est la mémoire libre selon macOS (`kern.memorystatus_level`, le pourcentage qu'affiche
/// `memory_pressure`) : à 0 au-dessus du seuil de calme de la réactivité choisie, à 1 sous son seuil plein,
/// linéaire entre les deux. Une alerte de macOS la porte à 0,5 au moins, une alerte critique à 1.
/// La valeur retenue est la moyenne des relevés des 5 dernières minutes, pour qu'un pic passager (une
/// compilation) ne fasse rien endormir ; une alerte critique compte tout de suite.
public enum MemoryPressure {
    public enum Sensitivity: String, CaseIterable, Codable, Sendable {
        case douce, normale, forte
        /// Mémoire libre (%) au-dessus de laquelle la pression est nulle.
        public var calm: Double { switch self { case .douce: 35; case .normale: 50; case .forte: 65 } }
        /// Mémoire libre (%) sous laquelle la pression est pleine.
        public var full: Double { switch self { case .douce: 10; case .normale: 15; case .forte: 25 } }
    }

    /// Pression d'un relevé.
    public static func instant(freePct: Int?, level: Int, sensitivity: Sensitivity) -> Double {
        if level >= 4 { return 1 }
        var p = 0.0
        if let f = freePct { p = (sensitivity.calm - Double(f)) / (sensitivity.calm - sensitivity.full) }
        p = min(1, max(0, p))
        return level >= 2 ? max(p, 0.5) : p
    }

    /// Effet d'une pression `p` sur une passe. Au calme (p = 0), les réglages tels quels ; sous pression pleine :
    /// le délai d'inactivité descend à `floorMinutes` (de façon géométrique : 2 h → 1 h 05 → 30 min), le budget
    /// à 40 % du sien, les sessions récentes protégées à `keepFloor`, l'intervalle des passes à 20 % (2 min au moins).
    public struct Effect: Codable, Sendable, Equatable {
        public var thresholdHours: Double
        public var budgetFactor: Double
        public var keepRecent: Int
        public var intervalMinutes: Double
    }

    public static func effect(pressure p: Double, calmHours: Double, floorMinutes: Double, keepRecent: Int, keepFloor: Int,
                              intervalMinutes: Double) -> Effect {
        let p = min(1, max(0, p))
        let floorHours = max(0.25, min(floorMinutes / 60, calmHours))
        let threshold = calmHours * pow(floorHours / calmHours, p)
        let keep = keepRecent - Int((Double(max(0, keepRecent - keepFloor)) * p).rounded())
        return Effect(thresholdHours: threshold, budgetFactor: 1 - 0.6 * p, keepRecent: keep,
                      intervalMinutes: max(2, intervalMinutes * (1 - 0.8 * p)))
    }

    /// Relevés de la dernière fenêtre, gardés par le démon (rien n'est écrit : la vue Performance a les siens).
    public final class Gauge: @unchecked Sendable {
        public struct Sample: Codable, Sendable {
            public var at: Int64
            public var freePct: Int?
            public var level: Int
        }
        public static let window: Int64 = 5 * 60_000
        private var samples: [Sample] = []
        private let lock = NSLock()
        /// Lecture de macOS, remplaçable dans les tests.
        public var reader: () -> (freePct: Int?, level: Int) = { SystemStats.pressure() }

        public init() {}

        @discardableResult
        public func sample(now: Int64 = nowMs()) -> Sample {
            let r = reader()
            let s = Sample(at: now, freePct: r.freePct, level: r.level)
            lock.lock(); defer { lock.unlock() }
            samples.append(s)
            samples.removeAll { $0.at < now - Self.window }
            return s
        }

        /// Pression lissée et dernier relevé. Sans relevé dans la fenêtre, en prend un.
        public func reading(_ sensitivity: Sensitivity, now: Int64 = nowMs()) -> (pressure: Double, latest: Sample) {
            lock.lock()
            var recent = samples.filter { $0.at >= now - Self.window }
            lock.unlock()
            if recent.isEmpty { recent = [sample(now: now)] }
            let latest = recent.max { $0.at < $1.at }!
            if latest.level >= 4 { return (1, latest) }
            let mean = recent.reduce(0) { $0 + instant(freePct: $1.freePct, level: $1.level, sensitivity: sensitivity) } / Double(recent.count)
            return (mean, latest)
        }
    }
}
