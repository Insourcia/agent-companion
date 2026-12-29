import Foundation
import GRDB

/// What a session did since your last message, read from the transcript as ingested: no model involved. Shown
/// on the card of a session waiting for you, so coming back to it does not mean scrolling its terminal.
public struct TurnRecap: Equatable, Sendable {
    /// Your last message, and its first line.
    public var since: Date
    public var prompt: String
    /// Last reply of the main thread in this turn.
    public var lastAt: Date
    public var reply: String?
    public var toolCalls: Int
    public var errors: Int
    /// Bash commands, most recent last; `commandCount` counts them all.
    public var commands: [String]
    public var commandCount: Int
    /// Files edited or written, most recent first.
    public var files: [String]
    public var agents: Int

    public var duration: TimeInterval { lastAt.timeIntervalSince(since) }
    public static let shownCommands = 3

    /// A slash command is stored as `<command-name>/goal</command-name>…<command-args>x</command-args>`: shown as typed.
    static func promptText(_ text: String) -> String {
        func tag(_ name: String) -> String? {
            guard let a = text.range(of: "<\(name)>"), let b = text.range(of: "</\(name)>", range: a.upperBound..<text.endIndex) else { return nil }
            return String(text[a.upperBound..<b.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard text.hasPrefix("<command-name>"), let name = tag("command-name") else { return text }
        return [name, tag("command-args") ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// nil when the session has no message of yours, or did nothing since.
    public static func load(_ db: Database, sessionID: String) throws -> TurnRecap? {
        guard let p = try Row.fetchOne(db, sql: """
            SELECT ts, text FROM messages
            WHERE session_id = ? AND subagent_id IS NULL AND type = 'user' AND is_meta = 0 AND tool_result_len = 0
              AND text IS NOT NULL AND trim(text) <> ''
              AND text NOT LIKE '<task-notification>%' AND text NOT LIKE '<local-command-%'
              AND text NOT LIKE '<system-reminder>%' AND text NOT LIKE '<bash-%'
            ORDER BY ts DESC LIMIT 1
            """, arguments: [sessionID]),
            let ts: Int64 = p["ts"], let text: String = p["text"] else { return nil }
        let tools = try Row.fetchAll(db, sql: """
            SELECT t.tool, t.summary FROM tool_calls t JOIN messages m ON m.uuid = t.message_uuid
            WHERE m.session_id = ? AND m.subagent_id IS NULL AND m.ts >= ?
            ORDER BY m.ts, t.id
            """, arguments: [sessionID, ts]).map { (tool: $0["tool"] as String? ?? "", summary: $0["summary"] as String? ?? "") }
        let reply = try Row.fetchOne(db, sql: """
            SELECT ts, text FROM messages
            WHERE session_id = ? AND subagent_id IS NULL AND type = 'assistant' AND ts >= ? AND text IS NOT NULL AND trim(text) <> ''
            ORDER BY ts DESC LIMIT 1
            """, arguments: [sessionID, ts])
        let last = try Int64.fetchOne(db, sql: """
            SELECT max(ts) FROM messages WHERE session_id = ? AND subagent_id IS NULL AND ts >= ?
            """, arguments: [sessionID, ts]) ?? ts
        guard last > ts else { return nil }
        let errors = try Int.fetchOne(db, sql: """
            SELECT count(*) FROM messages WHERE session_id = ? AND subagent_id IS NULL AND ts >= ? AND tool_error = 1
            """, arguments: [sessionID, ts]) ?? 0
        let files = try String.fetchAll(db, sql: """
            SELECT path FROM files_touched WHERE session_id = ? AND op IN ('edit', 'write') AND last_at >= ?
            GROUP BY path ORDER BY max(last_at) DESC
            """, arguments: [sessionID, ts])
        let commands = tools.filter { $0.tool == "Bash" || $0.tool == "PowerShell" }.map { oneLine($0.summary, max: 200) }
        return TurnRecap(
            since: Date(timeIntervalSince1970: Double(ts) / 1000),
            prompt: oneLine(promptText(text), max: 160),
            lastAt: Date(timeIntervalSince1970: Double(last) / 1000),
            reply: (reply?["text"] as String?).map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600)) },
            toolCalls: tools.count, errors: errors,
            commands: Array(commands.suffix(shownCommands)), commandCount: commands.count,
            files: files, agents: tools.filter { $0.tool == "Agent" || $0.tool == "Task" }.count)
    }
}
