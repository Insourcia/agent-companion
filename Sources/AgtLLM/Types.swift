import AgtCore
import Foundation

/// Types de tâche du moteur (spec §7.2).
public enum TaskType: String, CaseIterable, Codable, Sendable {
    case titre, journal, retrospective, rapport, nettoyage, doublons, export, recherche

    public var label: String {
        switch self {
        case .titre: return "Titre"
        case .journal: return "Journal et points ouverts"
        case .retrospective: return "Rétrospective"
        case .rapport: return "Rapport multi-sessions"
        case .nettoyage: return "Nettoyage"
        case .doublons: return "Doublons"
        case .export: return "Rédaction d'un envoi"
        case .recherche: return "Recherche par le modèle"
        }
    }

    /// Tâches lancées par l'utilisateur : elles passent avant les tâches de fond (§7.3, point 5).
    public var isOnDemand: Bool { self != .journal && self != .titre }
}

/// Fournisseurs (§7.1). Les identifiants servent aussi de compte Keychain.
public enum ProviderKind: String, CaseIterable, Codable, Sendable {
    case openrouter
    case claudeCLI = "claude-p"
    case anthropic
    case openaiCompat = "openai"

    public var label: String {
        switch self {
        case .openrouter: return "OpenRouter"
        case .claudeCLI: return "claude -p"
        case .anthropic: return "API Anthropic"
        case .openaiCompat: return "Compatible OpenAI"
        }
    }
    /// Une clé est-elle exigée ? (`claude -p` utilise l'abonnement du profil ; Ollama peut s'en passer.)
    public var needsKey: Bool { self == .openrouter || self == .anthropic }
}

/// Un maillon de la chaîne de repli : fournisseur, modèle, profil (pour `claude -p`).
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

/// Réglage d'un type de tâche (table `routing`).
public struct Route: Codable, Sendable, Equatable {
    public var taskType: TaskType
    public var chain: [ChainLink]
    /// Plafond estimé (entrée + sortie) : au-delà, le maillon est sauté (§7.3, point 3).
    public var maxTokens: Int?
    public var maxCostUSD: Double?
    /// Paramètres : `max_input_chars`, `max_output_tokens`, et pour le journal `every_messages`, `idle_minutes`.
    public var params: [String: JSONValue]

    public init(taskType: TaskType, chain: [ChainLink], maxTokens: Int? = nil, maxCostUSD: Double? = nil, params: [String: JSONValue] = [:]) {
        self.taskType = taskType; self.chain = chain; self.maxTokens = maxTokens; self.maxCostUSD = maxCostUSD; self.params = params
    }

    public var maxInputChars: Int { Int(params["max_input_chars"]?.intValue ?? 400_000) }
    public var maxOutputTokens: Int { Int(params["max_output_tokens"]?.intValue ?? 8_000) }
}

public enum Defaults {
    /// Modèle économique du journal (§7.2) ; celui de `cc-notion-logger` aujourd'hui.
    public static let cheapModel = "deepseek/deepseek-v4-flash-0731"

    /// Maillon d'un fournisseur pour un type de tâche : modèle léger pour les titres, journaux et exports, solide
    /// pour les analyses. Compatible OpenAI : aucun modèle connu d'avance, il s'écrit dans une chaîne à la main.
    public static func link(_ kind: ProviderKind, for t: TaskType) -> ChainLink? {
        let light = [TaskType.titre, .journal, .export, .recherche].contains(t)
        switch kind {
        case .openrouter: return ChainLink(provider: kind.rawValue, model: cheapModel)
        case .claudeCLI: return ChainLink(provider: kind.rawValue, model: light ? "haiku" : "sonnet")
        case .anthropic: return ChainLink(provider: kind.rawValue, model: light ? "claude-haiku-5-5" : "claude-sonnet-5-5")
        case .openaiCompat: return nil
        }
    }

