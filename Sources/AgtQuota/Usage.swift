// Consumption at API pricing, subscription plan and model advice, after Agent Burn (MIT, see
// THIRD_PARTY_NOTICES.md): ClaudeAdvice.swift (advice), adapter/claude/plan.rs and adapter/all/subscription.rs
// (plan and prices). Costs come from transcripts (spec §9), not from Agent Burn's Rust CLI.
import AgtCore
import Foundation
import GRDB

// MARK: - Pricing

/// Public Claude API prices, in dollars per million tokens (checked on 2026-11-22; gap 74).
public struct ModelPrice: Equatable, Sendable {
    public var input, output, cacheWrite5m, cacheWrite1h, cacheRead: Double

    init(_ input: Double, _ output: Double, cacheRead: Double) {
        self.input = input; self.output = output
        cacheWrite5m = input * 1.25; cacheWrite1h = input * 2
        self.cacheRead = cacheRead
    }
}

public enum ApiPricing {
    /// From most specific to most general: the first matching prefix wins.
    static let table: [(String, ModelPrice)] = [
        ("claude-fable-5-2", ModelPrice(8, 40, cacheRead: 0.20)), ("claude-mythos-5-2", ModelPrice(8, 40, cacheRead: 0.20)),
        ("claude-fable-5-1", ModelPrice(10, 50, cacheRead: 0.25)), ("claude-mythos-5-1", ModelPrice(10, 50, cacheRead: 0.25)),
        ("claude-fable-5", ModelPrice(10, 50, cacheRead: 1)), ("claude-mythos-5", ModelPrice(10, 50, cacheRead: 1)),
        ("claude-opus-5-5", ModelPrice(4, 20, cacheRead: 0.20)),
        ("claude-opus-5", ModelPrice(5, 25, cacheRead: 0.50)),
        ("claude-opus-4-8", ModelPrice(5, 25, cacheRead: 0.50)), ("claude-opus-4-7", ModelPrice(5, 25, cacheRead: 0.50)),
        ("claude-opus-4-6", ModelPrice(5, 25, cacheRead: 0.50)), ("claude-opus-4-5", ModelPrice(5, 25, cacheRead: 0.50)),
        ("claude-opus-4", ModelPrice(15, 75, cacheRead: 1.50)),
        ("claude-sonnet-5-5", ModelPrice(2, 10, cacheRead: 0.10)),
        ("claude-sonnet-5", ModelPrice(2, 10, cacheRead: 0.20)),
        ("claude-sonnet-4", ModelPrice(3, 15, cacheRead: 0.30)), ("claude-3-7-sonnet", ModelPrice(3, 15, cacheRead: 0.30)),
        ("claude-haiku-4-5", ModelPrice(1, 5, cacheRead: 0.10)), ("claude-3-5-haiku", ModelPrice(0.8, 4, cacheRead: 0.08)),
    ]
    /// Claude Haiku 5.5 has two price grids depending on prompt size (100,000 tokens or less, or more).
    static let haiku55 = ModelPrice(0.10, 0.50, cacheRead: 0.01)
    static let haiku55Long = ModelPrice(0.50, 2.50, cacheRead: 0.05)
    /// The most recent Sonnet: basis for the "switch to Sonnet" advice.
    public static let newestSonnet = "claude-sonnet-5-5"

    public static func price(_ model: String, promptTokens: Int64 = 0) -> ModelPrice? {
        let m = model.lowercased()
        if m.hasPrefix("claude-haiku-5-5") { return promptTokens > 100_000 ? haiku55Long : haiku55 }
        return table.first { m.hasPrefix($0.0) }?.1
    }

    /// Model family: `opus`, `sonnet`, `haiku`, `fable`, `mythos`, or the name as is.
    public static func family(_ model: String) -> String {
        let m = model.lowercased()
        for f in ["fable", "mythos", "opus", "sonnet", "haiku"] where m.contains(f) { return f }
        return m
    }

