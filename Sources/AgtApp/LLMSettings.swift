import AgtCore
import GRDB
import SwiftUI

/// Settings › LLM engine (§7, UX document E16): keys, fallback chain per type, limits, N/X triggers,
/// background tasks. Keys go to the keychain through the daemon; nothing is written to the database.
@MainActor
final class LLMSettingsModel: ObservableObject {
    struct RouteRow: Identifiable {
        var id: String { type }
        var type: String
        var label: String
        var chain: String
        var maxTokens: String
        var maxCost: String
        var custom: Bool
        var params: [String: JSONValue]
    }
    @Published var routes: [RouteRow] = []
    /// Provider try order and disabled providers (`llm.providers.set`), for all tasks.
    @Published var order: [String] = AppModel.providerLabels.map(\.id)
    @Published var off: Set<String> = []
    /// False until the daemon has answered: the Routing section says so instead of staying empty.
    @Published var routesLoaded = false
    @Published var keys: [String: String] = [:]
    @Published var baseURL = ""
    @Published var everyMessages = 20
    @Published var idleMinutes = 15
    @Published var background = false
    @Published var message: SettingsMessage?
    private var loaded = false

    static let taskOrder = ["title", "journal", "search", "retrospective", "report", "cleanup", "duplicates", "export"]

    func load(_ model: AppModel) {
        Task {
            model.refreshLLMStatus()
            guard model.daemonConnected, let r = try? await model.client.call("routing.get"),
                  let st = try? await model.client.call("llm.status") else { return }
            if let o = st["order"]?.stringArray, !o.isEmpty { order = o }
            off = Set(st["off"]?.stringArray ?? [])
            routesLoaded = true
            routes = Self.taskOrder.compactMap { t in
                guard let o = r[t] else { return nil }
                return RouteRow(type: t, label: o["label"]?.stringValue ?? t, chain: Self.format(o["chain"]),
                                maxTokens: o["maxTokens"]?.intValue.map { "\($0)" } ?? "", maxCost: o["maxCostUSD"]?.doubleValue.map { "\($0)" } ?? "",
                                custom: o["custom"]?.boolValue == true, params: o["params"]?.objectValue ?? [:])
            }
            let journal = r["journal"]?["params"]
            everyMessages = Int(journal?["every_messages"]?.intValue ?? 20)
            idleMinutes = Int(journal?["idle_minutes"]?.intValue ?? 15)
            background = st["background"]?.boolValue ?? false
            baseURL = st["openai_base_url"]?.stringValue ?? ""
            loaded = true
        }
    }

    /// "openrouter:deepseek/x, claude-p:haiku@claude-2"; the model may contain ":" (OpenRouter suffix).
    static func format(_ chain: JSONValue?) -> String {
        (chain?.arrayValue ?? []).map { l in
            "\(l["provider"]?.stringValue ?? "?"):\(l["model"]?.stringValue ?? "?")" + (l["profile"]?.stringValue.map { "@\($0)" } ?? "")
        }.joined(separator: ", ")
    }

    static func parse(_ text: String) -> JSONValue? {
        var out: [JSONValue] = []
        for part in text.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !part.isEmpty {
            guard let colon = part.firstIndex(of: ":") else { return nil }
            let provider = String(part[..<colon])
            var model = String(part[part.index(after: colon)...])
            var link: [String: JSONValue] = ["provider": .string(provider)]
            if let at = model.lastIndex(of: "@") {
                link["profile"] = .string(String(model[model.index(after: at)...]))
                model = String(model[..<at])
            }
            guard !model.isEmpty else { return nil }
            link["model"] = .string(model)
            out.append(.object(link))
        }
        return out.isEmpty ? nil : .array(out)
    }

    func save(_ model: AppModel, _ row: RouteRow) {
        guard let chain = Self.parse(row.chain) else {
            message = .failure(L(format: "Unreadable chain for %@: “provider:model@profile”, separated by commas.", row.label))
            return
        }
        var p: [String: JSONValue] = ["type": .string(row.type), "chain": chain]
        p["max_tokens"] = Int64(row.maxTokens).map { .int($0) } ?? .null
        p["max_cost_usd"] = Double(row.maxCost.replacingOccurrences(of: ",", with: ".")).map { .double($0) } ?? .null
        Task {
            if await model.act("routing.set", p, onRefused: { self.message = .failure($0) }) != nil {
                message = .ok(L(format: "%@: setting saved.", row.label))
                load(model)
            }
        }
    }

