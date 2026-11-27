// Consommation au tarif API, offre de l'abonnement et conseils de modèle, d'après Agent Burn (MIT, voir
// THIRD_PARTY_NOTICES.md) : ClaudeAdvice.swift (conseils), adapter/claude/plan.rs et adapter/all/subscription.rs
// (offre et prix). Les coûts viennent des transcripts (spec §9), pas du CLI Rust d'Agent Burn.
import AgtCore
import Foundation
import GRDB

// MARK: - Tarifs

/// Prix publics de l'API Claude, en dollars par million de jetons (relevés le 2026-11-22 ; écart 74).
public struct ModelPrice: Equatable, Sendable {
    public var input, output, cacheWrite5m, cacheWrite1h, cacheRead: Double

    init(_ input: Double, _ output: Double, cacheRead: Double) {
        self.input = input; self.output = output
        cacheWrite5m = input * 1.25; cacheWrite1h = input * 2
        self.cacheRead = cacheRead
    }
}

public enum ApiPricing {
    /// Du plus précis au plus général : le premier préfixe qui correspond l'emporte.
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
    /// Claude Haiku 5.5 a deux grilles selon la taille du prompt (100 000 jetons au plus, ou plus).
    static let haiku55 = ModelPrice(0.10, 0.50, cacheRead: 0.01)
    static let haiku55Long = ModelPrice(0.50, 2.50, cacheRead: 0.05)
    /// Le Sonnet le plus récent : base des conseils « passe sur Sonnet ».
    public static let newestSonnet = "claude-sonnet-5-5"

    public static func price(_ model: String, promptTokens: Int64 = 0) -> ModelPrice? {
        let m = model.lowercased()
        if m.hasPrefix("claude-haiku-5-5") { return promptTokens > 100_000 ? haiku55Long : haiku55 }
        return table.first { m.hasPrefix($0.0) }?.1
    }

    /// Famille du modèle : `opus`, `sonnet`, `haiku`, `fable`, `mythos`, ou le nom tel quel.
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

// MARK: - Consommation par profil

/// Ce qu'un profil a consommé, chiffré au tarif API : par modèle, par jour, et ce qui n'a pas pu être chiffré.
public struct UsageMix: Equatable, Sendable {
    public struct ModelLine: Equatable, Sendable, Identifiable {
        public var model: String
        public var family: String
        public var cost: Double
        /// Les mêmes jetons au prix du Sonnet le plus récent.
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
    /// Consommation d'un niveau d'effort (`low` à `max`), dont la part de la réflexion au tarif de sortie.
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
    /// Réponses non chiffrées : modèle sans tarif connu, ou cache non ventilé (transcript disparu avant le schéma v7).
    public var unpriced: Int
    /// Par effort, du plus bas au plus haut. Les réponses sans effort noté (Claude Code plus ancien, réponse indexée
    /// avant le schéma v21 et sortie de la fenêtre reprise) n'y figurent pas.
    public var efforts: [EffortLine] = []

    /// Ordre des niveaux d'effort de Claude Code ; un niveau inconnu passe après.
    public static let effortLevels = ["low", "medium", "high", "xhigh", "max"]
    /// Efforts dont la réflexion coûte : ceux qu'un passage à medium ferait baisser.
    public var highEfforts: [EffortLine] { efforts.filter { ["high", "xhigh", "max"].contains($0.effort) } }
    public var lowEffortCost: Double { efforts.filter { ["low", "medium"].contains($0.effort) }.reduce(0) { $0 + $1.cost } }

    public var totalCost: Double { models.reduce(0) { $0 + $1.cost } }
    public var totalTokens: Int64 { models.reduce(0) { $0 + $1.tokens } }
    /// Opus, Fable et Mythos : les modèles sur lesquels un passage à Sonnet ferait gagner.
    public var premium: [ModelLine] { models.filter { ["opus", "fable", "mythos"].contains($0.family) } }
    public var premiumCost: Double { premium.reduce(0) { $0 + $1.cost } }
    public var input: Int64 { models.reduce(0) { $0 + $1.input } }
    public var output: Int64 { models.reduce(0) { $0 + $1.output } }
    public var cacheWrite: Int64 { models.reduce(0) { $0 + $1.cacheWrite } }
    public var cacheRead: Int64 { models.reduce(0) { $0 + $1.cacheRead } }
}

/// Les réponses d'un profil sur une période, regroupées par modèle, taille de prompt et jour, pour en tirer
/// plusieurs fenêtres (30 jours pour l'économie de l'abonnement, 7 pour les conseils) en une seule requête.
public struct UsageLedger: Sendable {
    struct Group: Sendable {
        var model: String; var long: Bool; var day: Date
        var turns: Int; var input, output, cacheWrite, cacheWrite1h, cacheRead: Int64; var unsplit: Int
        var effort: String? = nil
        var thinking: Int64 = 0
    }
    var groups: [Group]

