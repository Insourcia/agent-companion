import Foundation

/// Hibernation memory budget (gaps 89 and 93): live sessions may take up a share of RAM.
/// Under the budget, nothing is put to sleep before `maxIdleHours`; above it, the most idle first. Here, in
/// AgtCore, so that the app shows the same delays the daemon applies.
public struct HibernationLevel: Sendable, Equatable {
    /// Share of RAM, as a percentage (10 to 50, in steps of 5 in the app).
    public let percent: Int
    public init(percent: Int) { self.percent = min(60, max(5, percent)) }

    /// `thrifty`, `balanced`, `wide` (the three rules from before the gauge), or `budget-NN`. The French names
    /// stored before v27 (`econome`, `equilibre`, `large`) are still read.
    public init?(rawValue: String) {
        switch rawValue {
        case "thrifty", "econome": self.init(percent: 15)
        case "balanced", "equilibre": self.init(percent: 25)
        case "wide", "large": self.init(percent: 40)
        default:
            guard rawValue.hasPrefix("budget-"), let n = Int(rawValue.dropFirst(7)) else { return nil }
            self.init(percent: n)
        }
    }
    /// The three old rules keep a name of their own.
    public var rawValue: String {
        switch percent { case 15: "thrifty"; case 25: "balanced"; case 40: "wide"; default: "budget-\(percent)" }
    }
    /// The `hours` rule (fixed delays, no memory budget).
    public static let hoursPolicy = "hours"

    /// A `hibernation.policy` value typed by hand: `hours` or a budget, French names from before v27 included.
    public static func policy(_ s: String) -> String {
        if s == hoursPolicy || s == "heures" { return hoursPolicy }
        return HibernationLevel(rawValue: s)?.rawValue ?? s
    }
    public static let frugal = HibernationLevel(percent: 15)
    public static let balanced = HibernationLevel(percent: 25)
    public static let large = HibernationLevel(percent: 40)

    public var fraction: Double { Double(percent) / 100 }

    /// Minimum idle delay, from the closest step below. Steps 15, 25 and 40 %
    /// give the values of the three earlier rules (1 h, 2 h, 4 h).
    public var minIdleHours: Double { Self.step(percent, [10: 1, 15: 1, 20: 1.5, 25: 2, 30: 2.5, 35: 3, 40: 4, 45: 5, 50: 6]) }

    /// Beyond this, a session is put to sleep even under the budget (nil: never, from 40 % up).
    public var maxIdleHours: Double? {
        percent >= 40 ? nil : Self.step(percent, [10: 12, 15: 24, 20: 72, 25: 168, 30: 336, 35: 720])
    }

    static func step(_ p: Int, _ table: [Int: Double]) -> Double {
        let keys = table.keys.sorted()
        let k = keys.last { $0 <= p } ?? keys[0]
        return table[k]!
    }
}

