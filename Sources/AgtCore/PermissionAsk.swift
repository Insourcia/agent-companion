import Foundation

/// A permission Claude Code is asking for, held open by the `PermissionRequest` hook (`agco hook permission`) so it
/// can be answered from the app: a notification with Allow and Deny, or the buttons next to a waiting session.
/// Claude Code keeps showing its own dialog in the terminal meanwhile, and whichever answers first wins; a
/// decision returned by the hook after the dialog was answered there is ignored (checked with 2.1.347).
///
/// Only what the notification shows leaves the hook: the tool name and a one-line summary of its input
/// (the command, the file, the address). The daemon keeps it in memory, never in the database.
public struct PermissionAsk: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var sessionID: String
    public var tool: String
    public var summary: String
    public var createdAt: Int64

    enum CodingKeys: String, CodingKey { case id, sessionID = "session_id", tool, summary, createdAt = "created_at" }

    public init(id: String, sessionID: String, tool: String, summary: String, createdAt: Int64) {
        self.id = id; self.sessionID = sessionID; self.tool = tool; self.summary = summary; self.createdAt = createdAt
    }

    /// Tools whose prompt is a question to answer, not a yes or no: the hook leaves them to the terminal.
    public static let skippedTools: Set<String> = Set(AgentHooks.questionTools)

    /// Polling interval of the hook, and how long it waits at most (under the hook's timeout).
    public static let pollInterval: TimeInterval = 0.4
    public static let maxWait: TimeInterval = 3_540
    /// Text Claude reads when the request is denied from the app.
    public static let denyMessage = "The user denied this from Agent Companion."

    /// What the request is about, on one line: the command for Bash, the file for an edit, the address for a fetch.
    public static func describe(tool: String, input: [String: Any]) -> String {
        func s(_ k: String) -> String? { (input[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let text: String
        switch tool {
        case "Bash", "PowerShell": text = s("command") ?? tool
        case "Edit", "MultiEdit", "Write", "Read", "NotebookEdit": text = s("file_path") ?? s("notebook_path") ?? tool
        case "WebFetch": text = s("url") ?? tool
        case "WebSearch": text = s("query") ?? tool
        case "Glob", "Grep": text = s("pattern") ?? tool
        case "Agent", "Task": text = s("description") ?? s("prompt") ?? tool
        default:
            // MCP and other tools: the first short string argument says enough.
            text = input.keys.sorted().compactMap { k in s(k).map { "\(k): \($0)" } }.first ?? tool
        }
        return oneLine(text, max: 300)
    }

    /// Hook output that answers the request.
    public static func hookOutput(allow: Bool) -> String {
        var decision: [String: Any] = ["behavior": allow ? "allow" : "deny"]
        if !allow { decision["message"] = denyMessage }
        let o: [String: Any] = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]]
        let data = (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