    /// Les profils du même compte s'additionnent : c'est le compte qui paie l'abonnement.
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

    /// Coût d'une session au tarif API, réponse par réponse, sous-agents compris (même calcul que la vue Quotas).
    /// `unpriced` : réponses sans ventilation du cache ou d'un modèle sans tarif. `nil` si aucune réponse n'a de jetons.
    /// `since` : seulement les réponses à partir de cet instant (coût d'une participante depuis l'ouverture d'une salle).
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

    /// Les `days` derniers jours, aujourd'hui compris.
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
                // La réflexion est une part de la sortie : elle se paie au tarif de sortie du modèle.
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

// MARK: - Offre de l'abonnement

/// L'offre Claude du profil, lue dans le fichier de compte de Claude Code (`oauthAccount`), en lecture seule.
public struct ClaudePlan: Equatable, Sendable {
    public var name: String
    public var pricePerMonth: Double

    /// `~/.claude` garde son compte dans `~/.claude.json` ; un autre dossier de config, dans `<dossier>/.claude.json`.
    public static func accountFile(configDir: String) -> String { ClaudeAccount.file(configDir: configDir) }

    public static func detect(configDir: String) -> ClaudePlan? {
        guard let data = FileManager.default.contents(atPath: accountFile(configDir: configDir)),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = root["oauthAccount"] as? [String: Any] else { return nil }
        // Un compte Pro a pour palier `default_claude_ai`, qui ne nomme aucune offre : on passe au type d'organisation.
        let tier = ["userRateLimitTier", "organizationRateLimitTier", "organizationType"]
            .compactMap { account[$0] as? String }
            .first { $0.lowercased().contains("max") || $0.lowercased().contains("pro") || $0.lowercased().contains("ultra") }
        return tier.flatMap(fromTier)
    }

    /// Depuis le 30 octobre 2026, Max 20x (200 $) s'appelle Ultra et Max 5x (100 $) s'appelle Max ; les paliers
    /// des comptes gardent les anciens noms.
    public static func fromTier(_ tier: String) -> ClaudePlan? {
        let t = tier.lowercased()
        if t.contains("20x") || t.contains("ultra") { return ClaudePlan(name: "Ultra", pricePerMonth: 200) }
        if t.contains("max") { return ClaudePlan(name: "Max", pricePerMonth: 100) }
        if t.contains("pro") { return ClaudePlan(name: "Pro", pricePerMonth: 20) }
        return nil
    }
}

// MARK: - Conseils de modèle

public struct QuotaAdvice: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable { case switchToSonnet, lowerEffort, leaveScopedModel, headroom, lean }
    public var kind: Kind
    public var headline: String
    public var detail: String
    /// Points de projection gagnés, ou marge restante : ordonne les conseils.
    public var impact: Double
    public var id: String { kind.rawValue + headline }
}

public enum QuotaAdvisor {
    /// Une projection prise si tôt dans le cycle dit peu de chose de sa fin, sauf au rythme mesuré les jours passés.
    static let minimumElapsed = 0.1
    /// Part des tours sur Opus ou Fable que le conseil suppose passer sur Sonnet.
    static let switchedShare = 0.5
    /// Plus petit gain de projection, en points, qui vaut un conseil.
    static let minimumImpact = 3.0
    /// Part de la réflexion en effort élevé que le conseil d'effort suppose économisée en passant à medium.
    static let thinkingSaved = 0.5
    /// Part de la consommation passée en réflexion d'effort élevé à partir de laquelle l'effort est conseillé.
    static let highThinkingShare = 0.2

    static func projection(_ f: QuotaForecast) -> Double? { f.rhythm != nil || f.elapsed >= minimumElapsed ? f.projectedUse : nil }

    static func pct(_ v: Double) -> String { QuotaText.percent(v.rounded()) }

