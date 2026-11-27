import AgtCore
import AppKit
import Foundation

/// Actions du jalon 4 : textes à deux couches, points ouverts, analyses, doublons et fusion. Tout passe par le
/// démon, seul écrivain de la base.
extension AppModel {
    static let providerLabels: [(id: String, label: String)] = [
        ("openrouter", "OpenRouter"), ("claude-p", "claude -p"), ("anthropic", "Anthropic"), ("openai", "Compatible OpenAI"),
    ]

    func refreshLLMStatus() {
        Task {
            guard daemonConnected, let r = try? await client.call("llm.status") else { return }
            llmStatus = r
        }
    }

    /// Au moins un fournisseur réglé : sans lui, la fiche montre l'état vide du §5.
    var llmConfigured: Bool {
        guard let s = llmStatus else { return true }   // inconnu : ne pas afficher l'état vide à tort
        return Self.providerLabels.contains { s[$0.id]?.boolValue == true }
    }

    var configuredProviders: [(id: String, label: String)] {
        Self.providerLabels.filter { llmStatus?[$0.id]?.boolValue == true }
    }

    static func taskKey(_ type: String, _ ids: [String]) -> String { "\(type):\(ids.sorted().joined(separator: ","))" }

    /// Lance une tâche à la demande et attend son résultat (la file du démon la passe avant les tâches de fond).
    @discardableResult
    func analyze(_ type: String, ids: [String], provider: String? = nil, params: [String: JSONValue] = [:]) async -> JSONValue? {
        let key = Self.taskKey(type, ids)
        busyTasks.insert(key)
        defer { busyTasks.remove(key) }
        var p = params
        p["type"] = .string(type)
        p["ids"] = .array(ids.map { .string($0) })
        p["wait"] = true
        p["trigger"] = "manuel"
        if let provider { p["provider"] = .string(provider) }
        guard let r = await act("analyze.run", p) else { return nil }
        if r["ok"]?.boolValue == false {
            errorMessage = "\(TaskLabels.label(type)) : échec. \(r["failure"]?.stringValue ?? "")"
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

    /// Renommer = renommer dans Claude Code (un seul nom partout). Une session ouverte garde son nom tant qu'elle
    /// tourne : la commande `/rename` est copiée, et l'app ouvre son onglet pour qu'on l'y colle.
    func rename(_ s: SessionSummary, to name: String) {
        let n = name.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, n != s.title else { return }
        if s.pid != nil {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("/rename \(n)", forType: .string)
            undo = UndoBanner(text: L(format: "« /rename %@ » copié : colle-le dans l'onglet de la session (⌘V puis Entrée)", n), sessions: [])
            Task { await act("sessions.open", ["id": .string(s.id)]) }
            return
        }
        Task { await act("text.edit", ["id": .string(s.id), "field": "titre", "value": .string(n)]) }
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

    /// Rapport sur la sélection : le résultat s'ouvre dans une feuille.
    func report(_ list: [SessionSummary]) {
        Task {
            guard let r = await analyze("rapport", ids: list.map(\.id)), r["ok"]?.boolValue == true, let id = r["result"]?.intValue,
                  let db = openDB() else { return }
            shownAnalysis = try? await db.read { db in try Queries.analyses(db, kind: "rapport", limit: 20).first { $0.id == id } }
        }
    }
}

enum TaskLabels {
    static func label(_ type: String) -> String {
        switch type {
        case "titre": return L("Titre")
        case "journal": return L("Journal")
        case "retrospective": return L("Rétrospective")
        case "rapport": return L("Rapport")
        case "nettoyage": return L("Nettoyage")
        case "doublons": return L("Doublons")
        case "export": return L("Export")
        case "question": return L("Question")
        case "recherche": return L("Recherche par le modèle")
        default: return type
        }
    }

    static func cost(_ usd: Double?) -> String? {
        guard let usd else { return nil }
        return usd < 0.01 ? "< " + Format.dollars(0.01, digits: 2) : Format.dollars(usd, digits: 2)
    }
}
