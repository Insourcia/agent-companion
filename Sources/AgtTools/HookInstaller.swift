import AgtCore
import Foundation

/// Agent Companion `hooks` block (`agco hook <event>`) to merge into a profile's `settings.json`.
/// Key-by-key merge: each event gets its own group, appended after the user's groups, which are
/// never modified. An existing `agco hook` command is recognized (same path: nothing to do;
/// different path, after the app moved: replaced in place). Written by `HookEditor` (fingerprint
/// required, `settings.json.agt-bak` backup, read back). Same idea as Happy's `generateHookSettings.ts`, no code reused.
public enum HookInstaller {
    public struct Spec: Sendable, Equatable {
        public var event: String
        public var matcher: String?
        /// Hook run in the background: Claude Code does not wait for it to finish. All except UserPromptSubmit, whose
        /// output carries room messages, and the watch, which has its own mode.
        public var async: Bool
        /// Claude Code timeout, in seconds. `agco hook` gives up on its own well before that (300 ms).
        public var timeout: Int
        /// `agco hook` argument: the event itself, or `rewake` for the watch.
        public var arg: String
        /// `asyncRewake` watch: Claude Code leaves it running, and wakes the model with its output when it
        /// exits with code 2 (`agco hook rewake`).
        public var rewake: Bool

        public init(event: String, matcher: String?, async: Bool, timeout: Int, arg: String? = nil, rewake: Bool = false) {
            self.event = event; self.matcher = matcher; self.async = async; self.timeout = timeout
            self.arg = arg ?? event; self.rewake = rewake
        }

        /// Displayed name: the event, followed by the argument when it differs.
        public var label: String { arg == event ? event : "\(event) (\(arg))" }
    }

    /// Watch timeout: 20 days, so that a session left open for days still hears what comes for it. It was 12 h until
    /// 2026-12-27: six sessions out of ten open that day had gone deaf. Claude Code hands it to a JavaScript timer, which
    /// overflows at 24.8 days and would then end the watch at once. The watch stops on its own just before
    /// (`HookRewake.maxAge`), and the end of every turn restarts one that is gone.
    public static let rewakeTimeout = 20 * 86_400
    /// Permission hook timeout: an hour. It gives up on its own just before (`PermissionAsk.maxWait`).
    public static let permissionTimeout = 3_600
    /// Line shown in the terminal when the watch wakes the session, in the app's language at install time.
    /// The 📬 sets it apart from Claude Code's other events (asked for on 2026-11-29). The arrival time cannot go
    /// here: Claude Code reads this line from settings.json, so it is written at the top of the wake text instead
    /// (`RoomInbox.wakeContext`).
    public static var rewakeSummary: String { "📬 " + L("Agent Companion: message or notice for this session") }
    /// Start of the reminder the model reads on wake-up. Without it, Claude Code presents the output as a "blocking
    /// error from a Stop hook" (seen on 2026-11-26), which is not what is happening.
    public static let rewakeMessage = AgentHooks.rewakeMessage

    /// PostToolUse is not installed: it would run `agco` after every tool of every session, only to
    /// clear a wait the registry already clears (it goes back to `busy` after the permission, and
    /// `HookOverlay` then drops the hook's wait). `agco hook PostToolUse` is still accepted if added
    /// by hand.
    public static let specs: [Spec] = [
        Spec(event: "SessionStart", matcher: nil, async: true, timeout: 5),
        Spec(event: "UserPromptSubmit", matcher: nil, async: false, timeout: 3),
        Spec(event: "PreToolUse", matcher: AgentHooks.questionTools.joined(separator: "|"), async: true, timeout: 5),
        Spec(event: "Notification", matcher: "permission_prompt|idle_prompt|elicitation_dialog", async: true, timeout: 5),
        Spec(event: "Stop", matcher: nil, async: true, timeout: 5),
        Spec(event: "StopFailure", matcher: nil, async: true, timeout: 5),
        // Waits for an answer given in the app; Claude Code's own dialog stays on screen meanwhile.
        Spec(event: "PermissionRequest", matcher: nil, async: false, timeout: permissionTimeout, arg: "permission"),
        // Watch for an idle session: armed at startup, restarted at the end of every turn (one per process).
        Spec(event: "SessionStart", matcher: nil, async: false, timeout: rewakeTimeout, arg: "rewake", rewake: true),
        Spec(event: "Stop", matcher: nil, async: false, timeout: rewakeTimeout, arg: "rewake", rewake: true),
        // A turn cut by an API error ends with this event instead of Stop: woken by a message, then failed, a session had
        // no watch left. Checked on 2.1.358: Claude Code runs it, and its output wakes the session.
        Spec(event: "StopFailure", matcher: nil, async: false, timeout: rewakeTimeout, arg: "rewake", rewake: true),
    ]

    public static func command(agco: String, event: String) -> String { "\(shellQuoted(agco)) hook \(event)" }

    /// An `agco hook <event>` command installed by us, whatever the path of `agco`.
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

    /// Does an already installed watch have today's settings? Otherwise it is rewritten (`rewakeMessage` added
    /// on 2026-11-26). The summary is not compared: it follows the app's language at install time.
    static func sameWatch(_ x: [String: Any], _ s: Spec) -> Bool {
        x["asyncRewake"] as? Bool == true && x["timeout"] as? Int == s.timeout && x["rewakeMessage"] as? String == rewakeMessage
            && x["rewakeSummary"] as? String == rewakeSummary
    }

    /// The block alone, as it would be added to an empty `settings.json`.
    public static func block(agco: String) -> [String: Any] {
        var h: [String: Any] = [:]
        for s in specs {
            var g: [String: Any] = ["hooks": [entry(s, agco: agco)]]
            if let m = s.matcher { g["matcher"] = m }
            h[s.event] = ((h[s.event] as? [[String: Any]]) ?? []) + [g]
        }
        return ["hooks": h]
    }

    /// Merges the block into `settings` (pure function). Other keys and the user's hooks are
    /// kept as they are.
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

    /// Agent Companion hooks missing from this profile, by displayed name (`Spec.label`, the event for
    /// ordinary hooks). Empty: everything is installed.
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
        /// Block to merge, as readable JSON (what `--dry-run` prints).
        public var block: String
        /// Fingerprint of the `settings.json` read: writing is refused if it changed in the meantime.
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

    /// Writes the merge. `expected`: the fingerprint returned by the preview.
    @discardableResult
    public static func install(configDir: String, agco: String, expected: String?) throws -> [Change] {
        let (url, current) = try HookEditor.load(configDir, expected: expected)
        let (merged, changes) = merge(current, agco: agco)
        if changes.allSatisfy({ $0.status == .present }) { return changes }
        try HookEditor.save(url, merged)
        return changes
    }
}
