@testable import AgtCore
import Testing

@Suite struct TurnRecapTests {
    @Test func aSlashCommandShowsAsTyped() {
        let stored = "<command-name>/goal</command-name>\n            <command-message>goal</command-message>\n<command-args>fait ca</command-args>"
        #expect(TurnRecap.promptText(stored) == "/goal fait ca")
        #expect(TurnRecap.promptText("<command-name>/clear</command-name>") == "/clear")
        #expect(TurnRecap.promptText("Fix the build") == "Fix the build")
    }
}
