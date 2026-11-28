import AgtCore
import AgtLive
import Foundation

/// Continuous memory pressure, from 0 to 1, for adaptive hibernation (gap 93).
///
/// The source is free memory as reported by macOS (`kern.memorystatus_level`, the percentage shown by
/// `memory_pressure`): 0 above the calm threshold of the chosen responsiveness, 1 below its full threshold,
/// linear in between. A macOS warning raises it to at least 0.5, a critical alert to 1.
/// The value used is the average of the samples of the last 5 minutes, so that a passing spike (a
/// build) puts nothing to sleep; a critical alert counts right away.
public enum MemoryPressure {
    public enum Sensitivity: String, CaseIterable, Codable, Sendable {
        case gentle, normal, strong
        /// A value typed by hand, French names from before v27 included.
        public init?(parsing s: String) {
            self.init(rawValue: ["douce": "gentle", "normale": "normal", "forte": "strong"][s] ?? s)
        }
        /// Free memory (%) above which the pressure is zero.
        public var calm: Double { switch self { case .gentle: 35; case .normal: 50; case .strong: 65 } }
        /// Free memory (%) below which the pressure is full.
        public var full: Double { switch self { case .gentle: 10; case .normal: 15; case .strong: 25 } }
    }

    /// Pressure of one sample.
    public static func instant(freePct: Int?, level: Int, sensitivity: Sensitivity) -> Double {
        if level >= 4 { return 1 }
        var p = 0.0
        if let f = freePct { p = (sensitivity.calm - Double(f)) / (sensitivity.calm - sensitivity.full) }
        p = min(1, max(0, p))
        return level >= 2 ? max(p, 0.5) : p
    }

    /// Effect of a pressure `p` on a pass. When calm (p = 0), the settings as is; under full pressure:
    /// the idle delay goes down to `floorMinutes` (geometrically: 2 h → 1 h 05 → 30 min), the budget
    /// to 40 % of its value, the protected recent sessions to `keepFloor`, the pass interval to 20 % (2 min at least).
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

    /// Samples of the last window, kept by the daemon (nothing is written: the Performance view has its own).
    public final class Gauge: @unchecked Sendable {
        public struct Sample: Codable, Sendable {
            public var at: Int64
            public var freePct: Int?
            public var level: Int
        }
        public static let window: Int64 = 5 * 60_000
        private var samples: [Sample] = []
        private let lock = NSLock()
        /// Reading from macOS, replaceable in tests.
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

        /// Smoothed pressure and last sample. With no sample in the window, takes one.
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