    public static func cost(_ p: ModelPrice, input: Int64, output: Int64, cacheWrite5m: Int64, cacheWrite1h: Int64, cacheRead: Int64) -> Double {
        (Double(input) * p.input + Double(output) * p.output + Double(cacheWrite5m) * p.cacheWrite5m
            + Double(cacheWrite1h) * p.cacheWrite1h + Double(cacheRead) * p.cacheRead) / 1_000_000
    }
}

// MARK: - Consumption per profile

/// What a profile consumed, priced at API rates: per model, per day, and what could not be priced.
public struct UsageMix: Equatable, Sendable {
    public struct ModelLine: Equatable, Sendable, Identifiable {
        public var model: String
        public var family: String
        public var cost: Double
        /// The same tokens at the price of the most recent Sonnet.
        public var sonnetEquivalentCost: Double
        public var input, output, cacheWrite, cacheRead: Int64
        public var turns: Int
        public var id: String { model }
        public var tokens: Int64 { input + output + cacheWrite + cacheRead }
    }
    public struct Day: Equatable, Sendable, Identifiable {
        public var day: Date
        public var cost: Double
        public var id: Date { day }
    }
    /// Consumption at one effort level (`low` to `max`), including the thinking share at the output price.
    public struct EffortLine: Equatable, Sendable, Identifiable {
        public var effort: String
        public var cost: Double
        public var thinkingCost: Double
        public var turns: Int
        public var id: String { effort }
        public init(effort: String, cost: Double, thinkingCost: Double, turns: Int) {
            self.effort = effort; self.cost = cost; self.thinkingCost = thinkingCost; self.turns = turns
        }
    }

    public var days: Int
    public var models: [ModelLine]
    public var daily: [Day]
    /// Unpriced responses: model with no known price, or cache not broken down (transcript gone before schema v7).
    public var unpriced: Int
    /// Per effort, from lowest to highest. Responses with no recorded effort (older Claude Code, response indexed
    /// before schema v21 and outside the replayed window) are not included.
    public var efforts: [EffortLine] = []

    /// Order of Claude Code effort levels; an unknown level comes after.
    public static let effortLevels = ["low", "medium", "high", "xhigh", "max"]
    /// Efforts whose thinking costs: those that switching to medium would lower.
    public var highEfforts: [EffortLine] { efforts.filter { ["high", "xhigh", "max"].contains($0.effort) } }
    public var lowEffortCost: Double { efforts.filter { ["low", "medium"].contains($0.effort) }.reduce(0) { $0 + $1.cost } }

    public var totalCost: Double { models.reduce(0) { $0 + $1.cost } }
    public var totalTokens: Int64 { models.reduce(0) { $0 + $1.tokens } }
    /// Opus, Fable and Mythos: the models on which switching to Sonnet would save.
    public var premium: [ModelLine] { models.filter { ["opus", "fable", "mythos"].contains($0.family) } }
    public var premiumCost: Double { premium.reduce(0) { $0 + $1.cost } }
    public var input: Int64 { models.reduce(0) { $0 + $1.input } }
    public var output: Int64 { models.reduce(0) { $0 + $1.output } }
    public var cacheWrite: Int64 { models.reduce(0) { $0 + $1.cacheWrite } }
    public var cacheRead: Int64 { models.reduce(0) { $0 + $1.cacheRead } }
}

/// A profile's responses over a period, grouped by model, prompt size and day, to derive
/// several windows (30 days for subscription savings, 7 for advice) in a single query.
public struct UsageLedger: Sendable {
    struct Group: Sendable {
        var model: String; var long: Bool; var day: Date
        var turns: Int; var input, output, cacheWrite, cacheWrite1h, cacheRead: Int64; var unsplit: Int
        var effort: String? = nil
        var thinking: Int64 = 0
    }
    var groups: [Group]

