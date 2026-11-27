import AgtCore
import AppKit
import SwiftUI

/// Destinations (spec §10, P6) : état par session, feuille d'envoi, Réglages › Destinations.

struct DestState: Identifiable, Hashable {
    var id: String { destination }
    var destination: String
    var label: String
    var content: String
    var enabled: Bool
    var missing: [String]
    var ready: Bool
    var reason: String?
    var sentAt: Int64?
    var url: String?
    var changed: Bool

    init(_ v: JSONValue) {
        destination = v["destination"]?.stringValue ?? ""
        label = v["label"]?.stringValue ?? destination
        content = v["content"]?.stringValue ?? ""
        enabled = v["enabled"]?.boolValue ?? false
        missing = v["missing"]?.stringArray ?? []
        ready = v["ready"]?.boolValue ?? false
        reason = v["reason"]?.stringValue
        sentAt = v["sent_at"]?.intValue
        url = v["url"]?.stringValue
        changed = v["changed"]?.boolValue ?? false
    }

    var usable: Bool { enabled && missing.isEmpty }
}

struct ExportTarget: Identifiable, Hashable {
    var id: String { sessionID + destination }
    var sessionID: String
    var destination: String
    var label: String
    var resend: Bool
}

@MainActor
final class DestLoader: ObservableObject {
    @Published var states: [DestState] = []

    func load(_ model: AppModel, _ id: String) {
        Task {
            guard model.daemonConnected, let r = try? await model.client.call("export.status", ["id": .string(id)]) else { return }
            states = (r.arrayValue ?? []).map(DestState.init)
        }
    }
}

extension AppModel {
    func openURL(_ s: String?) {
        guard let s, let u = URL(string: s) else { return }
        NSWorkspace.shared.open(u)
    }
}

/// Section « Envois » de la fiche : « Envoyé le 21/11 · Ouvrir · Renvoyer (contenu modifié) ».
struct DestinationsSection: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @ObservedObject var loader: DestLoader
    let sessionID: String

    var body: some View {
        let shown = loader.states.filter { $0.enabled || $0.sentAt != nil }
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(text: "Envois")
            if shown.isEmpty {
                Text("Aucune destination activée. Réglages › Destinations : Obsidian, Notion.")
                    .font(Typo.secondary).foregroundStyle(theme.muted)
            }
            ForEach(shown) { st in
                HStack(spacing: 8) {
                    Text(st.label).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text)
                    Text(st.content).font(Typo.secondary).foregroundStyle(theme.muted)
                    if let sent = st.sentAt {
                        Text("Envoyé le \(Format.date(sent))").font(Typo.secondary).foregroundStyle(theme.muted)
                        if st.url != nil { Button("Ouvrir") { model.openURL(st.url) }.buttonStyle(.link).font(Typo.secondary) }
                        if st.changed && st.usable {
                            Button("Renvoyer (contenu modifié)") { model.exportTarget = ExportTarget(sessionID: sessionID, destination: st.destination, label: st.label, resend: true) }
                                .buttonStyle(.link).font(Typo.secondary)
                        }
                    } else if !st.missing.isEmpty {
                        Text("à régler : \(st.missing.joined(separator: ", "))").font(Typo.secondary).foregroundStyle(theme.muted)
                    } else if st.ready {
                        Button("Envoyer…") { model.exportTarget = ExportTarget(sessionID: sessionID, destination: st.destination, label: st.label, resend: false) }
                            .buttonStyle(.link).font(Typo.secondary)
                    } else if let r = st.reason {
                        Text(r).font(Typo.secondary).foregroundStyle(theme.muted)
                    }
                    Spacer()
                }
            }
        }
    }
}

/// Menu « Envoyer vers… » de la barre d'actions.
struct SendToMenu: View {
    @EnvironmentObject var model: AppModel
    let states: [DestState]
    let sessionID: String

    var body: some View {
        let usable = states.filter(\.usable)
        if !usable.isEmpty {
            Menu("Envoyer vers…") {
                ForEach(usable) { st in
                    Button(menuLabel(st)) {
                        model.exportTarget = ExportTarget(sessionID: sessionID, destination: st.destination, label: st.label, resend: st.sentAt != nil)
                    }
                    .disabled(!st.ready || (st.sentAt != nil && !st.changed))
                }
            }
        }
    }

