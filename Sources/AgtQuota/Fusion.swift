import AgtCore
import Foundation

/// Cycle d'une fenêtre : sa réinitialisation arrondie à l'heure la plus proche. L'endpoint rend la même
/// réinitialisation à quelques centaines de millisecondes près d'un relevé à l'autre, de part et d'autre de
/// l'heure pile (relevé le 24/11 : `…:59:59.524` puis `…:00:00.253` pour la même semaine) ; la statusline la
/// donne à la seconde. L'heure tronquée changeait donc au milieu d'un cycle, et l'alerte de 80 % partait deux
/// fois. Arrondie, elle ne bouge qu'avec un vrai changement de cycle (les fenêtres durent 5 h ou 7 jours).
public enum QuotaCycle {
    public static func id(_ resetsAt: Int64?) -> Int64 { resetsAt.map { ($0 + 1_800_000) / 3_600_000 } ?? 0 }
    /// Ancien repère (heure tronquée), relu pour ne pas répéter une alerte déjà envoyée avant ce changement.
    static func legacyID(_ resetsAt: Int64?) -> Int64 { resetsAt.map { $0 / 3_600_000 } ?? 0 }
}

/// Fusion des deux sources de relevés d'un profil (repris de l'idée de Happy `usageLimits.ts`, MIT) :
/// - l'endpoint rend un instantané complet : il remplace tout ce qui précède ;
/// - la statusline ne porte que les fenêtres que Claude Code connaît à ce moment : une fenêtre absente d'un
///   relevé garde la dernière valeur connue, tant que son cycle n'est pas fini ;
/// - un relevé de l'endpoint de moins de 15 min fait foi seul : la statusline d'une session au repos répète
///   les en-têtes de sa dernière réponse, parfois vieux de plusieurs heures.
public enum QuotaFusion {
    /// Une fenêtre telle qu'un relevé l'a vue.
    public struct Observation: Sendable, Equatable {
        public var window: QuotaWindow
        public var source: String
        public var readAt: Int64
        public init(_ window: QuotaWindow, source: String, readAt: Int64) {
            self.window = window; self.source = source; self.readAt = readAt
        }
    }

    public static let endpointFreshMs: Int64 = 15 * 60_000

    /// Fenêtres retenues (triées par nom), avec l'heure du relevé de chacune. Nil sans aucune observation.
    public static func merge(_ obs: [Observation], now: Int64) -> (windows: [QuotaWindow], readAt: [String: Int64], source: String, latest: Int64)? {
        guard !obs.isEmpty else { return nil }
        let endpointAt = obs.filter { $0.source == "endpoint" }.map(\.readAt).max()
        let kept: [Observation]
        if let e = endpointAt, now - e < endpointFreshMs {
            kept = obs.filter { $0.source == "endpoint" && $0.readAt == e }
        } else {
            kept = obs.filter { $0.readAt >= (endpointAt ?? .min) }
        }
        var byWindow: [String: Observation] = [:]
        for o in kept where (byWindow[o.window.window]?.readAt ?? .min) < o.readAt
            || (byWindow[o.window.window]?.readAt == o.readAt && o.source == "endpoint") {
            byWindow[o.window.window] = o
        }
        guard let latest = byWindow.values.max(by: { ($0.readAt, $0.source == "endpoint" ? 1 : 0) < ($1.readAt, $1.source == "endpoint" ? 1 : 0) }) else { return nil }
        // Une valeur gardée d'un relevé plus ancien ne vaut que jusqu'à la fin de son cycle : passé sa
        // réinitialisation, on ne sait plus rien de la fenêtre, et un 100 % d'hier tromperait.
        let ws = byWindow.values.filter { $0.readAt == latest.readAt || ($0.window.resetsAt.map { $0 > now } ?? true) }
            .sorted { $0.window.window < $1.window.window }
        return (ws.map(\.window), Dictionary(uniqueKeysWithValues: ws.map { ($0.window.window, $0.readAt) }), latest.source, latest.readAt)
    }
}

