import AgtCore
import Foundation

/// What the next message of a session costs at API prices, depending on whether its prompt cache is still warm.
public extension PromptCache {
    /// Prompt part only (the reply's output is the same either way). `nil` for a model with no known price.
    var warmCost: Double? {
        ApiPricing.price(model, promptTokens: contextTokens).map { Double(contextTokens) * $0.cacheRead / 1_000_000 }
    }

    /// The prompt written again to the cache, at the same lifetime as before. Also what waking the session costs:
    /// `claude --resume` sends the whole conversation again.
    var coldCost: Double? {
        ApiPricing.price(model, promptTokens: contextTokens).map {
            Double(contextTokens) * (isLong ? $0.cacheWrite1h : $0.cacheWrite5m) / 1_000_000
        }
    }

    func nextMessageCost(at now: Date = Date()) -> Double? { isWarm(at: now) ? warmCost : coldCost }
}
