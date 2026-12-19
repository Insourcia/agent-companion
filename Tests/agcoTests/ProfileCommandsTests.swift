@testable import agco
import ArgumentParser
import Testing

/// Command line of the profile choice: what the shell's claude function sends, and the folder rules.
@Suite struct ProfileCommandsTests {
    func parse<T: ParsableCommand>(_ args: [String], as _: T.Type) throws -> T {
        let c = try AgtCommand.parseAsRoot(args)
        return try #require(c as? T, "\(args) → \(type(of: c))")
    }

    @Test func pickTakesWhatTheFunctionSends() throws {
        let a = try parse(["profiles", "pick", "--shell", "--account=-odd", "--cwd=/u/work"], as: ProfilesPickCommand.self)
        #expect(a.shell && !a.quiet && a.account == "-odd" && a.cwd == "/u/work", "a name starting with a dash, after =")
        let r = try parse(["profiles", "pick", "--shell", "--cwd=/u", "--resume=abc"], as: ProfilesPickCommand.self)
        #expect(r.resume == "abc" && !r.continueLatest)
        let c = try parse(["profiles", "pick", "--shell", "--cwd=/u", "--continue"], as: ProfilesPickCommand.self)
        #expect(c.continueLatest && c.account == nil)
        let empty = try parse(["profiles", "pick", "--shell", "--account", ""], as: ProfilesPickCommand.self)
        #expect(empty.account == "", "an empty name reaches the daemon, which says what is expected")
        #expect(throws: (any Error).self, "hence the separate form in the shell function") {
            try AgtCommand.parseAsRoot(["profiles", "pick", "--shell", "--account="])
        }
        // The version 1 block still calls this form.
        let old = try parse(["profiles", "pick", "--quiet", "--resume", "abc"], as: ProfilesPickCommand.self)
        #expect(old.quiet && old.resume == "abc" && old.cwd == nil)
    }

    @Test func launchKeepsClaudeArgumentsWithoutExposingAToken() throws {
        let c = try parse(["profiles", "launch", "--config-dir", "/u/.claude-loan", "--", "--resume", "session id", "", "--verbose"],
                          as: ProfilesLaunchCommand.self)
        #expect(c.configDir == "/u/.claude-loan")
        #expect(c.arguments == ["--resume", "session id", "", "--verbose"])
    }

    @Test func ruleCommands() throws {
        _ = try parse(["profiles", "rules"], as: ProfilesRulesCommand.self)
        let add = try parse(["profiles", "rule", "add", "~/Work", "work"], as: ProfilesRuleAddCommand.self)
        #expect(add.folder == "~/Work" && add.profile == "work")
        let remove = try parse(["profiles", "rule", "remove", "~/Work"], as: ProfilesRuleRemoveCommand.self)
        #expect(remove.folder == "~/Work")
        #expect(throws: (any Error).self) { try AgtCommand.parseAsRoot(["profiles", "rule", "add", "~/Work"]) }
    }

    @Test func foldersAreMadeAbsolute() {
        #expect(absoluteFolder("/u/work/../perso/") == "/u/perso")
        #expect(absoluteFolder("~/x").hasSuffix("/x") && absoluteFolder("~/x").hasPrefix("/"))
        #expect(absoluteFolder("rel").hasPrefix("/"))
    }
}