/// Notification « compte X de nouveau disponible » (idée de T3 Code
/// `UsageLimitRecoveryWorker.ts`) : une fenêtre relevée épuisée dont la réinitialisation vient de passer.
/// Rien n'est basculé : T3 Code refuse toute bascule automatique entre comptes (« risking TOS bans »), le geste
/// reste à l'utilisateur.
public enum QuotaRecovery {
    /// Seuil d'une fenêtre épuisée : l'endpoint rend 100, la statusline parfois 99,6.
    public static let exhaustedAt = 99.5
    /// Passé ce délai après la réinitialisation, plus de notification : au démarrage du démon, des cycles finis
    /// depuis longtemps ne partent pas en rafale.
    public static let lateGraceMs: Int64 = 60 * 60_000

    /// Un cycle d'une fenêtre où un relevé, fait avant la réinitialisation, l'a vue épuisée.
    public struct Cycle: Sendable, Equatable {
        public var profileID: Int64
        public var window: String
        public var resetsAt: Int64
        public init(profileID: Int64, window: String, resetsAt: Int64) {
            self.profileID = profileID; self.window = window; self.resetsAt = resetsAt
        }
    }

    public struct Event: Sendable, Equatable {
        public var profileID: Int64
        public var window: String
        public var resetsAt: Int64
        /// Repères à retenir comme envoyés : celui du compte, une fois pour tous ses profils.
        public var keys: [String]
    }

    /// Repère d'un cycle : par compte quand on le connaît, pour que deux profils du même compte n'en donnent qu'une.
    public static func key(_ c: Cycle, account: String?) -> String {
        "\(account.map { "a:\($0)" } ?? "p:\(c.profileID)")|\(c.window)|\(QuotaCycle.id(c.resetsAt))"
    }

    /// Notifications à envoyer à `now`. Une fenêtre réinitialisée ne rend pas le compte disponible si une autre de
    /// ses fenêtres, d'après le dernier relevé, est encore épuisée pour plus tard : rien alors, et la notification
    /// viendra au reset de celle-là. Une par compte et par appel, même si deux fenêtres reviennent ensemble.
    public static func due(cycles: [Cycle], current: [QuotaQueries.Current], accounts: [Int64: String],
                           sent: Set<String>, now: Int64) -> [Event] {
        var out: [Event] = []
        var done = Set<String>()
        for c in cycles.sorted(by: { ($0.resetsAt, $0.profileID, $0.window) < ($1.resetsAt, $1.profileID, $1.window) }) {
            guard c.resetsAt <= now, now - c.resetsAt <= lateGraceMs else { continue }
            let account = accounts[c.profileID]
            let k = key(c, account: account)
            guard !sent.contains(k), !done.contains(k) else { continue }
            let twins = account.map { a in Set(accounts.filter { $0.value == a }.map(\.key)) } ?? [c.profileID]
            // Seules les fenêtres générales bloquent le compte : une limite propre à un modèle laisse les autres.
            let stillBlocked = current.filter { twins.contains($0.profileID) }.flatMap(\.windows).contains {
                $0.window != c.window && ["five_hour", "seven_day"].contains($0.window)
                    && $0.utilization >= exhaustedAt && ($0.resetsAt.map { $0 > now } ?? false)
            }
            if stillBlocked { continue }
            // Les autres fenêtres du compte revenues en même temps sont couvertes par cette notification.
            let together = cycles.filter { twins.contains($0.profileID) && $0.resetsAt <= now && now - $0.resetsAt <= lateGraceMs }
                .map { key($0, account: accounts[$0.profileID]) }
            let keys = Array(Set([k] + together)).sorted()
            done.formUnion(keys)
            out.append(Event(profileID: twins.min() ?? c.profileID, window: c.window, resetsAt: c.resetsAt, keys: keys))
        }
        return out
    }

    /// Prochaine réinitialisation d'une fenêtre épuisée, pour réveiller le service à l'heure plutôt qu'au relevé
    /// suivant (jusqu'à 5 min plus tard).
    public static func nextReset(cycles: [Cycle], now: Int64) -> Int64? {
        cycles.map(\.resetsAt).filter { $0 > now }.min()
    }
}