    /// Au plus trois conseils, le plus utile d'abord. Les estimations supposent que les limites pèsent un modèle
    /// comme son tarif API, ce qu'Anthropic ne publie pas. Le conseil d'effort vient d'Agent Burn Custom (6c85e2e) :
    /// Claude Code note l'effort et la réflexion de chaque réponse (schéma v21).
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
            // Opus ou Fable font une grosse part : la moitié est du travail courant. Une petite part passe en entier.
            let moved = premiumShare >= 0.3 ? switchedShare : 1
            let after = pressure * (1 - moved * max(0, mix.premiumCost - premiumSonnet) / total)
            if premiumShare >= 0.1, pressure - after >= minimumImpact {
                let names = Set(mix.premium.map { $0.family.capitalized }).sorted().joined(separator: "/")
                // Phrases entières, pour que la traduction puisse placer chaque morceau.
                let sentence = switch (moved < 1, weeklyBound) {
                case (true, true): L(format: "Faire la moitié de ces tours sur Sonnet ramènerait la projection hebdomadaire de %@ à environ %@.", pct(pressure), pct(after))
                case (true, false): L(format: "Faire la moitié de ces tours sur Sonnet ramènerait la projection de la session de %@ à environ %@.", pct(pressure), pct(after))
                case (false, true): L(format: "Faire ces tours sur Sonnet ramènerait la projection hebdomadaire de %@ à environ %@.", pct(pressure), pct(after))
                case (false, false): L(format: "Faire ces tours sur Sonnet ramènerait la projection de la session de %@ à environ %@.", pct(pressure), pct(after))
                }
                out.append(QuotaAdvice(kind: .switchToSonnet, headline: L("Passe le travail courant sur Sonnet."),
                                       detail: L(format: "%@ a fait %@ de la consommation de ce profil sur %lld jours.", names, pct(premiumShare * 100), mix.days)
                                           + " " + sentence,
                                       impact: pressure - after))
            }
            // Réflexion en effort élevé : la moitié en est supposée économisée en gardant cet effort aux problèmes
            // difficiles, medium restant l'effort par défaut.
            let highThinking = mix.highEfforts.reduce(0) { $0 + $1.thinkingCost }
            if highThinking / total >= highThinkingShare {
                let lowered = pressure * (1 - thinkingSaved * highThinking / total)
                let levels = mix.highEfforts.map(\.effort).joined(separator: "/")
                let effect = weeklyBound
                    ? L(format: "La garder pour les problèmes difficiles ramènerait la projection hebdomadaire de %@ à environ %@.", pct(pressure), pct(lowered))
                    : L(format: "La garder pour les problèmes difficiles ramènerait la projection de la session de %@ à environ %@.", pct(pressure), pct(lowered))
                out.append(QuotaAdvice(kind: .lowerEffort, headline: L("Baisse l'effort par défaut à medium."),
                                       detail: L(format: "La réflexion en effort %@ a fait %@ de la consommation sur %lld jours.", levels, pct(highThinking / total * 100), mix.days)
                                           + " " + effect,
                                       impact: pressure - lowered))
            }
            if out.isEmpty {
                let lean = mix.models.filter { !["opus", "fable", "mythos"].contains($0.family) }.reduce(0) { $0 + $1.cost } / total
                // L'effort n'est dit économe que s'il est connu : un Claude Code ancien ne le note pas.
                let effortKnown = !mix.efforts.isEmpty
                out.append(QuotaAdvice(kind: .lean, headline: effortKnown ? L("Modèles et effort sont déjà économes.") : L("Les modèles sont déjà économes."),
                                       detail: (effortKnown
                                           ? L(format: "%@ de la consommation des %lld derniers jours est hors Opus et Fable, avec peu de réflexion en effort élevé.", pct(lean * 100), mix.days)
                                           : L(format: "%@ de la consommation des %lld derniers jours est hors Opus et Fable.", pct(lean * 100), mix.days))
                                           + " " + L(format: "Projetée à %@, la limite ne tiendra qu'à un rythme plus lent.", pct(pressure)),
                                       impact: 0))
            }
        }

        if (weeklyProjection ?? 0) < 100 {
            for s in scoped {
                guard let p = projection(s), p >= 100 else { continue }
                let name = s.window.replacingOccurrences(of: "seven_day:", with: "")
                out.append(QuotaAdvice(kind: .leaveScopedModel, headline: L(format: "Quitte %@ avant son plafond.", name),
                                       detail: L(format: "%@ est parti pour %@ de sa propre limite hebdomadaire avant %@.", name, pct(p),
                                                 QuotaText.edge(s.reset, isStart: false, forecast: s))
                                           + " " + L("Passe sur un autre modèle pour la fin de la semaine."),
                                       impact: p - 100))
            }
        }

        // De la marge, et un travail surtout fait hors Opus et Fable, ou surtout en effort low ou medium.
        if let weekly, let weeklyProjection, weeklyProjection <= 60, pressure == nil,
           weekly.reset.timeIntervalSince(now) >= 2 * 86_400, let mix, mix.totalCost > 0,
           mix.premiumCost / mix.totalCost < 0.2 || mix.lowEffortCost / mix.totalCost > 0.8 {
            out.append(QuotaAdvice(kind: .headroom, headline: L("Tu as de la marge pour du travail plus lourd."),
                                   detail: L(format: "La limite hebdomadaire est partie pour %@ à la réinitialisation.", pct(weeklyProjection))
                                       + " " + L(format: "Opus ou un effort plus élevé sur les tâches difficiles tiennent dans les %@ restants.", pct(100 - weeklyProjection)),
                                   impact: 0))
        }
        return Array(out.sorted { $0.impact > $1.impact }.prefix(3))
    }
}
