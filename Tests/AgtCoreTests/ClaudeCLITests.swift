@testable import AgtCore
import Foundation
import Testing

/// Environment of the `claude` processes launched by the daemon.
@Suite struct ClaudeCLITests {
    @Test func userIsAlwaysSetSoTheKeychainItemKeepsItsAccount() {
        let env = ClaudeCLI.cleanEnvironment(configDir: "/p/.claude-2", base: ["PATH": "/bin", "HOME": "/Users/x"])
        #expect(env["USER"] == NSUserName(), "sans USER, Claude Code écrit un élément du trousseau au compte « unknown »")
        #expect(env["LOGNAME"] == NSUserName())
        #expect(env["CLAUDE_CONFIG_DIR"] == "/p/.claude-2")
    }

    @Test func parentSessionAndApiKeyVariablesAreDropped() {
        let env = ClaudeCLI.cleanEnvironment(configDir: "/p/.claude-1", base: [
            "USER": "nina", "CLAUDE_CODE_SESSION_ID": "abc", "ANTHROPIC_API_KEY": "k", "AGT_SUPPORT_DIR": "/x", "TERM": "xterm",
        ])
        #expect(env["USER"] == "nina")
        #expect(env["CLAUDE_CODE_SESSION_ID"] == nil && env["ANTHROPIC_API_KEY"] == nil && env["AGT_SUPPORT_DIR"] == nil)
        #expect(env["TERM"] == "xterm")
    }
}