    /// Profiles of the same account add up: the account is what pays for the subscription.
    public static func load(_ db: Database, profileID: Int64, days: Int = 30, now: Date = Date()) throws -> UsageLedger {
        let since = Calendar.current.date(byAdding: .day, value: -(days - 1), to: Calendar.current.startOfDay(for: now)) ?? now
        let rows = try Row.fetchAll(db, sql: """
            SELECT m.model AS model, (m.tokens_in > 100000) AS long, date(m.ts / 1000, 'unixepoch', 'localtime') AS day, count(*) AS turns,
              sum(CASE WHEN m.cache_read IS NOT NULL THEN m.tokens_in - m.cache_write - m.cache_read ELSE 0 END) AS input,
              sum(CASE WHEN m.cache_read IS NOT NULL THEN coalesce(m.tokens_out, 0) ELSE 0 END) AS output,
              sum(coalesce(m.cache_write, 0)) AS cw, sum(coalesce(m.cache_write_1h, 0)) AS cw1h, sum(coalesce(m.cache_read, 0)) AS cr,
              sum(CASE WHEN m.cache_read IS NULL THEN 1 ELSE 0 END) AS unsplit,
              m.effort AS effort,
              sum(CASE WHEN m.cache_read IS NOT NULL THEN min(coalesce(m.thinking_tokens, 0), coalesce(m.tokens_out, 0)) ELSE 0 END) AS thinking
            FROM messages m JOIN session_copies c ON c.id = m.copy_id
            WHERE c.profile_id IN (SELECT id FROM profiles WHERE id = ?1
                OR (account_uuid IS NOT NULL AND account_uuid = (SELECT account_uuid FROM profiles WHERE id = ?1)))
              AND m.ts >= ?2 AND m.tokens_in IS NOT NULL AND m.model IS NOT NULL AND m.model NOT LIKE '<%'
            GROUP BY m.model, long, day, m.effort
            """, arguments: [profileID, Int64(since.timeIntervalSince1970 * 1000)])
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return UsageLedger(groups: rows.compactMap { r in
            guard let model: String = r["model"], let dayText: String = r["day"], let day = f.date(from: dayText) else { return nil }
            return Group(model: model, long: (r["long"] as Int? ?? 0) == 1, day: day, turns: r["turns"] ?? 0,
                         input: r["input"] ?? 0, output: r["output"] ?? 0, cacheWrite: r["cw"] ?? 0, cacheWrite1h: r["cw1h"] ?? 0,
                         cacheRead: r["cr"] ?? 0, unsplit: r["unsplit"] ?? 0, effort: r["effort"], thinking: r["thinking"] ?? 0)
        })
    }

    /// Cost of a session at API pricing, response by response, subagents included (same computation as the Quotas view).
    /// `unpriced`: responses with no cache breakdown or from a model with no price. `nil` if no response has tokens.
    /// `since`: only responses from this instant on (cost of a participant since a room was opened).
    public static func sessionCost(_ db: Database, sessionID: String, since: Date? = nil, now: Date = Date()) throws -> (cost: Double, unpriced: Int)? {
        let rows = try Row.fetchAll(db, sql: """
            SELECT model, (tokens_in > 100000) AS long, count(*) AS turns,
              sum(CASE WHEN cache_read IS NOT NULL THEN tokens_in - cache_write - cache_read ELSE 0 END) AS input,
              sum(CASE WHEN cache_read IS NOT NULL THEN coalesce(tokens_out, 0) ELSE 0 END) AS output,
              sum(coalesce(cache_write, 0)) AS cw, sum(coalesce(cache_write_1h, 0)) AS cw1h, sum(coalesce(cache_read, 0)) AS cr,
              sum(CASE WHEN cache_read IS NULL THEN 1 ELSE 0 END) AS unsplit
            FROM messages
            WHERE session_id = ? AND ts >= ? AND tokens_in IS NOT NULL AND model IS NOT NULL AND model NOT LIKE '<%'
            GROUP BY model, long
            """, arguments: [sessionID, Int64((since?.timeIntervalSince1970 ?? 0) * 1000)])
        guard !rows.isEmpty else { return nil }
        let today = Calendar.current.startOfDay(for: now)
        let mix = UsageLedger(groups: rows.compactMap { r in
            guard let model: String = r["model"] else { return nil }
            return Group(model: model, long: (r["long"] as Int? ?? 0) == 1, day: today, turns: r["turns"] ?? 0,
                         input: r["input"] ?? 0, output: r["output"] ?? 0, cacheWrite: r["cw"] ?? 0, cacheWrite1h: r["cw1h"] ?? 0,
                         cacheRead: r["cr"] ?? 0, unsplit: r["unsplit"] ?? 0)
        }).mix(days: 1, now: now)
        return (mix.models.reduce(0) { $0 + $1.cost }, mix.unpriced)
    }

