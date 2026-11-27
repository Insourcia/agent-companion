import Foundation

/// Bascule d'un Mac de l'ancien bus (scripts `agent-bus-*` du dépôt partagé de l'équipe) vers l'espace d'équipe (écart 109).
///
/// Une seule logique de remise doit tourner par Mac, sinon on ne sait plus d'où vient un message. La bascule retire
/// les hooks des scripts dans chaque profil suivi, arrête et met de côté leurs services launchd, pose le marqueur
/// `~/.agent-bus/disabled` et coupe la lecture de l'ancien bus par l'app. Tout est noté dans un fichier d'état, d'où
/// `--retour` remet chaque chose à sa place. Rien n'est supprimé : les plists sont renommés, les hooks gardés.
public enum LegacyBusSwitch {
    /// Hook de l'ancien bus : une commande dont le premier mot est un script `agent-bus-*` (drain, inbox, rewake…).
    public static func isLegacy(_ command: String?) -> Bool {
        guard let c = command?.trimmingCharacters(in: .whitespaces), !c.isEmpty else { return false }
        let first = c.hasPrefix("'") || c.hasPrefix("\"")
            ? String(c.dropFirst().prefix { $0 != c.first })
            : String(c.prefix { !$0.isWhitespace })
        return (first as NSString).lastPathComponent.hasPrefix("agent-bus-")
    }

    /// Un hook retiré, gardé tel quel pour le retour.
    public struct RemovedHook: Codable, Sendable, Equatable {
        public var event: String
        public var matcher: String?
        /// L'entrée du hook en JSON (type, commande, délai, options), remise à l'identique.
        public var entry: String
        public init(event: String, matcher: String?, entry: String) { self.event = event; self.matcher = matcher; self.entry = entry }
        public var command: String { (Self.object(entry)?["command"] as? String) ?? "" }
        static func object(_ s: String) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] }
    }

    public struct ProfileState: Codable, Sendable, Equatable {
        public var configDir: String
        public var hooks: [RemovedHook]
        public init(configDir: String, hooks: [RemovedHook]) { self.configDir = configDir; self.hooks = hooks }
    }

    public struct LaunchAgent: Codable, Sendable, Equatable {
        public var label: String
        public var plist: String
        /// Nom du fichier mis de côté (`<plist>.agco-off`) : launchd ne le charge plus à l'ouverture de session.
        public var parked: String
        public init(label: String, plist: String, parked: String) { self.label = label; self.plist = plist; self.parked = parked }
    }

    public struct State: Codable, Sendable, Equatable {
        public var at: Int64
        public var profiles: [ProfileState] = []
        public var launchAgents: [LaunchAgent] = []
        /// Bus de l'ancien format que l'app lisait, coupés par la bascule.
        public var buses: [String] = []
        /// Marqueur `~/.agent-bus/disabled` posé par la bascule (absent avant elle).
        public var marker: String?
        public init(at: Int64) { self.at = at }
    }

    /// Retire les hooks de l'ancien bus de `settings` (fonction pure). Les autres hooks et clés restent tels quels ;
    /// un groupe vidé disparaît, comme un événement vidé.
    public static func strip(_ settings: [String: Any]) -> (settings: [String: Any], removed: [RemovedHook]) {
        var o = settings
        guard var hooks = o["hooks"] as? [String: Any] else { return (o, []) }
        var removed: [RemovedHook] = []
        for event in hooks.keys.sorted() {
            guard let groups = hooks[event] as? [[String: Any]] else { continue }
            var kept: [[String: Any]] = []
            for var g in groups {
                let list = (g["hooks"] as? [[String: Any]]) ?? []
                let legacy = list.filter { isLegacy($0["command"] as? String) }
                for e in legacy {
                    let data = (try? JSONSerialization.data(withJSONObject: e, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
                    removed.append(RemovedHook(event: event, matcher: g["matcher"] as? String, entry: String(decoding: data, as: UTF8.self)))
                }
                let rest = list.filter { !isLegacy($0["command"] as? String) }
                if legacy.isEmpty { kept.append(g); continue }
                if rest.isEmpty { continue }
                g["hooks"] = rest
                kept.append(g)
            }
            if kept.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = kept }
        }
        if hooks.isEmpty { o.removeValue(forKey: "hooks") } else { o["hooks"] = hooks }
        return (o, removed)
    }

    /// Remet les hooks retirés (fonction pure), chacun dans un groupe à lui à la fin de son événement. Un hook déjà
    /// présent (même commande, même événement) n'est pas ajouté une seconde fois.
    public static func restore(_ settings: [String: Any], _ removed: [RemovedHook]) -> [String: Any] {
        var o = settings
        var hooks = (o["hooks"] as? [String: Any]) ?? [:]
        for r in removed {
            guard let entry = RemovedHook.object(r.entry) else { continue }
            var groups = (hooks[r.event] as? [[String: Any]]) ?? []
            let present = groups.contains { (($0["hooks"] as? [[String: Any]]) ?? []).contains { $0["command"] as? String == r.command } }
            if present { continue }
            var g: [String: Any] = ["hooks": [entry]]
            if let m = r.matcher { g["matcher"] = m }
            groups.append(g)
            hooks[r.event] = groups
        }
        if !hooks.isEmpty { o["hooks"] = hooks }
        return o
    }

    /// Hooks de l'ancien bus présents dans un profil (aperçu).
    public static func legacyHooks(configDir: String) -> [RemovedHook] {
        let url = URL(fileURLWithPath: configDir).appendingPathComponent("settings.json")
        return strip(ToolsReader.json(url) ?? [:]).removed
    }

    /// Retire les hooks de l'ancien bus du profil. `expected` : empreinte lue à l'aperçu (refus si le fichier a changé).
    public static func stripProfile(configDir: String, expected: String?) throws -> [RemovedHook] {
        let (url, current) = try HookEditor.load(configDir, expected: expected)
        let (next, removed) = strip(current)
        if !removed.isEmpty { try HookEditor.save(url, next) }
        return removed
    }

    public static func restoreProfile(_ p: ProfileState) throws {
        let (url, current) = try HookEditor.load(p.configDir, expected: nil)
        let next = restore(current, p.hooks)
        if !NSDictionary(dictionary: next).isEqual(to: current) { try HookEditor.save(url, next) }
    }

    /// Services launchd de l'ancien bus : `com.agent-bus.*.plist` (démon NATS, notifications).
    public static func launchAgentPlists(in dir: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasPrefix("com.agent-bus.") && $0.hasSuffix(".plist") }.sorted().map { dir.appendingPathComponent($0) }
    }

    public static let parkedSuffix = ".agco-off"
    public static let markerText = """
        Ancien bus coupé sur ce Mac par Agent Companion (agco bus basculer). L'équipe passe par l'espace d'équipe :
        agco bus send <destinataire> "<message>". Pour revenir en arrière : agco bus basculer --retour.

        """
}
