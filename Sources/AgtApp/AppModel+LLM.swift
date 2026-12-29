import AgtCore
import AppKit
import Foundation

/// Milestone 4 actions: two-layer texts, open items, analyses, duplicates and merge. Everything goes through the
/// daemon, the database's only writer.
extension AppModel {
    static let providerLabels: [(id: String, label: String)] = [
        ("openrouter", "OpenRouter"), ("claude-p", "claude -p"), ("anthropic", "Anthropic"), ("openai", L("OpenAI-compatible")),
    ]

    func refreshLLMStatus() {
        Task {
            guard daemonConnected, let r = try? await client.call("llm.status") else { return }
            llmStatus = r
        }
    }

    /// At least one provider configured: without one, the sheet shows the §5 empty state.
    var llmConfigured: Bool {
        guard let s = llmStatus else { return true }   // unknown: do not wrongly show the empty state
        return Self.providerLabels.contains { s[$0.id]?.boolValue == true }
    }

    var configuredProviders: [(id: String, label: String)] {
        Self.providerLabels.filter { llmStatus?[$0.id]?.boolValue == true }
    }

    static func taskKey(_ type: String, _ ids: [String]) -> String { "\(type):\(ids.sorted().joined(separator: ","))" }

    /// Runs an on-demand task and waits for its result (the daemon queue runs it ahead of background tasks).
    @discardableResult
    func analyze(_ type: String, ids: [String], provider: String? = nil, params: [String: JSONValue] = [:]) async -> JSONValue? {
        let key = Self.taskKey(type, ids)
        busyTasks.insert(key)
        defer { busyTasks.remove(key) }
        var p = params
        p["type"] = .string(type)
        p["ids"] = .array(ids.map { .string($0) })
        p["wait"] = true
        p["trigger"] = "manual"
        if let provider { p["provider"] = .string(provider) }
        guard let r = await act("analyze.run", p) else { return nil }
        if r["ok"]?.boolValue == false {
            errorMessage = L(format: "%@: failed. %@", TaskLabels.label(type), r["failure"]?.stringValue ?? "")
        }
        return r
    }

    func isBusy(_ type: String, _ ids: [String]) -> Bool { busyTasks.contains(Self.taskKey(type, ids)) }

    func retry(run: Int64) {
        Task { await act("tasks.retry", ["run": .int(run)]) }
    }

    func editText(_ session: String, field: String, value: String) {
        Task { await act("text.edit", ["id": .string(session), "field": .string(field), "value": .string(value)]) }
    }

    /// Renaming = renaming in Claude Code (one name everywhere). An open session keeps its name while it runs:
    /// the `/rename` command is copied, and the app opens its tab so it can be pasted there.
    func rename(_ s: SessionSummary, to name: String) {
        let n = name.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, n != s.title else { return }
        if s.pid != nil {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("/rename \(n)", forType: .string)
            undo = UndoBanner(text: L(format: "“/rename %@” copied: paste it in the session's tab (⌘V then Return)", n), sessions: [])
            Task { await act("sessions.open", ["id": .string(s.id)]) }
            return
        }
        Task { await act("text.edit", ["id": .string(s.id), "field": "title", "value": .string(n)]) }
    }

    func revertText(_ session: String, field: String) {
        Task { await act("text.revert", ["id": .string(session), "field": .string(field)]) }
    }

    func point(_ session: String, _ action: String, point: Int64? = nil, text: String? = nil) {
        var p: [String: JSONValue] = ["id": .string(session), "action": .string(action)]
        if let point { p["point"] = .int(point) }
        if let text { p["text"] = .string(text) }
        Task { await act("point.set", p) }
    }

    /// “Work through these”: the session takes its open items as soon as it is at rest, reopened first if it is closed.
    func workOpenItems(_ s: SessionSummary, reopen: Bool) {
        let p: [String: JSONValue] = ["id": .string(s.id), "ask": true, "reopen": .bool(reopen)]
        guard reopen else { Task { await act("open_items.work", p) }; return }
        whileBusy([s.id], .waking) { _ in await self.act("open_items.work", p) }
    }

    func cancelOpenItems(_ session: String) { Task { await act("open_items.cancel", ["id": .string(session)]) } }

    /// Report on the selection: the result opens in a sheet.
    func report(_ list: [SessionSummary]) {
        Task {
            guard let r = await analyze("report", ids: list.map(\.id)), r["ok"]?.boolValue == true, let id = r["result"]?.intValue,
                  let db = openDB() else { return }
            shownAnalysis = try? await db.read { db in try Queries.analyses(db, kind: "report", limit: 20).first { $0.id == id } }
        }
    }
}

enum TaskLabels {
    static func label(_ type: String) -> String {
        switch type {
        case "title": return L("Title")
        case "journal": return L("Journal")
        case "retrospective": return L("Retrospective")
        case "report": return L("Report")
        case "cleanup": return L("Cleanup")
        case "duplicates": return L("Duplicates")
        case "export": return L("Export")
        case "question": return L("Question")
        case "search": return L("Model search")
        default: return type
        }
    }

    static func cost(_ usd: Double?) -> String? {
        guard let usd else { return nil }
        return usd < 0.01 ? "< " + Format.dollars(0.01, digits: 2) : Format.dollars(usd, digits: 2)
    }
}
