import AgtCore
import AppKit
import SwiftUI

/// Destinations (spec §10, P6): per-session state, send sheet, Settings › Integrations. Only Notion is offered
/// for now: Obsidian stays in the daemon, removed from the app (decision of 11/28).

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
            states = (r.arrayValue ?? []).map(DestState.init).filter { DestinationsSettings.offered.contains($0.destination) }
        }
    }
}

extension AppModel {
    func openURL(_ s: String?) {
        guard let s, let u = URL(string: s) else { return }
        NSWorkspace.shared.open(u)
    }
}

/// "Envois" section of the sheet: "Envoyé le 21/11 · Ouvrir · Renvoyer (contenu modifié)".
struct DestinationsSection: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @ObservedObject var loader: DestLoader
    let sessionID: String

    var body: some View {
        let shown = loader.states.filter { $0.enabled || $0.sentAt != nil }
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(text: "Sent")
            if shown.isEmpty {
                Text("Notion is off: Settings › Integrations.")
                    .font(Typo.secondary).foregroundStyle(theme.muted)
            }
            ForEach(shown) { st in
                HStack(spacing: 8) {
                    Text(st.label).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text)
                    Text(L(st.content)).font(Typo.secondary).foregroundStyle(theme.muted)
                    if let sent = st.sentAt {
                        Text("Sent on \(Format.date(sent))").font(Typo.secondary).foregroundStyle(theme.muted)
                        if st.url != nil { Button("Open") { model.openURL(st.url) }.buttonStyle(.link).font(Typo.secondary) }
                        if st.changed && st.usable {
                            Button("Resend (content changed)") { model.exportTarget = ExportTarget(sessionID: sessionID, destination: st.destination, label: st.label, resend: true) }
                                .buttonStyle(.link).font(Typo.secondary)
                        }
                    } else if !st.missing.isEmpty {
                        Text("to set up: \(st.missing.joined(separator: ", "))").font(Typo.secondary).foregroundStyle(theme.muted)
                    } else if st.ready {
                        Button("Send…") { model.exportTarget = ExportTarget(sessionID: sessionID, destination: st.destination, label: st.label, resend: false) }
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

/// "Envoyer vers…" menu of the action bar.
struct SendToMenu: View {
    @EnvironmentObject var model: AppModel
    let states: [DestState]
    let sessionID: String

    var body: some View {
        let usable = states.filter(\.usable)
        if !usable.isEmpty {
            Menu("Send to…") {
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
        if st.sentAt != nil { return st.changed ? L(format: "%@: send again (content changed)", st.label) : L(format: "%@: already sent, unchanged", st.label) }
        if !st.ready { return L(format: "%@: %@", st.label, st.reason ?? L("nothing to send")) }
        return "\(st.label) (\(L(st.content)))"
    }
}

/// Send sheet: drafted content, editable, then sent.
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
            Text(target.resend ? L(format: "Send again to %@", target.label) : L(format: "Send to %@", target.label)).font(Typo.sessionTitle)
            if drafting {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Drafting…").font(Typo.secondary).foregroundStyle(theme.muted) }
                    .frame(maxWidth: .infinity, minHeight: 200)
            } else {
                TextField("Title", text: $title).textFieldStyle(.roundedBorder)
                if target.destination == "obsidian" {
                    TextField("Tags (comma-separated)", text: $tags).textFieldStyle(.roundedBorder)
                }
                TextEditor(text: $bodyText).font(Typo.mono).frame(minHeight: 260)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(theme.muted.opacity(0.3)))
                if target.destination == "notion" {
                    Text("Replaces the Retrospective column and the body of this session's Notion row.").font(Typo.secondary).foregroundStyle(theme.muted)
                }
            }
            if let error { Text(error).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(sending ? "Sending…" : (target.resend ? "Resend" : "Send")) { send() }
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

// MARK: Settings › Integrations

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

/// Settings › Integrations: Notion, connection, sending retrospectives and session mirror, then the webhook and ntfy.
struct DestinationsSettings: View {
    /// Destinations offered in the app. Obsidian is removed for now.
    static let offered: Set<String> = ["notion"]
    @EnvironmentObject var model: AppModel
    @StateObject private var m = DestSettingsModel()
    var kinds: Set<String> = offered

    static let fields: [String: [(String, String, String)]] = [
        "obsidian": [("vault", L("Vault"), L("vault folder (e.g. ~/Obsidian)")), ("folder", L("Subfolder"), "Claude Code")],
        "notion": [("database_id", L("Database"), L("sessions database ID")),
                   ("title_property", L("Session column"), "Session ID"), ("property", L("Retrospective column"), "Retrospective")],
    ]

    var body: some View {
        Form {
            Text("Notion gets one page per session: a retrospective on demand and, if you turn it on, a mirror kept up to date after each log. The token goes in the keychain, never in the database or a file.")
                .font(Typo.secondary).foregroundStyle(.secondary)
            ForEach(Array(m.items.filter { kinds.contains($0["destination"]?.stringValue ?? "") }.enumerated()), id: \.offset) { _, d in
                let dest = d["destination"]?.stringValue ?? ""
                Section("\(d["label"]?.stringValue ?? dest): \(L(d["content"]?.stringValue ?? ""))") {
                    Toggle("Enable", isOn: Binding(get: { d["enabled"]?.boolValue ?? false }, set: { on in
                        Task { await model.act("dest.set", ["destination": .string(dest), "enabled": .bool(on)]); m.load(model) }
                    }))
                    // Notion mirror: title, summary, log and open items after each log, and iTerm layout.
                    if dest == "notion" {
                        Toggle("Copy Title, Summary, Journal and Open items after each journal", isOn: Binding(
                            get: { d["journal_sync"]?.boolValue ?? false }, set: { on in
                                Task { await model.act("dest.set", ["destination": .string(dest), "journal_sync": .bool(on)]); m.load(model) }
                            }))
                        Toggle("Copy Window, Tab #, Pane and Claude status from iTerm", isOn: Binding(
                            get: { d["layout_sync"]?.boolValue ?? false }, set: { on in
                                Task { await model.act("dest.set", ["destination": .string(dest), "layout_sync": .bool(on)]); m.load(model) }
                            }))
                    }
                    ForEach(Self.fields[dest] ?? [], id: \.0) { f in
                        TextField(f.1, text: Binding(get: { m.values["\(dest).\(f.0)"] ?? "" }, set: { m.values["\(dest).\(f.0)"] = $0 }), prompt: Text(verbatim: f.2))
                            .onSubmit { save(dest, f.0) }
                    }
                    if let has = d["token"]?.boolValue {
                        HStack {
                            SecureField("Token", text: Binding(get: { m.tokens[dest] ?? "" }, set: { m.tokens[dest] = $0 }),
                                        prompt: Text(has ? "stored in the keychain" : "secret_… or ntn_…"))
                            Button("Store") {
                                let k = m.tokens[dest] ?? ""
                                m.tokens[dest] = ""
                                Task { await model.act("dest.key", ["destination": .string(dest), "key": .string(k)]); m.load(model) }
                            }.disabled((m.tokens[dest] ?? "").isEmpty)
                            if has {
                                Button("Remove") { Task { await model.act("dest.key", ["destination": .string(dest), "key": ""]); m.load(model) } }
                            }
                        }
                    }
                    HStack {
                        Button("Save") { for f in Self.fields[dest] ?? [] { save(dest, f.0) } }
                        Button("Test connection") { test(dest) }
                    }
                    let miss = d["missing"]?.stringArray ?? []
                    if !miss.isEmpty { Text("To set up: \(miss.joined(separator: ", "))").font(Typo.secondary).foregroundStyle(.secondary) }
                    if let r = m.results[dest] { Text(r).font(Typo.secondary).foregroundStyle(.secondary).textSelection(.enabled) }
                }
            }
            WebhookSettingsSection()
            NtfySettingsSection()
        }
        .formStyle(.grouped)
        .onAppear { m.load(model) }
    }

    func save(_ dest: String, _ key: String) {
        let v = m.values["\(dest).\(key)"] ?? ""
        Task { await model.act("dest.set", ["destination": .string(dest), key: .string(v)]); m.load(model) }
    }

    func test(_ dest: String) {
        m.results[dest] = L("testing…")
        Task {
            if let r = await model.act("dest.test", ["destination": .string(dest)], onRefused: { m.results[dest] = L(format: "Failed: %@", $0) }) {
                m.results[dest] = L(format: "Connection OK: %@", r["detail"]?.stringValue ?? "ok")
            }
        }
    }
}