    /// The last `days` days, today included.
    public func mix(days: Int, now: Date = Date()) -> UsageMix {
        let cal = Calendar.current
        let since = cal.date(byAdding: .day, value: -(days - 1), to: cal.startOfDay(for: now)) ?? now
        var lines: [String: UsageMix.ModelLine] = [:]
        var efforts: [String: UsageMix.EffortLine] = [:]
        var daily: [Date: Double] = [:]
        var unpriced = 0
        for g in groups where g.day >= since {
            unpriced += g.unsplit
            let split = g.turns - g.unsplit
            guard split > 0, let p = ApiPricing.price(g.model, promptTokens: g.long ? 100_001 : 0) else {
                if ApiPricing.price(g.model) == nil { unpriced += split }
                continue
            }
            let fiveMin = max(0, g.cacheWrite - g.cacheWrite1h)
            let cost = ApiPricing.cost(p, input: g.input, output: g.output, cacheWrite5m: fiveMin, cacheWrite1h: g.cacheWrite1h, cacheRead: g.cacheRead)
            let sp = ApiPricing.price(ApiPricing.newestSonnet)!
            let sonnet = ApiPricing.cost(sp, input: g.input, output: g.output, cacheWrite5m: fiveMin, cacheWrite1h: g.cacheWrite1h, cacheRead: g.cacheRead)
            var l = lines[g.model] ?? UsageMix.ModelLine(model: g.model, family: ApiPricing.family(g.model), cost: 0, sonnetEquivalentCost: 0,
                                                          input: 0, output: 0, cacheWrite: 0, cacheRead: 0, turns: 0)
            l.cost += cost; l.sonnetEquivalentCost += sonnet
            l.input += g.input; l.output += g.output; l.cacheWrite += g.cacheWrite; l.cacheRead += g.cacheRead
            l.turns += split
            lines[g.model] = l
            daily[g.day, default: 0] += cost
            if let level = g.effort, !level.isEmpty {
                var e = efforts[level] ?? UsageMix.EffortLine(effort: level, cost: 0, thinkingCost: 0, turns: 0)
                // Thinking is part of the output: it is billed at the model's output price.
                e.cost += cost; e.thinkingCost += Double(g.thinking) * p.output / 1_000_000; e.turns += split
                efforts[level] = e
            }
        }
        var days_: [UsageMix.Day] = []
        var d = since
        while d <= now {
            days_.append(.init(day: d, cost: daily[d] ?? 0))
            guard let n = cal.date(byAdding: .day, value: 1, to: d) else { break }
            d = n
        }
        func rank(_ e: String) -> Int { UsageMix.effortLevels.firstIndex(of: e) ?? UsageMix.effortLevels.count }
        return UsageMix(days: days, models: lines.values.sorted { $0.cost > $1.cost }, daily: days_, unpriced: unpriced,
                        efforts: efforts.values.sorted { (rank($0.effort), $0.effort) < (rank($1.effort), $1.effort) })
    }
}

// MARK: - Subscription plan

/// The profile's Claude plan, read from Claude Code's account file (`oauthAccount`), read-only.
public struct ClaudePlan: Equatable, Sendable {
    public var name: String
    public var pricePerMonth: Double

    /// `~/.claude` keeps its account in `~/.claude.json`; any other config directory, in `<directory>/.claude.json`.
    public static func accountFile(configDir: String) -> String { ClaudeAccount.file(configDir: configDir) }

