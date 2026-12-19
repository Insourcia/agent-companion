@testable import AgtCore
import Foundation
import Testing

/// The shell's claude function, run for real under zsh and bash (macOS's bash 3.2) in a temporary home, with a fake
/// `agco` that logs its arguments and a fake `claude` that prints what it received. Then the versioned block and its
/// refresh in place.
@Suite struct ShellHookTests {
    let home: String
    let bin: String
    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("agco-shell-\(UUID().uuidString)").path
        bin = home + "/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        // Answers by argument, like `agco profiles pick --shell`: the folder on the first line, then messages.
        try executable("agco", """
            #!/bin/sh
            for a in "$@"; do printf '[%s]' "$a" >> "$AGCO_LOG"; done; echo >> "$AGCO_LOG"
            if [ "$1" = profiles ] && [ "$2" = launch ]; then
              dir=$4; shift 4
              [ "$1" != "--" ] || shift
              CLAUDE_CONFIG_DIR=$dir; export CLAUDE_CONFIG_DIR
              command claude "$@"
              exit
            fi
            case "$*" in
              *--account=nope*) printf '\\nclaude: unknown account “nope”. Profiles: perso, work\\n'; exit 4 ;;
              *--account=work*) echo /p/.claude-work ;;
              *--account=silent*) exit 1 ;;
              *"--account ") printf '\\nclaude: --account needs a profile name.\\n'; exit 4 ;;
              *--cwd=*/ruled*) printf '/p/.claude-rule\\nclaude: work has reached its 5-hour limit.\\n' ;;
              *) echo /p/.claude-auto ;;
            esac
            """)
        try executable("claude", """
            #!/bin/sh
            printf 'dir=%s' "$CLAUDE_CONFIG_DIR"; for a in "$@"; do printf ' <%s>' "$a"; done; echo
            """)
    }

    func executable(_ name: String, _ text: String) throws {
        try text.write(toFile: bin + "/" + name, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/" + name)
    }

    struct Run { var out: [String]; var err: String; var agco: [String] }

    /// Runs the block then `calls` under `shell`, with `set -u` to catch an unset variable.
    func run(_ shell: String, _ calls: String, agco: String? = nil) throws -> Run {
        let log = home + "/agco.log"
        try "".write(toFile: log, atomically: true, encoding: .utf8)
        let script = ShellHook.block(agco: agco ?? bin + "/agco") + "\nset -u\n" + calls + "\n"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = shell.hasSuffix("zsh") ? ["-f", "-c", script] : ["--norc", "--noprofile", "-c", script]
        p.environment = ["PATH": "\(bin):/usr/bin:/bin", "HOME": home, "AGCO_LOG": log]
        p.currentDirectoryURL = URL(fileURLWithPath: home)
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        try p.run(); p.waitUntilExit()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return Run(out: text.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init),
                   err: String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                   agco: (try String(contentsOfFile: log, encoding: .utf8)).split(separator: "\n").map(String.init))
    }

    static let shells = ["/bin/zsh", "/bin/bash"]

    @Test(arguments: shells) func accountIsConsumedAndTheRestPassesUntouched(shell: String) throws {
        let r = try run(shell, """
            claude --account work -p "hello world" 'it'\\''s' ""
            claude --account=work --resume abc
            claude 'a  b' '*' '$HOME' "line1
            line2"
            claude -- --account work
            """)
        #expect(r.out == ["dir=/p/.claude-work <-p> <hello world> <it's> <>",
                          "dir=/p/.claude-work <--resume> <abc>",
                          "dir=/p/.claude-auto <a  b> <*> <$HOME> <line1", "line2>",
                          "dir=/p/.claude-auto <--> <--account> <work>"], "\(shell)")
        #expect(r.agco.first == "[profiles][pick][--shell][--account=work]", "\(shell)")
        #expect(r.agco.filter { $0.contains("[pick]") }[1] == "[profiles][pick][--shell][--account=work]",
                "an explicit account outranks the resumed session")
        #expect(r.agco.filter { $0.contains("[pick]") }.last?.hasPrefix("[profiles][pick][--shell][--cwd=") == true,
                "after --, --account belongs to Claude Code")
        #expect(r.agco.contains { $0.hasPrefix("[profiles][launch]") }, "the launcher injects a borrowed token without printing it")
        #expect(r.err.isEmpty, "\(r.err)")
    }

    @Test(arguments: shells) func resumeAndContinueReachPick(shell: String) throws {
        let r = try run(shell, "claude -r s1 --verbose\nclaude --resume=s2\nclaude --resume --model x\nclaude -c -p hi\nclaude --continue\nclaude -p hello")
        let cwd = "[--cwd=\(normalizeCwd(home))]"  // the shell starts with the physical path
        #expect(r.agco.filter { $0.contains("[pick]") } == ["[profiles][pick][--shell]\(cwd)[--resume=s1]", "[profiles][pick][--shell]\(cwd)[--resume=s2]",
                           "[profiles][pick][--shell]\(cwd)", "[profiles][pick][--shell]\(cwd)[--continue]",
                           "[profiles][pick][--shell]\(cwd)[--continue]", "[profiles][pick][--shell]\(cwd)"], "\(shell)")
        #expect(r.out == ["dir=/p/.claude-auto <-r> <s1> <--verbose>", "dir=/p/.claude-auto <--resume=s2>",
                         "dir=/p/.claude-auto <--resume> <--model> <x>", "dir=/p/.claude-auto <-c> <-p> <hi>",
                         "dir=/p/.claude-auto <--continue>", "dir=/p/.claude-auto <-p> <hello>"], "\(shell)")
    }

    @Test(arguments: shells) func anUnknownAccountStartsNothing(shell: String) throws {
        let r = try run(shell, "claude --account nope x; echo \"rc=$?\"\nclaude -p --account; echo \"rc=$?\"\nclaude --account silent; echo \"rc=$?\"")
        #expect(r.out == ["rc=1", "rc=1", "rc=1"], "Claude Code never started (\(shell))")
        let lines = r.err.split(separator: "\n").map(String.init)
        #expect(lines.count == 3, "\(r.err)")
        #expect(lines[0] == "claude: unknown account “nope”. Profiles: perso, work")
        #expect(lines[1] == "claude: --account needs a profile name.")
        #expect(lines[2].contains("“silent”") && lines[2].contains("was not started"), "agco that cannot tell: still nothing started")
    }

    @Test(arguments: shells) func explicitChoicesAndTheLimitWarning(shell: String) throws {
        try FileManager.default.createDirectory(atPath: home + "/ruled", withIntermediateDirectories: true)
        let r = try run(shell, "CLAUDE_CONFIG_DIR=/mine claude a b\nCLAUDE_CONFIG_DIR=/mine claude --account work a\ncd ruled && claude x")
        #expect(r.out == ["dir=/mine <a> <b>", "dir=/p/.claude-work <a>", "dir=/p/.claude-rule <x>"], "\(shell)")
        #expect(r.agco.filter { $0.contains("[pick]") }.count == 2, "CLAUDE_CONFIG_DIR alone does not ask the app")
        #expect(r.err == "claude: work has reached its 5-hour limit.\n", "the warning goes to stderr, once")
    }

    @Test(arguments: shells) func withoutAgco(shell: String) throws {
        try FileManager.default.createDirectory(atPath: home + "/.claude-work", withIntermediateDirectories: true)
        let r = try run(shell, "claude x\nclaude --account work y\nclaude --account nope z; echo \"rc=$?\"", agco: home + "/missing/agco")
        #expect(r.out == ["dir= <x>", "dir=\(home)/.claude-work <y>", "rc=1"], "\(shell)")
        #expect(r.err.contains("“nope”") && r.err.contains("Agent Companion is not answering"))
    }

    // MARK: Versioned block

    /// The block written by version 1 (before --account and folder rules), word for word.
    func versionOne(agco: String) -> String {
        let q = shellQuoted(agco)
        return """
        \(ShellHook.begin)
        claude() {
          if [ -z "${CLAUDE_CONFIG_DIR:-}" ] && [ -x \(q) ]; then
            local agco_dir agco_resume="" agco_prev=""
            for agco_a in "$@"; do
              case "$agco_prev" in -r|--resume) agco_resume="$agco_a" ;; esac
              case "$agco_a" in --resume=*) agco_resume="${agco_a#--resume=}" ;; esac
              agco_prev="$agco_a"
            done
            if [ -n "$agco_resume" ]; then
              agco_dir="$(\(q) profiles pick --quiet --resume "$agco_resume" 2>/dev/null)"
            else
              agco_dir="$(\(q) profiles pick --quiet 2>/dev/null)"
            fi
            if [ -n "$agco_dir" ]; then
              CLAUDE_CONFIG_DIR="$agco_dir" command claude "$@"
              return
            fi
          fi
          command claude "$@"
        }
        \(ShellHook.end)
        """
    }

    @Test func versionAndAgcoAreReadBack() {
        #expect(ShellHook.inspect(block: versionOne(agco: "/Apps/Agent Companion.app/Contents/Helpers/agco"))
                == .init(version: 1, agco: "/Apps/Agent Companion.app/Contents/Helpers/agco"))
        for path in ["/Apps/Bob's Tools/agco", "/usr/local/bin/agco", "/a b/c"] {
            #expect(ShellHook.inspect(block: ShellHook.block(agco: path)) == .init(version: ShellHook.version, agco: path), "\(path)")
        }
    }

    @Test func anOutdatedBlockIsRefreshedInPlace() throws {
        let rc = home + "/.zshrc"
        try "export A=1\n\n\(versionOne(agco: bin + "/agco"))\nalias ll='ls -l'\n".write(toFile: rc, atomically: true, encoding: .utf8)
        #expect(ShellHook.outdated(rc: rc))
        #expect(try ShellHook.refresh(rc: rc, agco: "/elsewhere/agco"))
        let text = try String(contentsOfFile: rc, encoding: .utf8)
        #expect(text.hasPrefix("export A=1\n\n\(ShellHook.begin)\n# version \(ShellHook.version)."), "the block stays where it was")
        #expect(text.hasSuffix("\(ShellHook.end)\nalias ll='ls -l'\n"))
        #expect(text.contains("agco_bin=\(bin)/agco "), "the agco of the installed block, still there, is kept")
        #expect(!ShellHook.outdated(rc: rc))
        #expect(try ShellHook.refresh(rc: rc, agco: "/elsewhere/agco") == false, "up to date: nothing written")
    }

    @Test func aBlockWhoseAgcoHasGoneGetsTheAppsOne() throws {
        let rc = home + "/.zshrc"
        try ShellHook.install(rc: rc, agco: "/Volumes/Old/Agent Companion.app/Contents/Helpers/agco")
        #expect(try ShellHook.refresh(rc: rc, agco: bin + "/agco"))
        #expect(ShellHook.inspect(rc: rc)?.agco == bin + "/agco")
    }

    @Test func refreshNeverInstalls() throws {
        let rc = home + "/.zshrc"
        try "export A=1\n".write(toFile: rc, atomically: true, encoding: .utf8)
        #expect(try ShellHook.refresh(rc: rc, agco: bin + "/agco") == false)
        #expect(try String(contentsOfFile: rc, encoding: .utf8) == "export A=1\n")
        #expect(try ShellHook.refresh(rc: home + "/.missing", agco: bin + "/agco") == false)
    }

    @Test func aSymlinkedStartupFileStaysALink() throws {
        let dotfiles = home + "/dotfiles"
        try FileManager.default.createDirectory(atPath: dotfiles, withIntermediateDirectories: true)
        try "export A=1\n".write(toFile: dotfiles + "/zshrc", atomically: true, encoding: .utf8)
        let rc = home + "/.zshrc"
        try FileManager.default.createSymbolicLink(atPath: rc, withDestinationPath: dotfiles + "/zshrc")
        try ShellHook.install(rc: rc, agco: bin + "/agco")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: rc) == dotfiles + "/zshrc")
        #expect(try String(contentsOfFile: dotfiles + "/zshrc", encoding: .utf8).contains(ShellHook.begin))
        try ShellHook.uninstall(rc: rc)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: rc) == dotfiles + "/zshrc")
        #expect(try String(contentsOfFile: dotfiles + "/zshrc", encoding: .utf8) == "export A=1\n")
    }
}