    /// Routage par défaut. Le profil de `claude -p` est vide : le moteur prend le profil actif le plus récemment utilisé.
    public static func route(_ t: TaskType) -> Route {
        let cheap = ChainLink(provider: ProviderKind.openrouter.rawValue, model: cheapModel)
        let claudeHaiku = ChainLink(provider: ProviderKind.claudeCLI.rawValue, model: "haiku")
        let claudeDeep = ChainLink(provider: ProviderKind.claudeCLI.rawValue, model: "sonnet")
        switch t {
        case .titre:
            return Route(taskType: t, chain: [cheap, claudeHaiku], maxTokens: 60_000, maxCostUSD: 0.05,
                         params: ["max_input_chars": 40_000, "max_output_tokens": 400, "reasoning": false])
        case .journal:
            return Route(taskType: t, chain: [cheap, claudeHaiku], maxTokens: 120_000, maxCostUSD: 0.10,
                         params: ["max_input_chars": 80_000, "max_output_tokens": 4_000, "every_messages": 20, "idle_minutes": 15, "reasoning": false])
        case .export:
            return Route(taskType: t, chain: [cheap, claudeHaiku], maxTokens: 120_000, maxCostUSD: 0.10,
                         params: ["max_input_chars": 120_000, "max_output_tokens": 3_000, "reasoning": false])
        case .recherche:
            // Deux appels courts par recherche (requêtes, puis tri d'une trentaine de fiches) : on attend la réponse.
            return Route(taskType: t, chain: [cheap, claudeHaiku], maxTokens: 60_000, maxCostUSD: 0.10,
                         params: ["max_input_chars": 60_000, "max_output_tokens": 1_500, "reasoning": false])
        case .retrospective:
            return Route(taskType: t, chain: [claudeDeep, cheap], maxTokens: 400_000, maxCostUSD: 2.0,
                         params: ["max_input_chars": 600_000, "max_output_tokens": 12_000])
        case .rapport, .nettoyage, .doublons:
            return Route(taskType: t, chain: [claudeDeep, cheap], maxTokens: 400_000, maxCostUSD: 2.0,
                         params: ["max_input_chars": 400_000, "max_output_tokens": 12_000])
        }
    }
}

/// Préférences globales des fournisseurs (Réglages › Moteur LLM) : ordre d'essai et fournisseurs coupés.
/// Absentes, chaque type de tâche garde sa chaîne par défaut.
public struct ProviderPrefs: Codable, Sendable, Equatable {
    public var order: [String]
    public var off: [String]
    public init(order: [String], off: [String] = []) { self.order = order; self.off = off }

    public static let defaultOrder = ProviderKind.allCases.map(\.rawValue)

    /// L'ordre complet : les fournisseurs connus absents de `order` viennent après, dans l'ordre par défaut.
    public var fullOrder: [String] {
        let known = order.filter { ProviderKind(rawValue: $0) != nil }
        return known + Self.defaultOrder.filter { !known.contains($0) }
    }

    /// Chaîne d'un type de tâche selon ces préférences. Un fournisseur coupé n'est jamais appelé. Une chaîne écrite
    /// à la main garde son ordre ; une chaîne par défaut suit l'ordre choisi, avec le modèle du type de tâche
    /// (`Defaults.link` pour un fournisseur qu'elle n'avait pas).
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

/// Échec d'un maillon : la raison est gardée dans `llm_runs.failure_reason`, sans texte de session.
public struct LLMFailure: Error, CustomStringConvertible, Sendable {
    public enum Kind: String, Sendable { case reseau, cle, refus, quota, limite, reponse, configuration, politique, annulee }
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
    /// Raisonnement du modèle (OpenRouter, OpenAI) : coupé pour les tâches courtes, où il épuisait `max_tokens`
    /// avant la réponse (paramètre de route `reasoning`).
    public var reasoning = true
    /// Arrêt demandé pendant l'appel (recherche par le modèle) : le fournisseur tue son processus.
    public var cancel: LLMCancel?
}

public struct LLMResponse: Sendable {
    public var text: String
    public var tokensIn: Int
    public var tokensOut: Int
    public var costUSD: Double?
    public var model: String
}

/// Tarif public de l'API Anthropic, en dollars par million de tokens (entrée, sortie).
/// Version de la table : relevée le 2026-11-03 ; une ligne inconnue donne un coût NULL.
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

/// Estimation grossière des tokens d'un texte (≈ 3,5 caractères par token pour du français mêlé de code).
public func estimateTokens(_ s: String) -> Int { Int(Double(s.utf8.count) / 3.5) + 1 }