    public static func detect(configDir: String) -> ClaudePlan? {
        guard let data = FileManager.default.contents(atPath: accountFile(configDir: configDir)),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = root["oauthAccount"] as? [String: Any] else { return nil }
        // A Pro account has the `default_claude_ai` tier, which names no plan: fall back to the organization type.
        let tier = ["userRateLimitTier", "organizationRateLimitTier", "organizationType"]
            .compactMap { account[$0] as? String }
            .first { $0.lowercased().contains("max") || $0.lowercased().contains("pro") || $0.lowercased().contains("ultra") }
        return tier.flatMap(fromTier)
    }

    /// Since October 30, 2026, Max 20x ($200) is called Ultra and Max 5x ($100) is called Max; account tiers
    /// keep the old names.
    public static func fromTier(_ tier: String) -> ClaudePlan? {
        let t = tier.lowercased()
        if t.contains("20x") || t.contains("ultra") { return ClaudePlan(name: "Ultra", pricePerMonth: 200) }
        if t.contains("max") { return ClaudePlan(name: "Max", pricePerMonth: 100) }
        if t.contains("pro") { return ClaudePlan(name: "Pro", pricePerMonth: 20) }
        return nil
    }
}

// MARK: - Model advice

public struct QuotaAdvice: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable { case switchToSonnet, lowerEffort, leaveScopedModel, headroom, lean }
    public var kind: Kind
    public var headline: String
    public var detail: String
    /// Projection points gained, or remaining headroom: orders the advice.
    public var impact: Double
    public var id: String { kind.rawValue + headline }
}

public enum QuotaAdvisor {
    /// A projection taken so early in the cycle says little about its end, except at the rhythm measured over past days.
    static let minimumElapsed = 0.1
    /// Share of Opus or Fable turns that the advice assumes move to Sonnet.
    static let switchedShare = 0.5
    /// Smallest projection gain, in points, worth an advice.
    static let minimumImpact = 3.0
    /// Share of high-effort thinking that the effort advice assumes is saved by switching to medium.
    static let thinkingSaved = 0.5
    /// Share of past consumption spent on high-effort thinking from which effort advice is given.
    static let highThinkingShare = 0.2

    static func projection(_ f: QuotaForecast) -> Double? { f.rhythm != nil || f.elapsed >= minimumElapsed ? f.projectedUse : nil }

    static func pct(_ v: Double) -> String { QuotaText.percent(v.rounded()) }