    func reset(_ model: AppModel, _ type: String) {
        Task { await model.act("routing.set", ["type": .string(type), "reset": true], onRefused: { self.message = .failure($0) }); load(model) }
    }

    func saveTriggers(_ model: AppModel) {
        guard loaded else { return }
        Task {
            await model.act("routing.set", ["type": "journal", "params": ["every_messages": .int(Int64(everyMessages)), "idle_minutes": .int(Int64(idleMinutes))]],
                            onRefused: { self.message = .failure($0) })
        }
    }

    func setBackground(_ model: AppModel, _ on: Bool) {
        guard loaded else { return }
        Task { await model.act("llm.background.set", ["enabled": .bool(on)], onRefused: { self.message = .failure($0) }) }
    }

    /// Moves a provider up or down in the try order.
    func move(_ model: AppModel, _ id: String, by delta: Int) {
        guard let i = order.firstIndex(of: id), order.indices.contains(i + delta) else { return }
        var o = order
        o.swapAt(i, i + delta)
        saveProviders(model, order: o, off: off)
    }

    func setUsed(_ model: AppModel, _ id: String, _ used: Bool) {
        var o = off
        if used { o.remove(id) } else { o.insert(id) }
        saveProviders(model, order: order, off: o)
    }

    func saveProviders(_ model: AppModel, order o: [String], off f: Set<String>) {
        order = o; off = f
        Task {
            _ = await model.act("llm.providers.set", ["order": .array(o.map { .string($0) }), "off": .array(f.sorted().map { .string($0) })],
                                onRefused: { self.message = .failure($0) })
            load(model)  // routing recomputed, or back to the real state after a refusal
        }
    }

    func saveKey(_ model: AppModel, _ provider: String) {
        let k = keys[provider] ?? ""
        Task {
            if let r = await model.act("llm.key.set", ["provider": .string(provider), "key": .string(k)], onRefused: { self.message = .failure($0) }) {
                keys[provider] = ""
                message = .ok(r["configured"]?.boolValue == true ? L("Key stored in the keychain.") : L("Key removed from the keychain."))
                model.refreshLLMStatus()
            }
        }
    }

    func saveConfig(_ model: AppModel) {
        Task {
            if await model.act("llm.config.set", ["openai_base_url": .string(baseURL)], onRefused: { self.message = .failure($0) }) != nil {
                message = .ok(baseURL.isEmpty ? L("OpenAI-compatible provider URL removed.") : L("OpenAI-compatible provider URL saved."))
            }
            model.refreshLLMStatus()
        }
    }
}

