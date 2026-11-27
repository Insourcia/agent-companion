@testable import AgtCore
import Foundation
import Testing

/// Installation à la carte du kit, sur des profils jetables : deux profils qui partagent leur settings.json et
/// leur CLAUDE.md par des liens (comme `~/.claude-1` et `~/.claude-2`), les commandes `claude` et `npx` simulées.
@Suite struct KitInstallerTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("agco-kit-inst-\(UUID().uuidString)", isDirectory: true)

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [(exe: String, args: [String], env: [String: String])] = []
        func record(_ exe: String, _ args: [String], _ env: [String: String]) { lock.withLock { calls.append((exe, args, env)) } }
        var all: [(exe: String, args: [String], env: [String: String])] { lock.withLock { calls } }
        func take() -> [String] {
            lock.withLock {
                defer { calls = [] }
                return calls.map { c in
                    let who = c.env["CLAUDE_CONFIG_DIR"].map { "[\(($0 as NSString).lastPathComponent)] " } ?? ""
                    return who + c.args.filter { $0 != "--json" }.joined(separator: " ")
                }
            }
        }
    }

    struct Setup {
        let installer: KitInstaller
        let recorder: Recorder
        let p1: String, p2: String
        let sharedSettings: URL, sharedClaudeMd: URL
    }

    func setup() throws -> Setup {
        let fm = FileManager.default
        let home = root.appendingPathComponent("home")
        let shared = home.appendingPathComponent(".claude")
        let p1 = home.appendingPathComponent(".claude-1"), p2 = home.appendingPathComponent(".claude-2")
        for d in [shared, p1, p2, home.appendingPathComponent(".claude/skills/s2")] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        let settings = shared.appendingPathComponent("settings.json"), md = shared.appendingPathComponent("CLAUDE.md")
        try Data(#"{"model": "sonnet", "permissions": {"allow": ["Read"]}}"#.utf8).write(to: settings)
        try Data("# Mes règles\n".utf8).write(to: md)
        for p in [p1, p2] {
            try fm.createSymbolicLink(at: p.appendingPathComponent("settings.json"), withDestinationURL: settings)
            try fm.createSymbolicLink(at: p.appendingPathComponent("CLAUDE.md"), withDestinationURL: md)
        }
        let rec = Recorder()
        let tools = KitTools(claude: "/fake/claude", npx: "/fake/npx", home: home) { exe, args, env, _ in
            rec.record(exe, args, env)
            return (0, exe.hasSuffix("claude") ? #"{"outcome":"ok"}"# : "ok")
        }
        let inst = KitInstaller(team: "e_essai", teamName: "Essai", dir: root.appendingPathComponent("support/kit/e_essai"), tools: tools)
        return Setup(installer: inst, recorder: rec, p1: p1.path, p2: p2.path, sharedSettings: settings, sharedClaudeMd: md)
    }

    func kit(_ version: Int, env: String, script: String) -> KitBundle {
        var b = KitBundle(note: nil, claudeMd: "Répondre en français (\(version)).", settings: ["env": ["EQUIPE": .string(env)], "permissions": ["allow": ["Read", "Bash(git status)"]]],
                          skills: [KitSkillSource(depot: "gitlab.com/equipe/skills", skills: ["s1", "s2"])],
                          plugins: [KitPlugin(name: "outils", version: "1.0.0", files: [
                            KitFile(path: ".claude-plugin/plugin.json", executable: false, data: Data(#"{"name":"outils"}"#.utf8)),
                            KitFile(path: "scripts/x.sh", executable: true, data: Data(script.utf8)),
                          ])])
        b.version = version
        return b
    }

    @Test func installsUpdatesAndRemovesWithoutTouchingTheRest() throws {
        let s = try setup()
        let inst = s.installer
        let originalSettings = try KitSettings.load(s.sharedSettings)
        let originalMd = try String(contentsOf: s.sharedClaudeMd, encoding: .utf8)
        let all = KitChoice(settings: true, claudeMd: true, plugins: ["outils"], skills: ["s1", "s2"], profiles: [s.p1, s.p2])

        // Installation : un seul settings.json et un seul CLAUDE.md réels, deux profils Claude Code distincts.
        let v1 = kit(1, env: "un", script: "echo 1")
        let (st1, r1) = inst.apply(v1, choice: all, now: 10)
        #expect(st1.version == 1 && st1.settingsLayers.count == 1 && st1.claudeMdFiles.count == 1)
        let merged = try KitSettings.load(s.sharedSettings)
        #expect(merged["env"] == ["EQUIPE": "un"] && merged["permissions"]?["allow"] == ["Read", "Bash(git status)"] && merged["model"] == "sonnet")
        let md = try String(contentsOf: s.sharedClaudeMd, encoding: .utf8)
        #expect(md.hasPrefix("# Mes règles\n") && md.contains("\n@agco-kit-e_essai.md\n"))
        let common = s.sharedClaudeMd.deletingLastPathComponent().appendingPathComponent("agco-kit-e_essai.md")
        #expect(try String(contentsOf: common, encoding: .utf8) == "Répondre en français (1).")
        let market = inst.marketplace
        #expect(market == "agco-e-essai")
        #expect(s.recorder.take() == [
            "[.claude-1] plugin marketplace add \(inst.marketplaceDir.path)", "[.claude-1] plugin install outils@\(market)",
            "[.claude-2] plugin marketplace add \(inst.marketplaceDir.path)", "[.claude-2] plugin install outils@\(market)",
            "-y skills add gitlab.com/equipe/skills -s s1 -g -a claude-code -y",
        ])
        // s2 est déjà là, posé par autre chose : il n'est pas remplacé.
        #expect(r1.errors.count == 1 && r1.errors[0].contains("s2") && st1.skills == ["s1": "gitlab.com/equipe/skills"])
        #expect(r1.restartNeeded && st1.choice.skills == ["s1", "s2"])

        // Même kit : rien ne se relance côté plugins et skills.
        _ = inst.apply(v1, choice: all, now: 11)
        #expect(s.recorder.take() == ["[.claude-1] plugin marketplace update \(market)", "[.claude-2] plugin marketplace update \(market)"])

        // Nouvelle version : réglages remplacés, plugin mis à jour (ses fichiers ont changé), skills de branche rafraîchis.
        let (st2, _) = inst.apply(kit(2, env: "deux", script: "echo 2"), choice: all, now: 20)
        let s2 = try KitSettings.load(s.sharedSettings)
        #expect(st2.version == 2 && s2["env"] == ["EQUIPE": "deux"])
        #expect(try String(contentsOf: common, encoding: .utf8) == "Répondre en français (2).")
        #expect(s.recorder.take() == [
            "[.claude-1] plugin marketplace update \(market)", "[.claude-1] plugin update outils@\(market)",
            "[.claude-2] plugin marketplace update \(market)", "[.claude-2] plugin update outils@\(market)",
            "-y skills update s1 -g -y",
        ])

        // Un profil décoché : ses plugins partent, la couche commune reste (fichier partagé avec l'autre profil).
        var one = all
        one.profiles = [s.p1]
        let (st3, _) = inst.apply(kit(2, env: "deux", script: "echo 2"), choice: one, now: 30)
        #expect(st3.plugins.keys.sorted() == [KitInstaller.real(s.p1)] && st3.settingsLayers.count == 1)
        #expect(s.recorder.take() == ["[.claude-1] plugin marketplace update \(market)",
                                      "[.claude-2] plugin uninstall outils@\(market)", "[.claude-2] plugin marketplace remove \(market)"])

        // Tout retirer : le profil revient à l'identique, et le kit ne laisse rien.
        let (st4, r4) = inst.apply(nil, choice: .none, now: 40)
        #expect(r4.errors.isEmpty && st4 == {
            var e = KitInstallState(); e.notifiedVersion = nil; return e
        }())
        #expect(try KitSettings.load(s.sharedSettings) == originalSettings)
        #expect(try String(contentsOf: s.sharedClaudeMd, encoding: .utf8) == originalMd)
        #expect(!FileManager.default.fileExists(atPath: common.path) && !FileManager.default.fileExists(atPath: inst.marketplaceDir.path))
        #expect(s.recorder.take() == ["[.claude-1] plugin uninstall outils@\(market)", "[.claude-1] plugin marketplace remove \(market)",
                                      "-y skills remove s1 -g -y"])
    }

    @Test func repositoriesCompareAcrossSpellings() {
        #expect(KitInstaller.sameRepo("https://gitlab.com/Equipe/skills.git", "gitlab.com/equipe/skills"))
        #expect(KitInstaller.sameRepo("vercel-labs/skills", "https://github.com/vercel-labs/skills"))
        #expect(KitInstaller.sameRepo("gitlab.com/a/b#v2", "gitlab.com/a/b"))
        #expect(!KitInstaller.sameRepo("gitlab.com/a/b", "gitlab.com/a/c"))
    }

    /// Le vrai `claude plugin` sur un profil jetable (`AGCO_KIT_CLAUDE=1`) : marketplace locale, installation,
    /// mise à jour quand les fichiers changent, retrait.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGCO_KIT_CLAUDE"] != nil && KitTools.detect().claude != nil))
    func realClaudeInstallsTheLocalMarketplace() throws {
        let profile = root.appendingPathComponent("profil")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        var tools = KitTools.detect()
        tools.npx = nil
        let inst = KitInstaller(team: "e_essai", teamName: "Essai", dir: root.appendingPathComponent("kit"), tools: tools)
        let choice = KitChoice(plugins: ["outils"], profiles: [profile.path])
        let (st1, r1) = inst.apply(kit(1, env: "un", script: "echo 1"), choice: choice)
        #expect(r1.errors.isEmpty, "\(r1.errors)")
        let listed = tools.run(tools.claude!, ["plugin", "list", "--json"], ["CLAUDE_CONFIG_DIR": profile.path], 60).1
        #expect(listed.contains("outils@agco-e-essai") && listed.contains(st1.plugins.values.first?["outils"] ?? "?"))
        let (st2, r2) = inst.apply(kit(2, env: "un", script: "echo 2"), choice: choice)
        #expect(r2.errors.isEmpty && r2.done.contains { $0.contains("mis à jour") }, "\(r2)")
        let after = tools.run(tools.claude!, ["plugin", "list", "--json"], ["CLAUDE_CONFIG_DIR": profile.path], 60).1
        #expect(after.contains(st2.plugins.values.first?["outils"] ?? "?"))
        let (_, r3) = inst.apply(nil, choice: .none)
        #expect(r3.errors.isEmpty, "\(r3.errors)")
        let settings = try KitSettings.load(profile.appendingPathComponent("settings.json"))
        #expect(settings["enabledPlugins"] == [:] && settings["extraKnownMarketplaces"] == [:])
    }
}
