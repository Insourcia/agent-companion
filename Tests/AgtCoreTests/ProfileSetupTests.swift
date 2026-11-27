@testable import AgtCore
import Foundation
import Testing

/// Ajout d'un compte, partage de configuration et fonction claude du shell, dans un faux dossier personnel.
@Suite struct ProfileSetupTests {
    let home: String
    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("agco-home-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    }
    func write(_ rel: String, _ text: String) throws {
        let p = (home as NSString).appendingPathComponent(rel)
        try FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: p, atomically: true, encoding: .utf8)
    }
    func read(_ rel: String) -> String? { try? String(contentsOfFile: (home as NSString).appendingPathComponent(rel), encoding: .utf8) }
    func link(_ rel: String) -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: (home as NSString).appendingPathComponent(rel)) }

    @Test func namesAndCreation() throws {
        #expect(ProfileSetup.sanitize("Travail Perso") == "travail-perso")
        #expect(ProfileSetup.sanitize("Équipe #2") == "equipe-2")
        #expect(ProfileSetup.sanitize(" / ") == nil)
        let dir = try ProfileSetup.create(home: home, name: "Travail")
        #expect(dir == home + "/.claude-travail")
        let attrs = try FileManager.default.attributesOfItem(atPath: dir)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect(FileManager.default.fileExists(atPath: dir + "/projects"), "la découverte des profils attend projects/")
        #expect(throws: AgtError.self) { try ProfileSetup.create(home: home, name: "travail") }
    }

    @Test func shareLinksCopiesAndNeverOverwrites() throws {
        let src = home + "/.claude-1", dst = home + "/.claude-2"
        try write(".claude-1/skills/a/SKILL.md", "a")
        try write(".claude-1/CLAUDE.md", "règles")
        try write(".claude-1/agents/x.md", "x")
        try write(".claude-1/settings.json", #"{"model":"opus","statusLine":{"type":"command","command":"/app/statusline/statusline-1.sh"}}"#)
        try write(".claude-1/.claude.json", #"{"oauthAccount":{"accountUuid":"A"},"mcpServers":{"notion":{"command":"n"},"exa":{"command":"e"}}}"#)
        try write(".claude-1/projects/-p-x/memory/MEMORY.md", "m")
        try write(".claude-2/agents/autre.md", "différent")               // la cible a déjà ses agents : on n'y touche pas
        try write(".claude-2/.claude.json", #"{"oauthAccount":{"accountUuid":"B"},"mcpServers":{"exa":{"command":"mien"}}}"#)

        let r = try ProfileSetup.share(from: src, to: dst, statuslineDir: "/app/statusline")
        #expect(r.linked == ["skills", "CLAUDE.md"])
        #expect(r.skipped == ["agents"])
        #expect(link(".claude-2/skills") == src + "/skills")
        #expect(read(".claude-2/CLAUDE.md") == "règles")
        #expect(r.settingsCopied)
        let settings = try JSONSerialization.jsonObject(with: Data((read(".claude-2/settings.json") ?? "").utf8)) as? [String: Any]
        #expect(settings?["model"] as? String == "opus" && settings?["statusLine"] == nil, "la statusline de l'app est propre à chaque profil")
        #expect(r.mcpAdded == ["notion"], "exa existe déjà côté cible : gardé tel quel")
        let acct = try JSONSerialization.jsonObject(with: Data((read(".claude-2/.claude.json") ?? "").utf8)) as? [String: Any]
        #expect((acct?["oauthAccount"] as? [String: Any])?["accountUuid"] as? String == "B", "la connexion de la cible est intacte")
        #expect(((acct?["mcpServers"] as? [String: Any])?["exa"] as? [String: Any])?["command"] as? String == "mien")
        #expect(r.memoryLinked == ["-p-x"] && read(".claude-2/projects/-p-x/memory/MEMORY.md") == "m")

        // Deuxième passage : rien de nouveau, rien d'écrasé.
        let again = try ProfileSetup.share(from: src, to: dst, statuslineDir: "/app/statusline")
        #expect(again.linked.isEmpty && again.mcpAdded.isEmpty && again.memoryLinked.isEmpty && !again.settingsCopied)
        #expect(again.already == ["skills", "CLAUDE.md"])
    }

    @Test func linkedSourcesPointToTheRealFolder() throws {
        try write(".claude/skills/a/SKILL.md", "a")
        try FileManager.default.createDirectory(atPath: home + "/.claude-1", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: home + "/.claude-1/skills", withDestinationPath: home + "/.claude/skills")
        let r = try ProfileSetup.share(from: home + "/.claude-1", to: try ProfileSetup.create(home: home, name: "neuf"), mcp: false)
        #expect(r.linked == ["skills"])
        let dest = try #require(link(".claude-neuf/skills"))
        #expect(URL(fileURLWithPath: dest).resolvingSymlinksInPath().path == URL(fileURLWithPath: home + "/.claude/skills").resolvingSymlinksInPath().path,
                "pas de chaîne de liens : la cible vise le vrai dossier")
    }

    @Test func shellFunctionInstallsOnceAndLeavesTheRestAlone() throws {
        let rc = home + "/.zshrc"
        try "export PATH=$HOME/bin:$PATH\nalias ll='ls -l'\n".write(toFile: rc, atomically: true, encoding: .utf8)
        #expect(try ShellHook.install(rc: rc, agco: "/Apps/Agent Companion.app/Contents/Helpers/agco"))
        #expect(try ShellHook.install(rc: rc, agco: "/Apps/Agent Companion.app/Contents/Helpers/agco") == false, "déjà en place")
        let text = try String(contentsOfFile: rc, encoding: .utf8)
        #expect(text.components(separatedBy: ShellHook.begin).count == 2)
        #expect(text.contains("'/Apps/Agent Companion.app/Contents/Helpers/agco' profiles pick --quiet"))
        #expect(text.contains("${CLAUDE_CONFIG_DIR:-}"), "un CLAUDE_CONFIG_DIR posé est respecté")
        #expect(try ShellHook.uninstall(rc: rc))
        #expect(try String(contentsOfFile: rc, encoding: .utf8) == "export PATH=$HOME/bin:$PATH\nalias ll='ls -l'\n")
        #expect(ShellHook.rcFile(home: "/h", shell: "/bin/bash") == "/h/.bashrc" && ShellHook.rcFile(home: "/h", shell: "/bin/zsh") == "/h/.zshrc")
    }

    @Test func shellFunctionRunsUnderZsh() throws {
        // La fonction réelle, avec un faux agco et un faux claude : le profil choisi arrive dans CLAUDE_CONFIG_DIR.
        let bin = home + "/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        try "#!/bin/sh\necho /p/.claude-2\n".write(toFile: bin + "/agco", atomically: true, encoding: .utf8)
        try "#!/bin/sh\necho \"dir=$CLAUDE_CONFIG_DIR args=$*\"\n".write(toFile: bin + "/claude", atomically: true, encoding: .utf8)
        for f in ["agco", "claude"] { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/" + f) }
        let script = ShellHook.block(agco: bin + "/agco") + "\nclaude --resume x\nCLAUDE_CONFIG_DIR=/mien claude\n"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-f", "-c", script]
        p.environment = ["PATH": "\(bin):/usr/bin:/bin"]
        let out = Pipe(); p.standardOutput = out
        try p.run(); p.waitUntilExit()
        let lines = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init)
        #expect(lines == ["dir=/p/.claude-2 args=--resume x", "dir=/mien args="])
    }

    @Test func anExistingClaudeCommandBlocksTheInstall() throws {
        let rc = home + "/.zshrc"
        for own in ["claude() {\n  command claude \"$@\"\n}\n", "function claude {\n}\n", "alias claude='claude --verbose'\n"] {
            try ("export A=1\n" + own).write(toFile: rc, atomically: true, encoding: .utf8)
            #expect(ShellHook.conflict(rc: rc) != nil, "« \(own) » est repéré")
            #expect(throws: ShellHook.Conflict.self) { try ShellHook.install(rc: rc, agco: "/a/agco") }
            #expect(try String(contentsOfFile: rc, encoding: .utf8) == "export A=1\n" + own, "rien n'est ajouté")
            #expect(try ShellHook.install(rc: rc, agco: "/a/agco", force: true), "--force passe outre")
            #expect(ShellHook.conflict(rc: rc) != nil, "notre propre bloc n'est pas compté, la commande d'origine l'est")
        }
        try "alias claude-2='x'\nclaude-1() { :; }\n".write(toFile: rc, atomically: true, encoding: .utf8)
        #expect(ShellHook.conflict(rc: rc) == nil, "claude-1 ou claude-2 ne sont pas la commande claude")
        try ShellHook.install(rc: rc, agco: "/a/agco")
        #expect(ShellHook.conflict(rc: rc) == nil, "le bloc de l'app seul n'est pas un conflit")
    }

    @Test func theShellFunctionPassesTheResumedSessionToPick() throws {
        // Faux agco qui rend un dossier selon --resume : zsh et bash, les deux formes de l'option.
        let bin = home + "/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        try "#!/bin/sh\nif [ \"$4\" = --resume ]; then echo /p/.claude-$5; else echo /p/.claude-auto; fi\n".write(toFile: bin + "/agco", atomically: true, encoding: .utf8)
        try "#!/bin/sh\necho \"$CLAUDE_CONFIG_DIR\"\n".write(toFile: bin + "/claude", atomically: true, encoding: .utf8)
        for f in ["agco", "claude"] { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/" + f) }
        let script = ShellHook.block(agco: bin + "/agco") + "\nclaude -r s1 --verbose\nclaude --resume=s2\nclaude --resume\nclaude -p hello\n"
        for shell in ["/bin/zsh", "/bin/bash"] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: shell)
            p.arguments = shell.hasSuffix("zsh") ? ["-f", "-c", script] : ["--norc", "-c", script]
            p.environment = ["PATH": "\(bin):/usr/bin:/bin"]
            let out = Pipe(); p.standardOutput = out
            try p.run(); p.waitUntilExit()
            let lines = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init)
            #expect(lines == ["/p/.claude-s1", "/p/.claude-s2", "/p/.claude-auto", "/p/.claude-auto"], "\(shell)")
        }
    }
}