struct LLMSettings: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var s = LLMSettingsModel()

    var body: some View {
        Form {
            Section {
                ForEach(Array(s.order.enumerated()), id: \.element) { i, id in
                    let p = (id: id, label: AppModel.providerLabels.first { $0.id == id }?.label ?? id)
                    let ok = model.llmStatus?[p.id]?.boolValue == true
                    let used = !s.off.contains(p.id)
                    HStack {
                        Text("\(i + 1)").font(Typo.mono).foregroundStyle(.secondary).frame(width: 14)
                            .accessibilityLabel("rank \(i + 1)")
                        Image(systemName: ok ? "checkmark.circle.fill" : "circle").foregroundStyle(ok && used ? .green : .secondary)
                            .accessibilityLabel(ok ? "set up" : "not set up")
                        Text(p.label).foregroundStyle(used ? .primary : .secondary)
                        if !used { Text("off").font(Typo.secondary).foregroundStyle(.secondary) }
                        Spacer()
                        if p.id == "claude-p" {
                            Text(claudeDetail).font(Typo.secondary).foregroundStyle(.secondary)
                        } else {
                            SecureField(L(format: "%@ API key", p.label), text: Binding(get: { s.keys[p.id] ?? "" }, set: { s.keys[p.id] = $0 }),
                                        prompt: Text(ok ? "key in the keychain" : "API key"))
                                .textFieldStyle(.roundedBorder).labelsHidden().frame(width: 200)
                                .onSubmit { s.saveKey(model, p.id) }
                            Button(ok && (s.keys[p.id] ?? "").isEmpty ? "Remove key" : "Save") { s.saveKey(model, p.id) }
                                .disabled(!ok && (s.keys[p.id] ?? "").isEmpty)
                        }
                        Toggle("Use \(p.label)", isOn: Binding(get: { used }, set: { s.setUsed(model, p.id, $0) }))
                            .labelsHidden().toggleStyle(.switch).controlSize(.small)
                            .help(used ? "Turn off this provider: it will no longer be called, its key stays in the keychain" : "Turn this provider back on")
                        Button { s.move(model, p.id, by: -1) } label: { Image(systemName: "chevron.up") }
                            .buttonStyle(.borderless).disabled(i == 0).help("Try earlier").accessibilityLabel("Move \(p.label) up")
                        Button { s.move(model, p.id, by: 1) } label: { Image(systemName: "chevron.down") }
                            .buttonStyle(.borderless).disabled(i == s.order.count - 1).help("Try later").accessibilityLabel("Move \(p.label) down")
                    }
                }
                LabeledContent("OpenAI-compatible provider URL") {
                    TextField("OpenAI-compatible provider URL", text: $s.baseURL, prompt: Text(verbatim: "https://…/v1"))
                        .textFieldStyle(.roundedBorder).labelsHidden().frame(maxWidth: 320)
                        .onSubmit { s.saveConfig(model) }
                }
            } header: {
                Text("Providers, in order of preference")
            } footer: {
                SettingsNote {
                    Text("Each task tries the providers in this order and moves to the next one on failure. The model depends on the task: light for titles and journals, strong for analyses. A provider that is off is never called. claude -p uses the chosen profile's subscription, with no API key.")
                }
            }
            Section {
                if !s.routesLoaded {
                    Text(model.daemonConnected ? "Reading routing…" : "The daemon is not responding: routing unreadable for now.")
                        .foregroundStyle(.secondary)
                }
                ForEach($s.routes) { $r in RouteEditor(row: $r, save: { s.save(model, r) }, reset: { s.reset(model, r.type) }) }
            } header: {
                Text("Routing by task type")
            } footer: {
                SettingsNote {
                    Text("Chain: “provider:model@profile”, separated by commas (openrouter, claude-p, anthropic, openai). A chain written by hand keeps its order; “Default” returns it to the order above. Beyond a cap, the task moves to the next link; the cost cap only applies to the Anthropic API.")
                }
            }
            Section {
                // Written on user action only: reading the daemon's values does not send them back to it.
                Stepper("After \(s.everyMessages) new messages",
                        value: Binding(get: { s.everyMessages }, set: { s.everyMessages = $0; s.saveTriggers(model) }), in: 5...200, step: 5)
                Stepper("After \(s.idleMinutes) min idle",
                        value: Binding(get: { s.idleMinutes }, set: { s.idleMinutes = $0; s.saveTriggers(model) }), in: 5...240, step: 5)
                Toggle("Keep journals up to date in the background",
                       isOn: Binding(get: { s.background }, set: { s.background = $0; s.setBackground(model, $0) }))
            } header: {
                Text("Journal")
            } footer: {
                SettingsNote {
                    Text("Off, a journal is only generated on request, from the overview. On, only sessions that move after it is turned on are included.")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { s.load(model) }
        // Settings open while the daemon restarts: reread when it comes back.
        .onChange(of: model.daemonConnected) { _, on in if on { s.load(model) } }
        .settingsToast($s.message)
    }

    var claudeDetail: String {
        let profiles = model.llmStatus?["profiles"]?.stringArray ?? []
        return profiles.isEmpty ? L("binary or profile not found") : L(format: "profiles: %@", profiles.joined(separator: ", "))
    }
}

/// A routing task: its name, its chain, then its two caps with their written name. They only had a greyed-out
/// hint in the field, which disappeared as soon as a value was entered. Return saves.
private struct RouteEditor: View {
    @Binding var row: LLMSettingsModel.RouteRow
    let save: () -> Void
    let reset: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(row.label).font(Typo.body.weight(.semibold))
                if row.custom { Chip(text: L("modified"), tone: .accent) }
                Spacer()
                if row.custom { Button("Default", action: reset) }
                Button("Save", action: save)
            }
            TextField("Chain", text: $row.chain, prompt: Text("provider:model@profile, …"))
                .font(Typo.mono).textFieldStyle(.roundedBorder).labelsHidden()
                .onSubmit(save)
            HStack(spacing: 20) {
                cap("Token cap", text: $row.maxTokens, unit: L("tokens"))
                cap("Cost cap", text: $row.maxCost, unit: "$")
                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, 4)
    }

    private func cap(_ title: LocalizedStringKey, text: Binding<String>, unit: String) -> some View {
        HStack(spacing: 6) {
            Text(title).foregroundStyle(.secondary)
            TextField(title, text: text, prompt: Text("none"))
                .textFieldStyle(.roundedBorder).labelsHidden().frame(width: 96).multilineTextAlignment(.trailing)
                .onSubmit(save)
            Text(unit).foregroundStyle(.secondary)
        }
        .font(Typo.secondary)
    }
}