    /// At most three pieces of advice, the most useful first. The estimates assume that limits weigh a model
    /// like its API price, which Anthropic does not publish. The effort advice comes from Agent Burn Custom (6c85e2e):
    /// Claude Code records the effort and thinking of each response (schema v21).
    public static func advice(weekly: QuotaForecast?, session: QuotaForecast?, scoped: [QuotaForecast], mix: UsageMix?, now: Date) -> [QuotaAdvice] {
        let weeklyProjection = weekly.flatMap(projection)
        let sessionProjection = session.flatMap { f in f.remaining <= 0 ? max(100, f.projectedUse ?? 100) : projection(f) }
        let pressure = [weeklyProjection, sessionProjection].compactMap { $0 }.filter { $0 >= 100 }.max()
        var out: [QuotaAdvice] = []

        if let pressure, let mix, mix.totalCost > 0 {
            let weeklyBound = (weeklyProjection ?? 0) >= 100
            let total = mix.totalCost
            let premiumShare = mix.premiumCost / total
            let premiumSonnet = mix.premium.reduce(0) { $0 + $1.sonnetEquivalentCost }
            // Opus or Fable make up a large share: half of it is routine work. A small share moves entirely.
            let moved = premiumShare >= 0.3 ? switchedShare : 1
            let after = pressure * (1 - moved * max(0, mix.premiumCost - premiumSonnet) / total)
            if premiumShare >= 0.1, pressure - after >= minimumImpact {
                let names = Set(mix.premium.map { $0.family.capitalized }).sorted().joined(separator: "/")
                // Whole sentences, so that the translation can place each piece.
                let sentence = switch (moved < 1, weeklyBound) {
                case (true, true): L(format: "Running half of those turns on Sonnet would bring the weekly projection from %@ down to about %@.", pct(pressure), pct(after))
                case (true, false): L(format: "Running half of those turns on Sonnet would bring the session projection from %@ down to about %@.", pct(pressure), pct(after))
                case (false, true): L(format: "Running those turns on Sonnet would bring the weekly projection from %@ down to about %@.", pct(pressure), pct(after))
                case (false, false): L(format: "Running those turns on Sonnet would bring the session projection from %@ down to about %@.", pct(pressure), pct(after))
                }
                out.append(QuotaAdvice(kind: .switchToSonnet, headline: L("Move routine work to Sonnet."),
                                       detail: L(format: "%@ accounted for %@ of this profile's usage over the last %lld days.", names, pct(premiumShare * 100), mix.days)
                                           + " " + sentence,
                                       impact: pressure - after))
            }
            // High-effort thinking: half of it is assumed saved by keeping that effort for hard problems,
            // with medium remaining the default effort.
            let highThinking = mix.highEfforts.reduce(0) { $0 + $1.thinkingCost }
            if highThinking / total >= highThinkingShare {
                let lowered = pressure * (1 - thinkingSaved * highThinking / total)
                let levels = mix.highEfforts.map(\.effort).joined(separator: "/")
                let effect = weeklyBound
                    ? L(format: "Keeping it for hard problems would bring the weekly projection from %@ down to about %@.", pct(pressure), pct(lowered))
                    : L(format: "Keeping it for hard problems would bring the session projection from %@ down to about %@.", pct(pressure), pct(lowered))
                out.append(QuotaAdvice(kind: .lowerEffort, headline: L("Lower the default effort to medium."),
                                       detail: L(format: "Thinking at %@ effort accounted for %@ of the usage over the last %lld days.", levels, pct(highThinking / total * 100), mix.days)
                                           + " " + effect,
                                       impact: pressure - lowered))
            }
            if out.isEmpty {
                let lean = mix.models.filter { !["opus", "fable", "mythos"].contains($0.family) }.reduce(0) { $0 + $1.cost } / total
                // Effort is only called economical if it is known: an old Claude Code does not record it.
                let effortKnown = !mix.efforts.isEmpty
                out.append(QuotaAdvice(kind: .lean, headline: effortKnown ? L("Your models and effort are already economical.") : L("Your models are already economical."),
                                       detail: (effortKnown
                                           ? L(format: "%@ of the last %lld days' usage is outside Opus and Fable, with little high-effort thinking.", pct(lean * 100), mix.days)
                                           : L(format: "%@ of the last %lld days' usage is outside Opus and Fable.", pct(lean * 100), mix.days))
                                           + " " + L(format: "Projected at %@, the limit will only hold at a slower pace.", pct(pressure)),
                                       impact: 0))
            }
        }

        if (weeklyProjection ?? 0) < 100 {
            for s in scoped {
                guard let p = projection(s), p >= 100 else { continue }
                let name = s.window.replacingOccurrences(of: "seven_day:", with: "")
                out.append(QuotaAdvice(kind: .leaveScopedModel, headline: L(format: "Move off %@ before it hits its cap.", name),
                                       detail: L(format: "%@ is on track for %@ of its own weekly limit before %@.", name, pct(p),
                                                 QuotaText.edge(s.reset, isStart: false, forecast: s))
                                           + " " + L("Switch to another model for the rest of the week."),
                                       impact: p - 100))
            }
        }

        // Headroom, and work mostly done outside Opus and Fable, or mostly at low or medium effort.
        if let weekly, let weeklyProjection, weeklyProjection <= 60, pressure == nil,
           weekly.reset.timeIntervalSince(now) >= 2 * 86_400, let mix, mix.totalCost > 0,
           mix.premiumCost / mix.totalCost < 0.2 || mix.lowEffortCost / mix.totalCost > 0.8 {
            out.append(QuotaAdvice(kind: .headroom, headline: L("You have room for heavier work."),
                                   detail: L(format: "The weekly limit is on track for %@ at reset.", pct(weeklyProjection))
                                       + " " + L(format: "Opus or higher effort on hard tasks fits in the remaining %@.", pct(100 - weeklyProjection)),
                                   impact: 0))
        }
        return Array(out.sorted { $0.impact > $1.impact }.prefix(3))
    }
}
