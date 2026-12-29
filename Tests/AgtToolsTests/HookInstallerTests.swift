@testable import AgtCore
@testable import AgtTools
import Foundation
import Testing

/// Agent Companion's `hooks` block: key-by-key merge into `settings.json`, on temporary files.
struct HookInstallerTests {
    let agco = "/Applications/Agent Companion.app/Contents/MacOS/agco"

    func tempProfile(_ settings: String?) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hooks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let settings { try Data(settings.utf8).write(to: dir.appendingPathComponent("settings.json")) }
        return dir
    }

    func read(_ dir: URL) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("settings.json"))) as! [String: Any]
    }

    @Test func theCommandIsQuotedAndRecognized() {
        let c = HookInstaller.command(agco: agco, event: "Stop")
        #expect(c == "'/Applications/Agent Companion.app/Contents/MacOS/agco' hook Stop")
        #expect(HookInstaller.isOurs(c, event: "Stop"))
        #expect(HookInstaller.isOurs("/usr/local/bin/agco hook Stop", event: "Stop"))
        #expect(!HookInstaller.isOurs(c, event: "Notification"))
        #expect(!HookInstaller.isOurs("~/.claude/hooks/notify.sh hook Stop", event: "Stop"))
        #expect(!HookInstaller.isOurs("agco hooks list", event: "Stop"))
    }

    @Test func mergingKeepsTheUserHooksAndOtherKeys() throws {
        let user: [String: Any] = [
            "model": "opus",
            "hooks": [
                "Stop": [["hooks": [["type": "command", "command": "~/.claude/hooks/say-done.sh"]]]],
                "PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": "~/.claude/hooks/guard.sh"]]]],
                "SubagentStop": [["hooks": [["type": "command", "command": "x"]]]],
            ],
        ]
        let (merged, changes) = HookInstaller.merge(user, agco: agco)
        #expect(changes.count == HookInstaller.specs.count && changes.allSatisfy { $0.status == .added })
        #expect(merged["model"] as? String == "opus")
        let hooks = merged["hooks"] as! [String: Any]
        #expect((hooks["SubagentStop"] as! [[String: Any]]).count == 1)
        let stop = hooks["Stop"] as! [[String: Any]]
        #expect(stop.count == 3)
        #expect(((stop[0]["hooks"] as! [[String: Any]])[0]["command"] as? String) == "~/.claude/hooks/say-done.sh")
        let ours = (stop[1]["hooks"] as! [[String: Any]])[0]
        #expect(ours["async"] as? Bool == true && ours["timeout"] as? Int == 5)
        // The watch: a separate asyncRewake hook, rerun at the end of each turn and at startup.
        let watch = (stop[2]["hooks"] as! [[String: Any]])[0]
        #expect(watch["command"] as? String == HookInstaller.command(agco: agco, event: "rewake"))
        #expect(watch["asyncRewake"] as? Bool == true && watch["async"] == nil)
        #expect(watch["timeout"] as? Int == HookInstaller.rewakeTimeout && watch["rewakeSummary"] as? String == HookInstaller.rewakeSummary)
        #expect(watch["rewakeMessage"] as? String == HookInstaller.rewakeMessage)
        let start = hooks["SessionStart"] as! [[String: Any]]
        #expect(start.count == 2 && ((start[1]["hooks"] as! [[String: Any]])[0]["asyncRewake"] as? Bool) == true)
        #expect(changes.map(\.event).contains("Stop (rewake)"))
        let pre = hooks["PreToolUse"] as! [[String: Any]]
        #expect(pre.count == 2 && pre[1]["matcher"] as? String == "AskUserQuestion|ExitPlanMode")
        // UserPromptSubmit writes to stdout: it runs in the foreground.
        let ups = ((hooks["UserPromptSubmit"] as! [[String: Any]])[0]["hooks"] as! [[String: Any]])[0]
        #expect(ups["async"] == nil)

        // Second pass: nothing changes.
        let (again, changes2) = HookInstaller.merge(merged, agco: agco)
        #expect(changes2.allSatisfy { $0.status == .present })
        #expect(NSDictionary(dictionary: again).isEqual(to: merged))
    }

    @Test func aMovedAgcoIsUpdatedInPlace() throws {
        let (first, _) = HookInstaller.merge([:], agco: "/old/place/agco")
        let (moved, changes) = HookInstaller.merge(first, agco: agco)
        #expect(changes.allSatisfy { $0.status == .updated })
        let stop = (moved["hooks"] as! [String: Any])["Stop"] as! [[String: Any]]
        #expect(stop.count == 2)
        #expect(((stop[0]["hooks"] as! [[String: Any]])[0]["command"] as? String) == HookInstaller.command(agco: agco, event: "Stop"))
        #expect(((stop[1]["hooks"] as! [[String: Any]])[0]["command"] as? String) == HookInstaller.command(agco: agco, event: "rewake"))
    }

    @Test func installWritesOnlyAfterThePreviewAndRefusesAChangedFile() throws {
        let dir = try tempProfile(#"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"say done"}]}]},"theme":"dark"}"#)
        let p = try HookInstaller.preview(configDir: dir.path, agco: agco)
        #expect(!p.upToDate && p.fingerprint != nil)
        #expect(p.block.contains("\"UserPromptSubmit\""))
        // Preview: the file has not moved.
        #expect(HookInstaller.missing(configDir: dir.path).count == HookInstaller.specs.count)

        // File modified between the preview and the write: refused.
        try Data(#"{"theme":"light"}"#.utf8).write(to: dir.appendingPathComponent("settings.json"))
        #expect(throws: ToolsFailure.self) { try HookInstaller.install(configDir: dir.path, agco: agco, expected: p.fingerprint) }

        let p2 = try HookInstaller.preview(configDir: dir.path, agco: agco)
        try HookInstaller.install(configDir: dir.path, agco: agco, expected: p2.fingerprint)
        let o = try read(dir)
        #expect(o["theme"] as? String == "light")
        #expect(HookInstaller.missing(configDir: dir.path).isEmpty)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("settings.json.agt-bak").path))
        #expect(try HookInstaller.preview(configDir: dir.path, agco: agco).upToDate)
    }

    @Test func aProfileInstalledBeforeTheWatcherOnlyLacksIt() throws {
        // Profile installed before the watch: the six ordinary hooks, nothing else.
        var hooks: [String: Any] = [:]
        for s in HookInstaller.specs where !s.rewake {
            hooks[s.event] = [["hooks": [["type": "command", "command": HookInstaller.command(agco: agco, event: s.arg)]]]]
        }
        let data = try JSONSerialization.data(withJSONObject: ["hooks": hooks])
        let dir = try tempProfile(String(decoding: data, as: UTF8.self))
        #expect(HookInstaller.missing(configDir: dir.path) == ["SessionStart (rewake)", "Stop (rewake)", "StopFailure (rewake)"])
        let p = try HookInstaller.preview(configDir: dir.path, agco: agco)
        #expect(p.changes.filter { $0.status == .added }.map(\.event) == ["SessionStart (rewake)", "Stop (rewake)", "StopFailure (rewake)"])
        #expect(!HookInstaller.missing(configDir: dir.path).contains("UserPromptSubmit"), "les salles restent remises au tour suivant")
    }

    /// Claude Code passes the timeout to a JavaScript timer: past 2^31 - 1 ms it fires at once.
    @Test func theWatchLastsForDaysAndFitsAJavaScriptTimer() {
        let watches = HookInstaller.specs.filter(\.rewake)
        #expect(watches.map(\.event) == ["SessionStart", "Stop", "StopFailure"])
        #expect(watches.allSatisfy { $0.timeout >= 7 * 86_400 && $0.timeout * 1000 < Int(Int32.max) })
    }

    @Test func aWatcherInstalledWithOlderSettingsIsRewritten() throws {
        let (current, _) = HookInstaller.merge([:], agco: agco)
        var hooks = current["hooks"] as! [String: Any]
        var stop = hooks["Stop"] as! [[String: Any]]
        var watch = (stop[1]["hooks"] as! [[String: Any]])[0]
        watch["rewakeMessage"] = nil
        stop[1]["hooks"] = [watch]
        hooks["Stop"] = stop
        let (fixed, changes) = HookInstaller.merge(["hooks": hooks], agco: agco)
        #expect(changes.first { $0.event == "Stop (rewake)" }?.status == .updated)
        #expect(changes.filter { $0.status != .present }.count == 1)
        let again = ((fixed["hooks"] as! [String: Any])["Stop"] as! [[String: Any]])[1]["hooks"] as! [[String: Any]]
        #expect(again[0]["rewakeMessage"] as? String == HookInstaller.rewakeMessage)
    }

    /// The terminal line changed in 0.5.7 (📬): a watch installed before is rewritten, otherwise it would never show.
    @Test func aWatcherWithAnOlderSummaryIsRewritten() throws {
        let (current, _) = HookInstaller.merge([:], agco: agco)
        var hooks = current["hooks"] as! [String: Any]
        var stop = hooks["Stop"] as! [[String: Any]]
        var watch = (stop[1]["hooks"] as! [[String: Any]])[0]
        watch["rewakeSummary"] = "Message received by Agent Companion"
        stop[1]["hooks"] = [watch]
        hooks["Stop"] = stop
        let (fixed, changes) = HookInstaller.merge(["hooks": hooks], agco: agco)
        #expect(changes.first { $0.event == "Stop (rewake)" }?.status == .updated)
        let again = ((fixed["hooks"] as! [String: Any])["Stop"] as! [[String: Any]])[1]["hooks"] as! [[String: Any]]
        #expect(again[0]["rewakeSummary"] as? String == HookInstaller.rewakeSummary)
    }

    @Test func aProfileWithoutSettingsGetsANewFile() throws {
        let dir = try tempProfile(nil)
        let p = try HookInstaller.preview(configDir: dir.path, agco: agco)
        #expect(p.fingerprint == nil)
        try HookInstaller.install(configDir: dir.path, agco: agco, expected: nil)
        #expect(Set((try read(dir)["hooks"] as! [String: Any]).keys) == Set(AgentHooks.events).subtracting(["PostToolUse"]).union(["PermissionRequest"]))
    }
}