    func menuLabel(_ st: DestState) -> String {
        if st.sentAt != nil { return st.changed ? "\(st.label) : renvoyer (contenu modifié)" : "\(st.label) : déjà envoyé, inchangé" }
        if !st.ready { return "\(st.label) : \(st.reason ?? "rien à envoyer")" }
        return "\(st.label) (\(st.content))"
    }
}

/// Feuille d'envoi : brouillon rédigé, modifiable, puis envoi.
struct ExportSheet: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var model: AppModel
    let target: ExportTarget
    @State private var title = ""
    @State private var bodyText = ""
    @State private var tags = ""
    @State private var drafting = true
    @State private var sending = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(target.resend ? "Renvoyer vers" : "Envoyer vers") \(target.label)").font(Typo.sessionTitle)
            if drafting {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Rédaction…").font(Typo.secondary).foregroundStyle(theme.muted) }
                    .frame(maxWidth: .infinity, minHeight: 200)
            } else {
                TextField("Titre", text: $title).textFieldStyle(.roundedBorder)
                if target.destination == "obsidian" {
                    TextField("Étiquettes (séparées par des virgules)", text: $tags).textFieldStyle(.roundedBorder)
                }
                TextEditor(text: $bodyText).font(Typo.mono).frame(minHeight: 260)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(theme.muted.opacity(0.3)))
                if target.destination == "notion" {
                    Text("Remplace la colonne Retrospective et le corps de la ligne Notion de cette session.").font(Typo.secondary).foregroundStyle(theme.muted)
                }
            }
            if let error { Text(error).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Annuler") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(sending ? "Envoi…" : (target.resend ? "Renvoyer" : "Envoyer")) { send() }
                    .themedButton(primary: true).keyboardShortcut(.defaultAction)
                    .disabled(drafting || sending || title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 640)
        .task { await draft() }
    }

    func draft() async {
        do {
            let r = try await model.client.call("export.draft", ["id": .string(target.sessionID), "destination": .string(target.destination)])
            title = r["title"]?.stringValue ?? ""
            bodyText = r["body"]?.stringValue ?? ""
            tags = (r["tags"]?.stringArray ?? []).joined(separator: ", ")
        } catch AgtClient.Failure.remote(let e) {
            error = e.message
        } catch {
            self.error = "\(error)"
        }
        drafting = false
    }

    func send() {
        sending = true
        error = nil
        let tagList = tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        Task {
            let r = await model.act("export.run", ["id": .string(target.sessionID), "destination": .string(target.destination),
                                                   "title": .string(title), "body": .string(bodyText), "tags": .array(tagList.map(JSONValue.string))],
                                    onRefused: { error = $0 })
            sending = false
            if r != nil { dismiss() }
        }
    }
}

// MARK: Réglages › Destinations

@MainActor
final class DestSettingsModel: ObservableObject {
    @Published var items: [JSONValue] = []
    @Published var values: [String: String] = [:]
    @Published var tokens: [String: String] = [:]
    @Published var results: [String: String] = [:]

    func load(_ model: AppModel) {
        Task {
            guard let r = try? await model.client.call("dest.get") else { return }
            items = r.arrayValue ?? []
            for d in items {
                let dest = d["destination"]?.stringValue ?? ""
                for (k, v) in d["fields"]?.objectValue ?? [:] where values["\(dest).\(k)"] == nil { values["\(dest).\(k)"] = v.stringValue ?? "" }
            }
        }
    }
}

