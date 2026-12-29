import AgtCore
@testable import AgtLifecycle
import Foundation
import GRDB
import Testing

@Suite struct RestartTests {
    @Test func versionsCompareComponentByComponent() {
        #expect(Transfer.isOlder("2.1.353", than: "2.1.354") == true)
        #expect(Transfer.isOlder("2.1.354", than: "2.1.354") == false)
        #expect(Transfer.isOlder("2.1.99", than: "2.1.100") == true)
        #expect(Transfer.isOlder("2.2.0", than: "2.1.400") == false)
        #expect(Transfer.isOlder("2.1", than: "2.1.1") == true)
        #expect(Transfer.isOlder("?", than: "2.1.1") == nil)
    }

    @Test func modelArgumentRejectsShellCharacters() {
        #expect(Transfer.isModelArgument("opus"))
        #expect(Transfer.isModelArgument("claude-opus-5-5[1m]"))
        #expect(!Transfer.isModelArgument("opus; rm"))
        #expect(!Transfer.isModelArgument("$(x)"))
        #expect(!Transfer.isModelArgument(""))
    }

    @Test func theModelIsReadBackFromTheStoredCommand() {
        for model in ["opus", "claude-opus-5-5[1m]"] {
            #expect(Lifecycle.storedModel(in: Lifecycle.resume("cd /tmp && claude --resume x", model: model)) == model)
        }
        #expect(Lifecycle.resume("claude --resume x", model: nil) == "claude --resume x")
        #expect(Lifecycle.storedModel(in: "claude --resume x") == nil)
        #expect(Lifecycle.storedModel(in: "cd '/tmp/a --model b' && claude --resume x") == nil, "a folder name is not a model")
        #expect(Lifecycle.storedModel(in: nil) == nil)
    }

    /// A restart that cannot type in the tab leaves the session asleep there: the wake-up starts on the model chosen.
    @Test func aRestartLeftInTheTabWakesUpOnTheChosenModel() throws {
        let sb = try LSandbox()
        let id = "aaaaaaaa-1111-4111-8111-111111111111"
        try sb.write("p1", id, [sb.line("u1", nil, id, "bonjour")])
        try sb.write("p2", "eeeeeeee-5555-4555-8555-555555555555", [sb.line("u-e", nil, "eeeeeeee-5555-4555-8555-555555555555", "ailleurs")])
        try sb.ingester.fullScan()
        try sb.pool.write { try $0.execute(sql: "INSERT INTO sleep_states(session_id, slept_at, resume_command, cwd) VALUES(?, 1, 'x', ?)", arguments: [id, sb.project]) }
        #expect(try sb.lifecycle.target(id).model == nil)
        sb.transfer.keepResume(id, Lifecycle.resume("x", model: "claude-opus-5-5[1m]"))
        #expect(try sb.lifecycle.target(id).resumeCommand.hasSuffix(" --model 'claude-opus-5-5[1m]'"))
        // Moved to another profile meanwhile, it keeps the model.
        try sb.transfer.retargetSleep(id, to: try sb.transfer.profile("p2"), resume: "y")
        #expect(try sb.lifecycle.wakeHere(id).model == "claude-opus-5-5[1m]")
        #expect(try sb.lifecycle.target(id).model == nil, "used once")
    }
}
