import AgtTools
import Foundation
import Testing

/// Bascule de l'ancien bus vers l'espace d'équipe (écart 109) : seuls les hooks `agent-bus-*` partent, et le retour
/// remet le profil à l'identique.
struct LegacyBusSwitchTests {
    let agco = "'/Users/x/Applications/Agent Companion.app/Contents/Helpers/agco'"

    /// Disposition d'un vrai profil le 2026-11-26 : hooks de l'app, de l'ancien bus (dont la veille de la branche
    /// `feat/bus-reveil-silencieux`), et un hook de l'utilisateur dans le même groupe qu'un script du bus.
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
        // Les options de la veille de l'ancien bus sont gardées telles quelles.
        let rewake = try #require(removed.first { $0.event == "Stop" })
        #expect(rewake.entry.contains("\"asyncRewake\":true"))

        // Retour : chaque hook revient dans son événement, sans doublon à un second passage.
        let back = LegacyBusSwitch.restore(after, removed)
        #expect(LegacyBusSwitch.strip(back).removed.count == removed.count)
        let backHooks = back["hooks"] as! [String: Any]
        #expect((backHooks["Stop"] as! [[String: Any]]).count == 1)
        #expect((backHooks["SessionStart"] as! [[String: Any]]).count == 3)
        let twice = LegacyBusSwitch.restore(back, removed)
        #expect(NSDictionary(dictionary: twice).isEqual(to: back))
        // Un profil sans ancien bus ne change pas.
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

        // Fichier modifié depuis l'aperçu : refus, rien n'est écrit.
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