struct DestinationsSettings: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var m = DestSettingsModel()

    static let fields: [String: [(String, String, String)]] = [
        "obsidian": [("vault", "Coffre", "dossier du coffre (ex. ~/Obsidian)"), ("folder", "Sous-dossier", "Claude Code")],
        "notion": [("database_id", "Base", "identifiant de la base des sessions"),
                   ("title_property", "Colonne de la session", "Session ID"), ("property", "Colonne de la rétrospective", "Retrospective")],
    ]

    var body: some View {
        Form {
            Text("Désactivées par défaut. Les jetons vont dans le trousseau, jamais dans la base ni dans un fichier.")
                .font(Typo.secondary).foregroundStyle(.secondary)
            ForEach(Array(m.items.enumerated()), id: \.offset) { _, d in
                let dest = d["destination"]?.stringValue ?? ""
                Section("\(d["label"]?.stringValue ?? dest) : \(d["content"]?.stringValue ?? "")") {
                    Toggle("Activer", isOn: Binding(get: { d["enabled"]?.boolValue ?? false }, set: { on in
                        Task { await model.act("dest.set", ["destination": .string(dest), "enabled": .bool(on)]); m.load(model) }
                    }))
                    // Miroirs du schéma de cc-notion-logger : montrés en mode avancé, ou s'ils sont déjà activés.
                    if dest == "notion", AdvancedFeatures.enabled || d["journal_sync"]?.boolValue == true || d["layout_sync"]?.boolValue == true {
                        Toggle("Recopier Title, Summary, Journal et Open items après chaque journal", isOn: Binding(
                            get: { d["journal_sync"]?.boolValue ?? false }, set: { on in
                                Task { await model.act("dest.set", ["destination": .string(dest), "journal_sync": .bool(on)]); m.load(model) }
                            }))
                        Toggle("Recopier Window, Tab #, Pane et Claude status depuis iTerm", isOn: Binding(
                            get: { d["layout_sync"]?.boolValue ?? false }, set: { on in
                                Task { await model.act("dest.set", ["destination": .string(dest), "layout_sync": .bool(on)]); m.load(model) }
                            }))
                    }
                    ForEach(Self.fields[dest] ?? [], id: \.0) { f in
                        TextField(f.1, text: Binding(get: { m.values["\(dest).\(f.0)"] ?? "" }, set: { m.values["\(dest).\(f.0)"] = $0 }), prompt: Text(f.2))
                            .onSubmit { save(dest, f.0) }
                    }
                    if let has = d["token"]?.boolValue {
                        HStack {
                            SecureField("Jeton", text: Binding(get: { m.tokens[dest] ?? "" }, set: { m.tokens[dest] = $0 }),
                                        prompt: Text(has ? "rangé dans le trousseau" : "secret_… ou ntn_…"))
                            Button("Ranger") {
                                let k = m.tokens[dest] ?? ""
                                m.tokens[dest] = ""
                                Task { await model.act("dest.key", ["destination": .string(dest), "key": .string(k)]); m.load(model) }
                            }.disabled((m.tokens[dest] ?? "").isEmpty)
                            if has {
                                Button("Retirer") { Task { await model.act("dest.key", ["destination": .string(dest), "key": ""]); m.load(model) } }
                            }
                        }
                    }
                    HStack {
                        Button("Enregistrer") { for f in Self.fields[dest] ?? [] { save(dest, f.0) } }
                        Button("Tester la connexion") { test(dest) }
                        if dest == "notion" && AdvancedFeatures.enabled {
                            Button("Reprendre de cc-notion-logger") {
                                Task {
                                    if let r = await model.act("dest.import_notion", [:], onRefused: { m.results[dest] = $0 }) {
                                        m.results[dest] = r["detail"]?.stringValue
                                        m.values = [:]
                                        m.load(model)
                                    }
                                }
                            }
                        }
                    }
                    let miss = d["missing"]?.stringArray ?? []
                    if !miss.isEmpty { Text("À régler : \(miss.joined(separator: ", "))").font(Typo.secondary).foregroundStyle(.secondary) }
                    if let r = m.results[dest] { Text(r).font(Typo.secondary).foregroundStyle(.secondary).textSelection(.enabled) }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { m.load(model) }
    }

    func save(_ dest: String, _ key: String) {
        let v = m.values["\(dest).\(key)"] ?? ""
        Task { await model.act("dest.set", ["destination": .string(dest), key: .string(v)]); m.load(model) }
    }

    func test(_ dest: String) {
        m.results[dest] = "essai…"
        Task {
            if let r = await model.act("dest.test", ["destination": .string(dest)], onRefused: { m.results[dest] = "Échec : \($0)" }) {
                m.results[dest] = "Connexion bonne : \(r["detail"]?.stringValue ?? "ok")"
            }
        }
    }
}
