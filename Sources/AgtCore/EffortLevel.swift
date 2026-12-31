import Foundation

public enum EffortLevel {
    /// Claude Code's levels, from the lightest.
    public static let order = ["low", "medium", "high", "xhigh", "max"]
    public static func rank(_ s: String?) -> Int { s.flatMap { order.firstIndex(of: $0) } ?? -1 }

    /// Models that keep the prompt cache when the effort changes: Opus, Sonnet and Haiku from 5.5, Fable from 5.1. With
    /// the others, the next message reads the whole conversation again at full price.
    public static func keepsCache(model: String) -> Bool {
        let p = model.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        for (family, minor) in [("opus", 5), ("sonnet", 5), ("haiku", 5), ("fable", 1)] {
            guard let i = p.firstIndex(of: family), i + 1 < p.count, let major = Int(p[i + 1]) else { continue }
            let m = i + 2 < p.count && p[i + 2].count < 3 ? Int(p[i + 2]) ?? 0 : 0
            return (major, m) >= (5, minor)
        }
        return false
    }
}
