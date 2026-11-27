import AgtCore
import Foundation

/// Bloc `hooks` d'Agent Companion (`agco hook <événement>`) à fusionner dans `settings.json` d'un profil.
/// Fusion clé par clé : chaque événement reçoit son propre groupe, ajouté à la suite de ceux de l'utilisateur,
/// qui ne sont jamais modifiés. Une commande `agco hook` déjà présente est reconnue (même chemin : rien à faire ;
/// autre chemin, après un déplacement de l'app : remplacée sur place). Écriture par `HookEditor` (empreinte
/// exigée, copie `settings.json.agt-bak`, relecture). Même idée que Happy `generateHookSettings.ts`, sans code repris.
public enum HookInstaller {
    public struct Spec: Sendable, Equatable {
        public var event: String
        public var matcher: String?
        /// Hook lancé en arrière-plan : Claude Code n'attend pas sa fin. Tous sauf UserPromptSubmit, dont la
        /// sortie porte les messages de salle, et la veille, qui a son propre mode.
        public var async: Bool
        /// Délai de Claude Code, en secondes. `agco hook` abandonne de lui-même bien avant (300 ms).
        public var timeout: Int
        /// Argument d'`agco hook` : l'événement lui-même, ou `rewake` pour la veille.
        public var arg: String
        /// Veille `asyncRewake` : Claude Code la laisse tourner, et réveille le modèle avec sa sortie quand elle se
        /// termine avec le code 2 (`agco hook rewake`).
        public var rewake: Bool

        public init(event: String, matcher: String?, async: Bool, timeout: Int, arg: String? = nil, rewake: Bool = false) {
            self.event = event; self.matcher = matcher; self.async = async; self.timeout = timeout
            self.arg = arg ?? event; self.rewake = rewake
        }

        /// Nom montré : l'événement, suivi de l'argument quand ce n'est pas lui.
        public var label: String { arg == event ? event : "\(event) (\(arg))" }
    }

    /// Délai de la veille : 12 h. Elle s'arrête d'elle-même avant (`HookRewake.maxAge`), et Stop la relance à
    /// chaque fin de tour.
    public static let rewakeTimeout = 43_200
    /// Ligne montrée dans le terminal quand la veille réveille la session, dans la langue de l'app à l'installation.
    public static var rewakeSummary: String { L("Message reçu par Agent Companion") }
    /// Début du rappel que lit le modèle au réveil. Sans lui, Claude Code présente la sortie comme une « erreur
    /// bloquante d'un hook Stop » (constaté le 2026-11-26), ce qui n'est pas ce qui se passe.
    public static let rewakeMessage = "Agent Companion a reçu un message pour cette session pendant qu'elle attendait :"

    /// PostToolUse n'est pas posé : il lancerait `agco` après chaque outil de chaque session, pour seulement
    /// effacer une attente que le registre efface déjà (il repasse à `busy` après la permission, et
    /// `HookOverlay` laisse alors tomber l'attente du hook). `agco hook PostToolUse` reste accepté si on l'ajoute
    /// à la main.
    public static let specs: [Spec] = [
        Spec(event: "SessionStart", matcher: nil, async: true, timeout: 5),
        Spec(event: "UserPromptSubmit", matcher: nil, async: false, timeout: 3),
        Spec(event: "PreToolUse", matcher: AgentHooks.questionTools.joined(separator: "|"), async: true, timeout: 5),
        Spec(event: "Notification", matcher: "permission_prompt|idle_prompt|elicitation_dialog", async: true, timeout: 5),
        Spec(event: "Stop", matcher: nil, async: true, timeout: 5),
        Spec(event: "StopFailure", matcher: nil, async: true, timeout: 5),
        // Veille d'une session inactive : armée au démarrage, relancée à chaque fin de tour (une par processus).
        Spec(event: "SessionStart", matcher: nil, async: false, timeout: rewakeTimeout, arg: "rewake", rewake: true),
        Spec(event: "Stop", matcher: nil, async: false, timeout: rewakeTimeout, arg: "rewake", rewake: true),
    ]

    public static func command(agco: String, event: String) -> String { "\(shellQuoted(agco)) hook \(event)" }

    /// Une commande `agco hook <événement>` posée par nous, quel que soit le chemin d'`agco`.
    public static func isOurs(_ command: String?, event: String) -> Bool {
        guard let c = command?.trimmingCharacters(in: .whitespaces), c.hasSuffix(" hook \(event)") else { return false }
        let exe = String(c.dropLast(" hook \(event)".count)).trimmingCharacters(in: CharacterSet(charactersIn: "' "))
        return (exe as NSString).lastPathComponent == "agco"
    }

    public enum Status: String, Codable, Sendable { case added = "ajoute", updated = "mis_a_jour", present = "present" }

    public struct Change: Codable, Sendable, Equatable {
        public var event: String
        public var matcher: String?
        public var command: String
        public var status: Status
    }

