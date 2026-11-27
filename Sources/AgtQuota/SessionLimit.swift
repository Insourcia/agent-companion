import AgtCore
import Foundation

/// Session bloquée par une limite (idée de Nimbalyst `usageLimit.ts`, MIT) : la fiche
/// propose de la déplacer vers un compte qui a de la marge, ou de la réveiller à la réinitialisation. Rien ne
/// part sans un clic.
public enum SessionLimit {
    /// Message de limite écrit par Claude Code dans le transcript : une réponse `<synthetic>` (« You've hit your
    /// session limit · resets 3:50pm ») qui porte `quotaLimits` (et, depuis novembre 2026, `apiErrorParams`).
    public struct Hit: Sendable, Equatable {
        /// Horodatage de la ligne (ms).
        public var at: Int64
        /// Réinitialisation annoncée (ms).
        public var resetsAt: Int64
        /// `five_hour`, `seven_day`… ; nil si la ligne ne le dit pas.
        public var window: String?
        public init(at: Int64, resetsAt: Int64, window: String?) { self.at = at; self.resetsAt = resetsAt; self.window = window }
    }

    /// Lit une ligne de transcript. Nil si ce n'est pas un refus pour limite atteinte.
    public static func parse(_ line: some StringProtocol) -> Hit? {
        guard line.contains("resetsAt"),
              let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { return nil }
        let info = (o["apiErrorParams"] as? [String: Any])?["rate_limit_info"] as? [String: Any] ?? o["quotaLimits"] as? [String: Any]
        guard let info, (info["status"] as? String) == "rejected" || (o["apiError"] as? String) == "usage_limit_reached",
              let r = (info["resetsAt"] as? NSNumber)?.doubleValue, r > 0 else { return nil }
        let at = (o["timestamp"] as? String).flatMap { QuotaParse.isoMs($0) } ?? 0
        // Secondes epoch ; une valeur déjà en millisecondes (au-delà de l'an 5000 en secondes) est gardée telle quelle.
        let ms = r > 100_000_000_000 ? Int64(r) : Int64(r * 1000)
        return Hit(at: at, resetsAt: ms, window: info["rateLimitType"] as? String)
    }

    public enum Source: String, Sendable { case event, account }

    public struct Block: Sendable, Equatable {
        public var window: String?
        public var resetsAt: Int64
        public var source: Source
    }

    /// Un relevé de compte de plus d'une heure ne prouve plus rien (même règle que `ProfilePicker`).
    public static let freshMs: Int64 = 3_600_000

    /// La session est-elle bloquée à `now` ? Par le dernier message de limite, tant qu'aucun tour de l'utilisateur
    /// ne l'a suivi et que sa réinitialisation n'est pas passée ; sinon par une fenêtre générale du compte relevée
    /// épuisée. Un relevé postérieur au message qui montre la fenêtre revenue (réinitialisation anticipée) lève
    /// le blocage.
    public static func block(hit: Hit?, lastPromptAt: Int64?, windows: [QuotaWindow], readAt: Int64?, now: Int64) -> Block? {
        let general = ["five_hour", "seven_day"]
        let fresh = readAt.map { now - $0 < freshMs } ?? false
        if let h = hit, h.resetsAt > now, h.at >= (lastPromptAt ?? .min) {
            let recovered = fresh && (readAt ?? 0) > h.at && h.window.map { w in
                windows.first { $0.window == w }.map { $0.utilization < QuotaRecovery.exhaustedAt } ?? false
            } == true
            if !recovered { return Block(window: h.window, resetsAt: h.resetsAt, source: .event) }
        }
        guard fresh else { return nil }
        // La fenêtre qui bloque le plus longtemps : c'est elle qui dit quand la session pourra repartir.
        return windows.filter { general.contains($0.window) && $0.utilization >= QuotaRecovery.exhaustedAt && ($0.resetsAt ?? 0) > now }
            .max { ($0.resetsAt ?? 0) < ($1.resetsAt ?? 0) }
            .map { Block(window: $0.window, resetsAt: $0.resetsAt ?? 0, source: .account) }
    }

    /// Marge minimale d'un compte cible, en points : en dessous, le déplacement ne vaut pas le geste.
    public static let minHeadroom = 10.0

    /// Profil vers lequel déplacer une session bloquée sur `from` : un autre compte (jamais le même : mêmes
    /// quotas), relevé depuis moins d'une heure, celui qui garde le plus de marge. Rend le profil et sa marge.
    public static func moveTarget(from: Int64, candidates: [Int64], current: [QuotaQueries.Current],
                                  accounts: [Int64: String], now: Int64) -> (profileID: Int64, headroom: Double)? {
        let mine = accounts[from]
        return candidates.filter { $0 != from && (mine == nil || accounts[$0] != mine) }
            .compactMap { id -> (Int64, Double)? in
                guard let c = current.first(where: { $0.profileID == id }), now - c.readAt < freshMs,
                      let h = ProfilePicker.headroom(c), h >= minHeadroom else { return nil }
                return (id, h)
            }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
            .first.map { (profileID: $0.0, headroom: $0.1) }
    }
}

/// Réveil programmé d'une session bloquée, à la réinitialisation de sa limite. Gardé dans le réglage
/// `quota.limit.wakeups` (liste JSON) ; un nouveau tour de l'utilisateur dans la session l'annule.
public enum LimitWake {
    public struct Plan: Codable, Sendable, Equatable {
        public var session: String
        /// Heure du réveil (ms) : la réinitialisation, plus une minute pour laisser le compteur repartir.
        public var at: Int64
        /// Demandé à (ms) : un prompt de l'utilisateur postérieur annule le réveil.
        public var createdAt: Int64
        public init(session: String, at: Int64, createdAt: Int64) { self.session = session; self.at = at; self.createdAt = createdAt }
    }

    public static let key = "quota.limit.wakeups"
    /// Marge après la réinitialisation annoncée.
    public static let delayMs: Int64 = 60_000
    /// Un réveil manqué de plus de 6 h (Mac éteint, démon arrêté) est oublié : rouvrir une session au hasard du
    /// démarrage surprendrait plus qu'il n'aide.
    public static let staleMs: Int64 = 6 * 3_600_000

    public enum Decision: Sendable, Equatable { case wait, fire, cancel }

    public static func decide(_ p: Plan, lastPromptAt: Int64?, now: Int64) -> Decision {
        if let t = lastPromptAt, t > p.createdAt { return .cancel }
        if now - p.at > staleMs { return .cancel }
        return now >= p.at ? .fire : .wait
    }
}
