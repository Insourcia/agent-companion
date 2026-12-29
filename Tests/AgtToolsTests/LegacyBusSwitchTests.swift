import AgtTools
import Foundation
import Testing

/// Switching from the old bus to the team space (gap 109): only the `agent-bus-*` hooks go, and switching back
/// restores the profile exactly.
struct LegacyBusSwitchTests {
    let agco = "'/Users/x/Applications/Agent Companion.app/Contents/Helpers/agco'"

    /// Layout of a real profile on 2026-11-26: the app's hooks, the old bus's (including the watch from the
    /// `feat/bus-reveil-silencieux` branch), and a user hook in the same group as a bus script.
    var settings: [String: Any] {
        [
            "model": "opus",
            "hooks": [
                "SessionStart": [
                    ["hooks": [["type": "command", "command": "/Users/x/.agent-bus/hooks/agent-bus-inbox.sh"]]],
                    ["hooks": [["type": "command", "command": "\(agco) hook SessionStart", "async": true, "timeout": 5]]],
                    ["hooks": [["type": "command", "command": "/Users/x/.agent-bus/hooks/agent-bus-rewake.sh", "asyncRewake": true,
                                "timeout": 43200, "rewakeSummary": "📬 Message reçu sur le bus inter-sessions"]]],
                ],
                "UserPromptSubmit": [
                    ["hooks": [["type": "command", "command": "/Users/x/.agent-bus/hooks/agent-bus-drain.sh UserPromptSubmit"],
                               ["type": "command", "command": "~/.claude/hooks/titre.sh"]]],
                    ["hooks": [["type": "command", "command": "\(agco) hook UserPromptSubmit", "timeout": 3]]],
                ],
                "Stop": [
                    ["hooks": [["type": "command", "command": "'/Users/x/.agent-bus/hooks/agent-bus-rewake.sh'", "asyncRewake": true]]],
                ],
            ] as [String: Any],
        ]
    }

    @Test func onlyAgentBusScriptsAreLegacy() {
        #expect(LegacyBusSwitch.isLegacy("/Users/x/.agent-bus/hooks/agent-bus-drain.sh UserPromptSubmit"))
        #expect(LegacyBusSwitch.isLegacy("'/Users/x/.team-shared/hooks/agent-bus-rewake.sh'"))
        #expect(LegacyBusSwitch.isLegacy("agent-bus-inbox.sh"))
        #expect(!LegacyBusSwitch.isLegacy("\(agco) hook Stop"))
        #expect(!LegacyBusSwitch.isLegacy("~/.claude/hooks/titre.sh agent-bus-drain.sh"), "seul le premier mot compte")
        #expect(!LegacyBusSwitch.isLegacy(nil) && !LegacyBusSwitch.isLegacy(""))
    }

    @Test func theSwitchRemovesOnlyTheLegacyHooksAndTheReturnPutsThemBack() throws {
        let (after, removed) = LegacyBusSwitch.strip(settings)
        #expect(removed.map(\.event) == ["SessionStart", "SessionStart", "Stop", "UserPromptSubmit"])
        #expect(after["model"] as? String == "opus")
        let hooks = after["hooks"] as! [String: Any]
        #expect(hooks["Stop"] == nil, "un événement vidé disparaît")
        let start = hooks["SessionStart"] as! [[String: Any]]
        #expect(start.count == 1 && ((start[0]["hooks"] as! [[String: Any]])[0]["command"] as? String)?.hasSuffix("hook SessionStart") == true)
        let ups = hooks["UserPromptSubmit"] as! [[String: Any]]
        #expect(ups.count == 2, "le groupe partagé garde le hook de l'utilisateur")
        #expect(((ups[0]["hooks"] as! [[String: Any]]).map { $0["command"] as? String }) == ["~/.claude/hooks/titre.sh"])
        // The old bus watch's options are kept as they are.
        let rewake = try #require(removed.first { $0.event == "Stop" })
        #expect(rewake.entry.contains("\"asyncRewake\":true"))

        // Switching back: each hook returns to its event, without duplicates on a second pass.
        let back = LegacyBusSwitch.restore(after, removed)
        #expect(LegacyBusSwitch.strip(back).removed.count == removed.count)
        let backHooks = back["hooks"] as! [String: Any]
        #expect((backHooks["Stop"] as! [[String: Any]]).count == 1)
        #expect((backHooks["SessionStart"] as! [[String: Any]]).count == 3)
        let twice = LegacyBusSwitch.restore(back, removed)
        #expect(NSDictionary(dictionary: twice).isEqual(to: back))
        // A profile without the old bus does not change.
        let (same, none) = LegacyBusSwitch.strip(after)
        #expect(none.isEmpty && NSDictionary(dictionary: same).isEqual(to: after))
    }

    @Test func aProfileIsWrittenWithItsFingerprintAndRestored() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bascule-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("settings.json")
        try JSONSerialization.data(withJSONObject: settings).write(to: url)
        #expect(LegacyBusSwitch.legacyHooks(configDir: dir.path).count == 4)

        // File modified since the preview: refused, nothing is written.
        #expect(throws: (any Error).self) { try LegacyBusSwitch.stripProfile(configDir: dir.path, expected: "empreinte-perimee") }
        #expect(LegacyBusSwitch.legacyHooks(configDir: dir.path).count == 4)

        let removed = try LegacyBusSwitch.stripProfile(configDir: dir.path, expected: HookEditor.fingerprint(configDir: dir.path))
        #expect(removed.count == 4 && LegacyBusSwitch.legacyHooks(configDir: dir.path).isEmpty)
        #expect(FileManager.default.fileExists(atPath: url.path + ".agt-bak"))
        try LegacyBusSwitch.restoreProfile(.init(configDir: dir.path, hooks: removed))
        #expect(LegacyBusSwitch.legacyHooks(configDir: dir.path).count == 4)
    }

    @Test func onlyTheBusLaunchAgentsAreListed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agents-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for n in ["com.agent-bus.acme.plist", "com.agent-bus.acme.notify.plist", "app.agentcompanion.daemon.plist",
                  "com.agent-bus.acme.plist.agco-off"] {
            try Data().write(to: dir.appendingPathComponent(n))
        }
        #expect(LegacyBusSwitch.launchAgentPlists(in: dir).map(\.lastPathComponent)
                == ["com.agent-bus.acme.notify.plist", "com.agent-bus.acme.plist"])
    }
}
