import AgtCore
import Foundation

/// Engine task types (spec §7.2).
public enum TaskType: String, CaseIterable, Codable, Sendable {
    case title, journal, retrospective, report, cleanup, duplicates, export, search

    /// A type typed by hand (CLI, socket): the raw value, or one of the French names used before v27, or `dedup`.
    public init?(parsing s: String) {
        let legacy = ["titre": "title", "rapport": "report", "nettoyage": "cleanup", "doublons": "duplicates", "recherche": "search", "dedup": "duplicates"]
        self.init(rawValue: legacy[s] ?? s)
    }

    public var label: String {
        switch self {
        case .title: return L("Title")
        case .journal: return L("Journal and open items")
        case .retrospective: return L("Retrospective")
        case .report: return L("Multi-session report")
        case .cleanup: return L("Cleanup")
        case .duplicates: return L("Duplicates")
        case .export: return L("Drafting a send")
        case .search: return L("Model search")
        }
    }

    /// Tasks started by the user: they go before background tasks (§7.3, point 5).
    public var isOnDemand: Bool { self != .journal && self != .title }
}

/// Providers (§7.1). The ids also serve as the Keychain account.
public enum ProviderKind: String, CaseIterable, Codable, Sendable {
    case openrouter
    case claudeCLI = "claude-p"
    case anthropic
    case openaiCompat = "openai"

    public var label: String {
        switch self {
        case .openrouter: return "OpenRouter"
        case .claudeCLI: return "claude -p"
        case .anthropic: return L("Anthropic API")
        case .openaiCompat: return L("OpenAI compatible")
        }
    }
    /// Is a key required? (`claude -p` uses the profile's subscription; Ollama can do without.)
    public var needsKey: Bool { self == .openrouter || self == .anthropic }
}

/// A link of the fallback chain: provider, model, profile (for `claude -p`).
public struct ChainLink: Codable, Hashable, Sendable {
    public var provider: String
    public var model: String
    public var profile: String?
    public init(provider: String, model: String, profile: String? = nil) {
        self.provider = provider; self.model = model; self.profile = profile
    }
    public var kind: ProviderKind? { ProviderKind(rawValue: provider) }
    public var label: String { "\(kind?.label ?? provider) · \(model)\(profile.map { " · \($0)" } ?? "")" }
}

/// Setting for a task type (`routing` table).
public struct Route: Codable, Sendable, Equatable {
    public var taskType: TaskType
    public var chain: [ChainLink]
    /// Estimated ceiling (input + output): beyond it, the link is skipped (§7.3, point 3).
    public var maxTokens: Int?
    public var maxCostUSD: Double?
    /// Parameters: `max_input_chars`, `max_output_tokens`, and for the log `every_messages`, `idle_minutes`.
    public var params: [String: JSONValue]

    public init(taskType: TaskType, chain: [ChainLink], maxTokens: Int? = nil, maxCostUSD: Double? = nil, params: [String: JSONValue] = [:]) {
        self.taskType = taskType; self.chain = chain; self.maxTokens = maxTokens; self.maxCostUSD = maxCostUSD; self.params = params
    }

    public var maxInputChars: Int { Int(params["max_input_chars"]?.intValue ?? 400_000) }
    public var maxOutputTokens: Int { Int(params["max_output_tokens"]?.intValue ?? 8_000) }
}

public enum Defaults {
    /// Cheap model for the log (§7.2); the one `cc-notion-logger` uses today.
    public static let cheapModel = "deepseek/deepseek-v4-flash-0731"

    /// A provider's link for a task type: light model for titles, logs and exports, strong one
    /// for analyses. OpenAI-compatible: no model known in advance, it is typed in a string by hand.
    public static func link(_ kind: ProviderKind, for t: TaskType) -> ChainLink? {
        let light = [TaskType.title, .journal, .export, .search].contains(t)
        switch kind {
        case .openrouter: return ChainLink(provider: kind.rawValue, model: cheapModel)
        case .claudeCLI: return ChainLink(provider: kind.rawValue, model: light ? "haiku" : "sonnet")
        case .anthropic: return ChainLink(provider: kind.rawValue, model: light ? "claude-haiku-5-5" : "claude-sonnet-5-5")
        case .openaiCompat: return nil
        }
    }