    static func entry(_ s: Spec, agco: String) -> [String: Any] {
        var e: [String: Any] = ["type": "command", "command": command(agco: agco, event: s.arg), "timeout": s.timeout]
        if s.async { e["async"] = true }
        if s.rewake { e["asyncRewake"] = true; e["rewakeSummary"] = rewakeSummary; e["rewakeMessage"] = rewakeMessage }
        return e
    }

    /// Une veille déjà posée a-t-elle les réglages d'aujourd'hui ? Sinon elle est réécrite (ajout de `rewakeMessage`
    /// le 2026-11-26). Le résumé n'est pas comparé : il suit la langue de l'app au moment de l'installation.
    static func sameWatch(_ x: [String: Any], _ s: Spec) -> Bool {
        x["asyncRewake"] as? Bool == true && x["timeout"] as? Int == s.timeout && x["rewakeMessage"] as? String == rewakeMessage
    }

    /// Le bloc seul, tel qu'il serait ajouté à un `settings.json` vide.
    public static func block(agco: String) -> [String: Any] {
        var h: [String: Any] = [:]
        for s in specs {
            var g: [String: Any] = ["hooks": [entry(s, agco: agco)]]
            if let m = s.matcher { g["matcher"] = m }
            h[s.event] = ((h[s.event] as? [[String: Any]]) ?? []) + [g]
        }
        return ["hooks": h]
    }

    /// Fusionne le bloc dans `settings` (fonction pure). Les autres clés et les hooks de l'utilisateur sont
    /// gardés tels quels.
    public static func merge(_ settings: [String: Any], agco: String) -> (settings: [String: Any], changes: [Change]) {
        var o = settings
        var hooks = (o["hooks"] as? [String: Any]) ?? [:]
        var changes: [Change] = []
        for s in specs {
            let cmd = command(agco: agco, event: s.arg)
            var groups = (hooks[s.event] as? [[String: Any]]) ?? []
            var found: (Int, Int)?
            for (gi, g) in groups.enumerated() {
                for (hi, x) in ((g["hooks"] as? [[String: Any]]) ?? []).enumerated() where isOurs(x["command"] as? String, event: s.arg) {
                    found = (gi, hi)
                }
            }
            if let (gi, hi) = found {
                var list = (groups[gi]["hooks"] as? [[String: Any]]) ?? []
                if list[hi]["command"] as? String == cmd, !s.rewake || sameWatch(list[hi], s) {
                    changes.append(Change(event: s.label, matcher: s.matcher, command: cmd, status: .present))
                    continue
                }
                list[hi] = entry(s, agco: agco)
                groups[gi]["hooks"] = list
                changes.append(Change(event: s.label, matcher: s.matcher, command: cmd, status: .updated))
            } else {
                var g: [String: Any] = ["hooks": [entry(s, agco: agco)]]
                if let m = s.matcher { g["matcher"] = m }
                groups.append(g)
                changes.append(Change(event: s.label, matcher: s.matcher, command: cmd, status: .added))
            }
            hooks[s.event] = groups
        }
        o["hooks"] = hooks
        return (o, changes)
    }

    /// Hooks d'Agent Companion qui manquent dans ce profil, par leur nom montré (`Spec.label`, l'événement pour
    /// les hooks ordinaires). Vide : tout est installé.
    public static func missing(configDir: String) -> [String] {
        let url = URL(fileURLWithPath: configDir).appendingPathComponent("settings.json")
        let hooks = (ToolsReader.json(url)?["hooks"] as? [String: Any]) ?? [:]
        return specs.filter { s in
            !((hooks[s.event] as? [[String: Any]]) ?? []).contains { g in
                ((g["hooks"] as? [[String: Any]]) ?? []).contains { isOurs($0["command"] as? String, event: s.arg) }
            }
        }.map(\.label)
    }

    public struct Preview: Codable, Sendable {
        public var configDir: String
        public var changes: [Change]
        /// Bloc à fusionner, en JSON lisible (ce que `--dry-run` affiche).
        public var block: String
        /// Empreinte du `settings.json` lu : l'écriture est refusée s'il a changé entre-temps.
        public var fingerprint: String?
        public var upToDate: Bool { changes.allSatisfy { $0.status == .present } }
    }

    static func pretty(_ o: Any) -> String {
        let d = (try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: d, as: UTF8.self)
    }

    public static func preview(configDir: String, agco: String) throws -> Preview {
        let fp = HookEditor.fingerprint(configDir: configDir)
        let (_, current) = try HookEditor.load(configDir, expected: nil)
        let (_, changes) = merge(current, agco: agco)
        return Preview(configDir: configDir, changes: changes, block: pretty(block(agco: agco)), fingerprint: fp)
    }

    /// Écrit la fusion. `expected` : l'empreinte rendue par l'aperçu.
    @discardableResult
    public static func install(configDir: String, agco: String, expected: String?) throws -> [Change] {
        let (url, current) = try HookEditor.load(configDir, expected: expected)
        let (merged, changes) = merge(current, agco: agco)
        if changes.allSatisfy({ $0.status == .present }) { return changes }
        try HookEditor.save(url, merged)
        return changes
    }
}
