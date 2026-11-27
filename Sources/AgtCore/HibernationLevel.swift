import Foundation

/// Budget mémoire de l'hibernation (écarts 89 et 93) : les sessions vivantes peuvent occuper une part de la RAM.
/// Sous le budget, rien n'est endormi avant `maxIdleHours` ; au-dessus, les plus inactives d'abord. Ici, dans
/// AgtCore, pour que l'app affiche les mêmes délais que ceux que le démon applique.
public struct HibernationLevel: Sendable, Equatable {
    /// Part de la RAM, en pourcentage (10 à 50, par crans de 5 dans l'app).
    public let percent: Int
    public init(percent: Int) { self.percent = min(60, max(5, percent)) }

    /// `econome`, `equilibre`, `large` (les trois règles d'avant la jauge, gardées telles quelles), ou `budget-NN`.
    public init?(rawValue: String) {
        switch rawValue {
        case "econome": self.init(percent: 15)
        case "equilibre": self.init(percent: 25)
        case "large": self.init(percent: 40)
        default:
            guard rawValue.hasPrefix("budget-"), let n = Int(rawValue.dropFirst(7)) else { return nil }
            self.init(percent: n)
        }
    }
    /// Les trois anciennes règles gardent leur nom, pour qu'un réglage enregistré reste lisible.
    public var rawValue: String {
        switch percent { case 15: "econome"; case 25: "equilibre"; case 40: "large"; default: "budget-\(percent)" }
    }
    public static let econome = HibernationLevel(percent: 15)
    public static let equilibre = HibernationLevel(percent: 25)
    public static let large = HibernationLevel(percent: 40)

    public var fraction: Double { Double(percent) / 100 }

    /// Délai minimal d'inactivité, d'après le cran le plus proche par en dessous. Les crans 15, 25 et 40 %
    /// rendent les valeurs des trois règles d'avant (1 h, 2 h, 4 h).
    public var minIdleHours: Double { Self.step(percent, [10: 1, 15: 1, 20: 1.5, 25: 2, 30: 2.5, 35: 3, 40: 4, 45: 5, 50: 6]) }

    /// Au-delà, une session est endormie même sous le budget (nil : jamais, à partir de 40 %).
    public var maxIdleHours: Double? {
        percent >= 40 ? nil : Self.step(percent, [10: 12, 15: 24, 20: 72, 25: 168, 30: 336, 35: 720])
    }

    static func step(_ p: Int, _ table: [Int: Double]) -> Double {
        let keys = table.keys.sorted()
        let k = keys.last { $0 <= p } ?? keys[0]
        return table[k]!
    }
}

