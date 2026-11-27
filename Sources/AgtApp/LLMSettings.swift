import AgtCore
import GRDB
import SwiftUI

/// Réglages › Moteur LLM (§7, document UX E16) : clés, chaîne de repli par type, limites, déclencheurs N/X,
/// tâches de fond. Les clés vont au trousseau par le démon ; rien n'est écrit dans la base.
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
    /// Ordre d'essai des fournisseurs et fournisseurs coupés (`llm.providers.set`), pour toutes les tâches.
    @Published var order: [String] = AppModel.providerLabels.map(\.id)
    @Published var off: Set<String> = []
    /// Faux tant que le démon n'a pas répondu : la section Routage le dit au lieu de rester vide.
    @Published var routesLoaded = false
    @Published var keys: [String: String] = [:]
    @Published var baseURL = ""
    @Published var everyMessages = 20
    @Published var idleMinutes = 15
    @Published var background = false
    @Published var message: SettingsMessage?
    private var loaded = false

    static let taskOrder = ["titre", "journal", "recherche", "retrospective", "rapport", "nettoyage", "doublons", "export"]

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

    /// « openrouter:deepseek/x, claude-p:haiku@claude-2 » ; le modèle peut contenir « : » (suffixe OpenRouter).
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
            message = .failure(L(format: "Chaîne illisible pour %@ : « fournisseur:modèle@profil », séparés par des virgules.", row.label))
            return
        }
        var p: [String: JSONValue] = ["type": .string(row.type), "chain": chain]
        p["max_tokens"] = Int64(row.maxTokens).map { .int($0) } ?? .null
        p["max_cost_usd"] = Double(row.maxCost.replacingOccurrences(of: ",", with: ".")).map { .double($0) } ?? .null
        Task {
            if await model.act("routing.set", p, onRefused: { self.message = .failure($0) }) != nil {
                message = .ok(L(format: "%@ : réglage enregistré.", row.label))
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

    /// Monte ou descend un fournisseur dans l'ordre d'essai.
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
            load(model)  // routage recalculé, ou retour à l'état réel après un refus
        }
    }

    func saveKey(_ model: AppModel, _ provider: String) {
        let k = keys[provider] ?? ""
        Task {
            if let r = await model.act("llm.key.set", ["provider": .string(provider), "key": .string(k)], onRefused: { self.message = .failure($0) }) {
                keys[provider] = ""
                message = .ok(r["configured"]?.boolValue == true ? L("Clé rangée dans le trousseau.") : L("Clé retirée du trousseau."))
                model.refreshLLMStatus()
            }
        }
    }

    func saveConfig(_ model: AppModel) {
        Task {
            if await model.act("llm.config.set", ["openai_base_url": .string(baseURL)], onRefused: { self.message = .failure($0) }) != nil {
                message = .ok(baseURL.isEmpty ? L("URL du fournisseur compatible OpenAI retirée.") : L("URL du fournisseur compatible OpenAI enregistrée."))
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
                            .accessibilityLabel("rang \(i + 1)")
                        Image(systemName: ok ? "checkmark.circle.fill" : "circle").foregroundStyle(ok && used ? .green : .secondary)
                            .accessibilityLabel(ok ? "réglé" : "non réglé")
                        Text(p.label).foregroundStyle(used ? .primary : .secondary)
                        if !used { Text("coupé").font(Typo.secondary).foregroundStyle(.secondary) }
                        Spacer()
                        if p.id == "claude-p" {
                            Text(claudeDetail).font(Typo.secondary).foregroundStyle(.secondary)
                        } else {
                            SecureField(L(format: "Clé d'API de %@", p.label), text: Binding(get: { s.keys[p.id] ?? "" }, set: { s.keys[p.id] = $0 }),
                                        prompt: Text(ok ? "clé dans le trousseau" : "clé d'API"))
                                .textFieldStyle(.roundedBorder).labelsHidden().frame(width: 200)
                                .onSubmit { s.saveKey(model, p.id) }
                            Button(ok && (s.keys[p.id] ?? "").isEmpty ? "Retirer la clé" : "Enregistrer") { s.saveKey(model, p.id) }
                                .disabled(!ok && (s.keys[p.id] ?? "").isEmpty)
                        }
                        Toggle("Utiliser \(p.label)", isOn: Binding(get: { used }, set: { s.setUsed(model, p.id, $0) }))
                            .labelsHidden().toggleStyle(.switch).controlSize(.small)
                            .help(used ? "Couper ce fournisseur : il ne sera plus appelé, sa clé reste au trousseau" : "Rallumer ce fournisseur")
                        Button { s.move(model, p.id, by: -1) } label: { Image(systemName: "chevron.up") }
                            .buttonStyle(.borderless).disabled(i == 0).help("Essayer avant").accessibilityLabel("Monter \(p.label)")
                        Button { s.move(model, p.id, by: 1) } label: { Image(systemName: "chevron.down") }
                            .buttonStyle(.borderless).disabled(i == s.order.count - 1).help("Essayer après").accessibilityLabel("Descendre \(p.label)")
                    }
                }
                LabeledContent("URL du fournisseur compatible OpenAI") {
                    TextField("URL du fournisseur compatible OpenAI", text: $s.baseURL, prompt: Text(verbatim: "https://…/v1"))
                        .textFieldStyle(.roundedBorder).labelsHidden().frame(maxWidth: 320)
                        .onSubmit { s.saveConfig(model) }
                }
            } header: {
                Text("Fournisseurs, par ordre de préférence")
            } footer: {
                SettingsNote {
                    Text("Chaque tâche essaie les fournisseurs dans cet ordre et passe au suivant en cas d'échec. Le modèle dépend de la tâche : léger pour les titres et journaux, solide pour les analyses. Un fournisseur coupé n'est jamais appelé. claude -p consomme l'abonnement du profil choisi, sans clé d'API.")
                }
            }
            Section {
                if !s.routesLoaded {
                    Text(model.daemonConnected ? "Lecture du routage…" : "Le démon ne répond pas : routage illisible pour l'instant.")
                        .foregroundStyle(.secondary)
                }
                ForEach($s.routes) { $r in RouteEditor(row: $r, save: { s.save(model, r) }, reset: { s.reset(model, r.type) }) }
            } header: {
                Text("Routage par type de tâche")
            } footer: {
                SettingsNote {
                    Text("Chaîne : « fournisseur:modèle@profil », séparés par des virgules (openrouter, claude-p, anthropic, openai). Une chaîne écrite à la main garde son ordre ; « Par défaut » la rend à l'ordre ci-dessus. Au-delà d'un plafond, la tâche passe au maillon suivant ; le plafond de coût ne vaut que pour l'API Anthropic.")
                }
            }
            Section {
                // Écrits au geste seulement : la lecture des valeurs du démon ne les lui renvoie pas.
                Stepper("Après \(s.everyMessages) nouveaux messages",
                        value: Binding(get: { s.everyMessages }, set: { s.everyMessages = $0; s.saveTriggers(model) }), in: 5...200, step: 5)
                Stepper("Après \(s.idleMinutes) min d'inactivité",
                        value: Binding(get: { s.idleMinutes }, set: { s.idleMinutes = $0; s.saveTriggers(model) }), in: 5...240, step: 5)
                Toggle("Tenir les journaux à jour en tâche de fond",
                       isOn: Binding(get: { s.background }, set: { s.background = $0; s.setBackground(model, $0) }))
            } header: {
                Text("Journal")
            } footer: {
                SettingsNote {
                    Text("Désactivé, un journal se génère seulement à la demande, depuis la fiche. Activé, seules les sessions qui bougent après l'activation sont prises.")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { s.load(model) }
        // Réglages ouverts pendant que le démon redémarre : on relit quand il revient.
        .onChange(of: model.daemonConnected) { _, on in if on { s.load(model) } }
        .settingsToast($s.message)
    }

    var claudeDetail: String {
        let profiles = model.llmStatus?["profiles"]?.stringArray ?? []
        return profiles.isEmpty ? L("binaire ou profil introuvable") : L(format: "profils : %@", profiles.joined(separator: ", "))
    }
}

