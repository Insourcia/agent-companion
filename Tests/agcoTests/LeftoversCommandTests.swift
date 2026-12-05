@testable import agco
import ArgumentParser
import Testing

/// `agco leftovers`: the subcommands parse, and `kill` takes exactly one target.
@Suite struct LeftoversCommandTests {
    func parse<T: ParsableCommand>(_ args: [String], as _: T.Type) throws -> T {
        let c = try AgtCommand.parseAsRoot(args)
        return try #require(c as? T, "\(args) → \(type(of: c))")
    }

    @Test func subcommands() throws {
        _ = try parse(["leftovers"], as: LeftoversListCommand.self)
        _ = try parse(["leftovers", "list", "--json"], as: LeftoversListCommand.self)
        #expect(try parse(["leftovers", "kill", "4242"], as: LeftoversKillCommand.self).pid == 4242)
        #expect(try parse(["leftovers", "kill", "--session", "90cf8a47"], as: LeftoversKillCommand.self).session == "90cf8a47")
        #expect(try parse(["leftovers", "kill", "--all"], as: LeftoversKillCommand.self).all)
        #expect(try parse(["leftovers", "protect", "ollama", "redis"], as: LeftoversProtectCommand.self).words == ["ollama", "redis"])
        #expect(try parse(["leftovers", "protect"], as: LeftoversProtectCommand.self).words.isEmpty)
        #expect(try parse(["leftovers", "unprotect", "--reset"], as: LeftoversUnprotectCommand.self).reset)
        let auto = try parse(["leftovers", "auto", "on", "--delay", "30"], as: LeftoversAutoCommand.self)
        #expect(auto.state == "on" && auto.delay == 30)
        #expect(try parse(["leftovers", "history", "--days", "7"], as: LeftoversHistoryCommand.self).days == 7)
    }

    @Test func invalidTargetsAreRefused() {
        for args in [["leftovers", "kill"], ["leftovers", "kill", "4242", "--all"], ["leftovers", "kill", "--session", "x", "--all"],
                     ["leftovers", "unprotect"], ["leftovers", "auto", "maybe"]] {
            #expect(throws: (any Error).self, "\(args)") { _ = try AgtCommand.parseAsRoot(args) }
        }
    }
}