    /// Default routing. The `claude -p` profile is empty: the engine takes the most recently used active profile.
    public static func route(_ t: TaskType) -> Route {
        let cheap = ChainLink(provider: ProviderKind.openrouter.rawValue, model: cheapModel)
        let claudeHaiku = ChainLink(provider: ProviderKind.claudeCLI.rawValue, model: "haiku")
        let claudeDeep = ChainLink(provider: ProviderKind.claudeCLI.rawValue, model: "sonnet")
        switch t {
        case .title:
            return Route(taskType: t, chain: [cheap, claudeHaiku], maxTokens: 60_000, maxCostUSD: 0.05,
                         params: ["max_input_chars": 40_000, "max_output_tokens": 400, "reasoning": false])
        case .journal:
            return Route(taskType: t, chain: [cheap, claudeHaiku], maxTokens: 120_000, maxCostUSD: 0.10,
                         params: ["max_input_chars": 80_000, "max_output_tokens": 4_000, "every_messages": 20, "idle_minutes": 15, "reasoning": false])
        case .export:
            return Route(taskType: t, chain: [cheap, claudeHaiku], maxTokens: 120_000, maxCostUSD: 0.10,
                         params: ["max_input_chars": 120_000, "max_output_tokens": 3_000, "reasoning": false])
        case .search:
            // Two short calls per search (queries, then sorting of about thirty summaries): the user waits for the answer.
            return Route(taskType: t, chain: [cheap, claudeHaiku], maxTokens: 60_000, maxCostUSD: 0.10,
                         params: ["max_input_chars": 60_000, "max_output_tokens": 1_500, "reasoning": false])
        case .retrospective:
            return Route(taskType: t, chain: [claudeDeep, cheap], maxTokens: 400_000, maxCostUSD: 2.0,
                         params: ["max_input_chars": 600_000, "max_output_tokens": 12_000])
        case .report, .cleanup, .duplicates:
            return Route(taskType: t, chain: [claudeDeep, cheap], maxTokens: 400_000, maxCostUSD: 2.0,
                         params: ["max_input_chars": 400_000, "max_output_tokens": 12_000])
        }
    }
}

/// Global provider preferences (Settings › LLM Engine): trial order and disabled providers.
/// When absent, each task type keeps its default chain.
public struct ProviderPrefs: Codable, Sendable, Equatable {
    public var order: [String]
    public var off: [String]
    public init(order: [String], off: [String] = []) { self.order = order; self.off = off }

    public static let defaultOrder = ProviderKind.allCases.map(\.rawValue)

    /// The full order: known providers missing from `order` come after, in the default order.
    public var fullOrder: [String] {
        let known = order.filter { ProviderKind(rawValue: $0) != nil }
        return known + Self.defaultOrder.filter { !known.contains($0) }
    }

    /// Chain of a task type under these preferences. A disabled provider is never called. A hand-written chain
    /// keeps its order; a default chain follows the chosen order, with the task type's model
    /// (`Defaults.link` for a provider it did not have).
    public func apply(to chain: [ChainLink], task t: TaskType, custom: Bool) -> [ChainLink] {
        let kept = chain.filter { !off.contains($0.provider) }
        guard !custom else { return kept }
        return fullOrder.filter { !off.contains($0) }.flatMap { p -> [ChainLink] in
            let mine = kept.filter { $0.provider == p }
            if !mine.isEmpty { return mine }
            return ProviderKind(rawValue: p).flatMap { Defaults.link($0, for: t) }.map { [$0] } ?? []
        }
    }
}

/// Failure of a link: the reason is kept in `llm_runs.failure_reason`, with no session text.
public struct LLMFailure: Error, CustomStringConvertible, Sendable {
    public enum Kind: String, Sendable { case network, key, refusal, quota, rateLimit, response, configuration, policy, cancelled }
    public var kind: Kind
    public var message: String
    public init(_ kind: Kind, _ message: String) { self.kind = kind; self.message = message }
    public var description: String { message }
}

public struct LLMRequest: Sendable {
    public var system: String
    public var user: String
    public var maxOutputTokens: Int
    public var wantsJSON: Bool
    /// Model reasoning (OpenRouter, OpenAI): turned off for short tasks, where it exhausted `max_tokens`
    /// before the answer (`reasoning` route parameter).
    public var reasoning = true
    /// Stop requested during the call (model-assisted search): the provider kills its process.
    public var cancel: LLMCancel?
}

public struct LLMResponse: Sendable {
    public var text: String
    public var tokensIn: Int
    public var tokensOut: Int
    public var costUSD: Double?
    public var model: String
}

/// Public Anthropic API pricing, in dollars per million tokens (input, output).
/// Table version: checked on 2026-11-03; an unknown row gives a NULL cost.
public enum AnthropicPricing {
    public static let version = "2026-11-03"
    public static let table: [String: (Double, Double)] = [
        "claude-fable-5-2": (8, 40), "claude-fable-5-1": (10, 50), "claude-fable-5": (10, 50),
        "claude-opus-5-5": (4, 20), "claude-opus-5": (5, 25), "claude-opus-4-8": (5, 25),
        "claude-opus-4-7": (5, 25), "claude-opus-4-6": (5, 25),
        "claude-sonnet-5-5": (2, 10), "claude-sonnet-5": (2, 10), "claude-sonnet-4-6": (3, 15),
        "claude-haiku-5-5": (0.10, 0.50), "claude-haiku-4-5": (1, 5),
    ]
    public static func cost(model: String, tokensIn: Int, tokensOut: Int) -> Double? {
        guard let p = table[model] else { return nil }
        return (Double(tokensIn) * p.0 + Double(tokensOut) * p.1) / 1_000_000
    }
}

/// Rough token estimate for a text (≈ 3.5 characters per token for French mixed with code).
public func estimateTokens(_ s: String) -> Int { Int(Double(s.utf8.count) / 3.5) + 1 }