/// Une tâche du routage : son nom, sa chaîne, puis ses deux plafonds avec leur nom écrit. Ils n'avaient qu'une
/// indication grisée dans le champ, qui disparaissait dès qu'une valeur était saisie. Retour enregistre.
private struct RouteEditor: View {
    @Binding var row: LLMSettingsModel.RouteRow
    let save: () -> Void
    let reset: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(row.label).font(Typo.body.weight(.semibold))
                if row.custom { Chip(text: L("modifié"), tone: .accent) }
                Spacer()
                if row.custom { Button("Par défaut", action: reset) }
                Button("Enregistrer", action: save)
            }
            TextField("Chaîne", text: $row.chain, prompt: Text(verbatim: "fournisseur:modèle@profil, …"))
                .font(Typo.mono).textFieldStyle(.roundedBorder).labelsHidden()
                .onSubmit(save)
            HStack(spacing: 20) {
                cap("Plafond de tokens", text: $row.maxTokens, unit: L("tokens"))
                cap("Plafond de coût", text: $row.maxCost, unit: "$")
                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, 4)
    }

    private func cap(_ title: LocalizedStringKey, text: Binding<String>, unit: String) -> some View {
        HStack(spacing: 6) {
            Text(title).foregroundStyle(.secondary)
            TextField(title, text: text, prompt: Text("aucun"))
                .textFieldStyle(.roundedBorder).labelsHidden().frame(width: 96).multilineTextAlignment(.trailing)
                .onSubmit(save)
            Text(unit).foregroundStyle(.secondary)
        }
        .font(Typo.secondary)
    }
}

