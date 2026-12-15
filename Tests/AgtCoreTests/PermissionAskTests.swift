@testable import AgtCore
import Foundation
import Testing

/// What the permission hook shows of a request, and the answer it gives Claude Code.
@Suite struct PermissionAskTests {
    @Test func summaryNamesWhatTheRequestIsAbout() {
        #expect(PermissionAsk.describe(tool: "Bash", input: ["command": "npm test\n  --watch"]) == "npm test --watch")
        #expect(PermissionAsk.describe(tool: "Edit", input: ["file_path": "/a/b.swift", "old_string": "x"]) == "/a/b.swift")
        #expect(PermissionAsk.describe(tool: "WebFetch", input: ["url": "https://example.com", "prompt": "p"]) == "https://example.com")
        #expect(PermissionAsk.describe(tool: "mcp__github__get_issue", input: ["repo": "a/b", "number": 3]) == "repo: a/b")
        #expect(PermissionAsk.describe(tool: "Bash", input: [:]) == "Bash")
        #expect(PermissionAsk.describe(tool: "Bash", input: ["command": String(repeating: "a", count: 500)]).count == 300)
    }

    @Test func questionsStayInTheTerminal() {
        #expect(PermissionAsk.skippedTools.contains("AskUserQuestion"))
        #expect(PermissionAsk.skippedTools.contains("ExitPlanMode"))
    }

    @Test func hookOutputFollowsTheDecisionSchema() throws {
        func decision(_ allow: Bool) throws -> [String: Any] {
            let o = try JSONSerialization.jsonObject(with: Data(PermissionAsk.hookOutput(allow: allow).utf8)) as? [String: Any]
            let h = o?["hookSpecificOutput"] as? [String: Any]
            #expect(h?["hookEventName"] as? String == "PermissionRequest")
            return try #require(h?["decision"] as? [String: Any])
        }
        let allow = try decision(true)
        #expect(allow["behavior"] as? String == "allow" && allow["message"] == nil)
        let deny = try decision(false)
        #expect(deny["behavior"] as? String == "deny" && deny["message"] as? String == PermissionAsk.denyMessage)
    }
}
