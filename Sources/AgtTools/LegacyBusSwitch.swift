import AgtCore
import Foundation

/// Switches a Mac from the old bus (`agent-bus-*` scripts from the team's shared repository) to the team space (gap 109).
///
/// Only one delivery logic must run per Mac, otherwise there is no telling where a message came from. The switch removes
/// the scripts' hooks from each tracked profile, stops and sets aside their launchd services, sets the
/// `~/.agent-bus/disabled` marker and turns off the app's reading of the old bus. Everything is recorded in a state file,
/// from which `--revert` puts each thing back in place. Nothing is deleted: plists are renamed, hooks kept.
public enum LegacyBusSwitch {
    /// Old bus hook: a command whose first word is an `agent-bus-*` script (drain, inbox, rewake…).
    public static func isLegacy(_ command: String?) -> Bool {
        guard let c = command?.trimmingCharacters(in: .whitespaces), !c.isEmpty else { return false }
        let first = c.hasPrefix("'") || c.hasPrefix("\"")
            ? String(c.dropFirst().prefix { $0 != c.first })
            : String(c.prefix { !$0.isWhitespace })
        return (first as NSString).lastPathComponent.hasPrefix("agent-bus-")
    }

    /// A removed hook, kept as is for the way back.
    public struct RemovedHook: Codable, Sendable, Equatable {
        public var event: String
        public var matcher: String?
        /// The hook entry as JSON (type, command, timeout, options), restored identically.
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
        /// Name of the set-aside file (`<plist>.agco-off`): launchd no longer loads it at login.
        public var parked: String
        public init(label: String, plist: String, parked: String) { self.label = label; self.plist = plist; self.parked = parked }
    }

    public struct State: Codable, Sendable, Equatable {
        public var at: Int64
        public var profiles: [ProfileState] = []
        public var launchAgents: [LaunchAgent] = []
        /// Old-format buses the app was reading, turned off by the switch.
        public var buses: [String] = []
        /// `~/.agent-bus/disabled` marker set by the switch (absent before it).
        public var marker: String?
        public init(at: Int64) { self.at = at }
    }

    /// Removes the old bus hooks from `settings` (pure function). Other hooks and keys stay as they are;
    /// an emptied group disappears, as does an emptied event.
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

    /// Restores the removed hooks (pure function), each in its own group at the end of its event. A hook already
    /// present (same command, same event) is not added a second time.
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

    /// Old bus hooks present in a profile (preview).
    public static func legacyHooks(configDir: String) -> [RemovedHook] {
        let url = URL(fileURLWithPath: configDir).appendingPathComponent("settings.json")
        return strip(ToolsReader.json(url) ?? [:]).removed
    }

    /// Removes the old bus hooks from the profile. `expected`: fingerprint read at preview (refused if the file changed).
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

    /// Old bus launchd services: `com.agent-bus.*.plist` (NATS daemon, notifications).
    public static func launchAgentPlists(in dir: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasPrefix("com.agent-bus.") && $0.hasSuffix(".plist") }.sorted().map { dir.appendingPathComponent($0) }
    }

    public static let parkedSuffix = ".agco-off"
    public static let markerText = L("""
        Old bus turned off on this Mac by Agent Companion (agco bus switch). The team goes through the team space:
        agco bus send <recipient> "<message>". To go back: agco bus switch --revert.

        """)
}