/// Réglages › Projets : fournisseurs autorisés par projet (un projet client peut exclure les fournisseurs tiers).
/// Un projet par ligne, nommé par son dossier : la plupart acceptent tout, seuls les projets restreints déplient
/// leurs fournisseurs. Un filtre, car la liste suit tous les projets qui ont des sessions.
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
                        TextField("Filtrer les projets", text: $filter, prompt: Text("Filtrer par nom ou chemin"))
                            .textFieldStyle(.roundedBorder).labelsHidden()
                    }
                }
                if projects.isEmpty { Text("Aucun projet connu pour l'instant.").foregroundStyle(.secondary) }
                else if shown.isEmpty { Text("Aucun projet ne correspond.").foregroundStyle(.secondary) }
                ForEach(shown, id: \.cwd) { p in row(p) }
            } header: {
                let restricted = projects.filter { $0.allowed != nil }.count
                Text(restricted == 0 ? L(format: "%lld projets", projects.count)
                                     : L(format: "%lld projets, dont %lld restreints", projects.count, restricted))
            } footer: {
                SettingsNote {
                    Text("Par défaut, chaque projet accepte tous les fournisseurs. Une restriction s'applique aux journaux, titres et analyses de ses sessions : un maillon interdit est sauté.")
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
                Picker("Fournisseurs", selection: Binding(get: { p.allowed == nil }, set: { all in
                    set(p.cwd, all ? nil : AppModel.providerLabels.map(\.id))
                })) {
                    Text("Tous").tag(true)
                    Text("Restreints").tag(false)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
            } label: {
                Text((p.cwd as NSString).lastPathComponent)
                Text(Format.path(p.cwd))
            }
            if let allowed = p.allowed {
                HStack(spacing: 14) {
                    Text("Autorisés :").font(Typo.secondary).foregroundStyle(.secondary)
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
