import AgtLive
import Testing

struct TerminalKindTests {
    @Test func testExplicitSettingWins() {
        #expect(TerminalKind.resolve("terminal") == .terminal)
        #expect(TerminalKind.resolve("iterm") == .iterm)
    }

    @Test func testAutoFollowsInstalledITerm() {
        let expected: TerminalKind = TerminalKind.iterm.isInstalled ? .iterm : .terminal
        #expect(TerminalKind.resolve(nil) == expected)
        #expect(TerminalKind.resolve("auto") == expected)
        #expect(TerminalKind.terminal.isInstalled, Comment(rawValue: "Terminal est livré avec macOS"))
    }

    @Test func testTabKindFromIdentifier() {
        let tabs = Scripts.parseSessions("1\t2\tterminal-4417-2\t/dev/ttys004\t\n1\t1\t8E1F0A7C-1111-2222-3333-444455556666\t/dev/ttys001\t\n")
        #expect(tabs.map(\.kind) == [.terminal, .iterm])
    }

    @Test func testTerminalListingParsesLikeITerm() {
        // Sortie du script de Terminal : fenêtre, onglet, identifiant, tty, titre, séparés par des tabulations.
        let out = "4417\t1\tterminal-4417-1\t/dev/ttys003\t\n4417\t2\tterminal-4417-2\t/dev/ttys004\tclaude\n"
        let tabs = Scripts.parseSessions(out)
        #expect(tabs.count == 2)
        #expect(tabs[1].tty == "/dev/ttys004")
        #expect(tabs[1].kind == .terminal)
    }

    @Test func testTerminalScriptsTargetTerminalAndQuote() {
        let s = TerminalScripts.newTab(command: "cd '/tmp/a b' && claude --resume \"x\"")
        #expect(s.contains("tell application \"Terminal\""))
        #expect(s.contains("do script"))
        #expect(s.contains("\\\"x\\\""), Comment(rawValue: "les guillemets de la commande sont échappés"))
        #expect(TerminalScripts.focus(tty: "/dev/ttys004").contains("\"/dev/ttys004\""))
        #expect(TerminalKind.terminal.newTab(command: "ls") == TerminalScripts.newTab(command: "ls"))
        #expect(TerminalKind.iterm.focus(tty: "/dev/x") == Scripts.focus(tty: "/dev/x"))
    }
}