/// Settings › Projects: providers allowed per project (a client project can exclude third-party providers).
/// One project per row, named after its folder: most accept everything, only restricted projects expand
/// their providers. A filter, since the list tracks every project that has sessions.
struct ProjectsSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var projects: [(cwd: String, allowed: [String]?)] = []
    @State private var filter = ""
    @State private var message: SettingsMessage?

    private var shown: [(cwd: String, allowed: [String]?)] {
        let q = filter.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return projects }
        return projects.filter { $0.cwd.localizedStandardContains(q) }
    }

    var body: some View {
        Form {
            Section {
                if projects.count > 8 {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                        TextField("Filter projects", text: $filter, prompt: Text("Filter by name or path"))
                            .textFieldStyle(.roundedBorder).labelsHidden()
                    }
                }
                if projects.isEmpty { Text("No known project yet.").foregroundStyle(.secondary) }
                else if shown.isEmpty { Text("No project matches.").foregroundStyle(.secondary) }
                ForEach(shown, id: \.cwd) { p in row(p) }
            } header: {
                let restricted = projects.filter { $0.allowed != nil }.count
                Text(restricted == 0 ? L(format: "%lld projects", projects.count)
                                     : L(format: "%lld projects, %lld restricted", projects.count, restricted))
            } footer: {
                SettingsNote {
                    Text("By default, every project accepts all providers. A restriction applies to the journals, titles and analyses of its sessions: a forbidden link is skipped.")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: load)
        .onChange(of: model.lastDataAt) { _, _ in load() }
        .settingsToast($message)
    }

    @ViewBuilder private func row(_ p: (cwd: String, allowed: [String]?)) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent {
                Picker("Providers", selection: Binding(get: { p.allowed == nil }, set: { all in
                    set(p.cwd, all ? nil : AppModel.providerLabels.map(\.id))
                })) {
                    Text("All").tag(true)
                    Text("Restricted").tag(false)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
            } label: {
                Text((p.cwd as NSString).lastPathComponent)
                Text(Format.path(p.cwd))
            }
            if let allowed = p.allowed {
                HStack(spacing: 14) {
                    Text("Allowed:").font(Typo.secondary).foregroundStyle(.secondary)
                    ForEach(AppModel.providerLabels, id: \.id) { prov in
                        Toggle(prov.label, isOn: Binding(get: { allowed.contains(prov.id) }, set: { on in
                            set(p.cwd, on ? allowed + [prov.id] : allowed.filter { $0 != prov.id })
                        }))
                        .toggleStyle(.checkbox)
                    }
                }
                .font(Typo.secondary)
            }
        }
    }

    func load() {
        guard let db = model.openDB() else { return }
        Task {
            let rows: [Row]? = try? await db.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT p.cwd, pp.allowed_providers FROM projects p LEFT JOIN project_policies pp ON pp.project_id=p.id
                    WHERE EXISTS (SELECT 1 FROM sessions s WHERE s.project_id=p.id AND s.deleted_at IS NULL) ORDER BY p.cwd
                    """)
            }
            projects = (rows ?? []).map { r -> (cwd: String, allowed: [String]?) in
                let raw: String? = r["allowed_providers"]
                let cwd: String = r["cwd"]
                return (cwd, raw.flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) })
            }
        }
    }

    func set(_ cwd: String, _ providers: [String]?) {
        Task {
            await model.act("project.policy.set", ["project": .string(cwd), "providers": providers.map { .array($0.map { .string($0) }) } ?? .null],
                            onRefused: { message = .failure($0) })
            load()
        }
    }
}
