import AgtCore
import Charts
import SwiftUI

/// Après la v1 : coût par projet (vue Quotas), vue des MCP et éditeur de hooks (vue Outils).

struct ProjectCostsSection: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @State private var days = 30
    @State private var rows: [ProjectCost] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Coût par projet").font(Typo.section).foregroundStyle(theme.muted)
                Spacer()
                Picker("Période", selection: $days) {
                    Text("7 jours").tag(7)
                    Text("30 jours").tag(30)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 160)
            }
            let shown = Array(rows.prefix(10))
            if shown.isEmpty {
                Text("Aucune session sur la période.").font(Typo.secondary).foregroundStyle(theme.muted)
            } else {
                Chart(shown) { r in
                    BarMark(x: .value("Coût", r.costUSD ?? 0), y: .value("Projet", r.projectName))
                        .foregroundStyle(theme.accent)
                        .annotation(position: .trailing) {
                            Text(r.costUSD.map { Format.dollars($0, digits: 0) } ?? "—").font(Typo.secondary).foregroundStyle(theme.muted)
                        }
                }
                .chartXAxis(.hidden)
                .frame(height: CGFloat(shown.count) * 26 + 10)
                Text("Coût de Claude Code par session, réparti sur la période au prorata des tokens. Total : \(Format.dollars(rows.compactMap(\.costUSD).reduce(0, +))).")
                    .font(Typo.secondary).foregroundStyle(theme.muted)
            }
        }
        .onAppear { load() }
        .onChange(of: days) { _, _ in load() }
    }

    func load() {
        Task {
            guard let r = try? await model.client.call("costs.projects", ["days": .int(Int64(days))]),
                  let list = try? r.decode([ProjectCost].self) else { return }
            rows = list
        }
    }
}

/// Alertes de quota : réglage `quota.alerts.enabled` (activé par défaut), seuils 80 et 95 %.
/// Alertes de quota (20 et 5 % restants), en bouton de la barre d'outils de la vue Quotas : une cloche barrée
/// quand elles sont coupées. Écrit au geste seulement : la lecture du réglage ne le renvoie pas au démon.
struct QuotaAlertsToggle: View {
    @EnvironmentObject var model: AppModel
    @State private var on = true

    var body: some View {
        Toggle(isOn: Binding(get: { on }, set: { new in
            on = new
            Task { await model.act("settings.set", ["key": "quota.alerts.enabled", "value": .bool(new)]) }
        })) {
            Label(on ? "Alertes de quota activées" : "Alertes de quota coupées", systemImage: on ? "bell.badge" : "bell.slash")
        }
        .toggleStyle(.button)
        .help(on ? "Alerte quand il reste 20 et 5 % d'une limite. Cliquer pour couper." : "Alertes coupées. Cliquer pour être alerté quand il reste 20 et 5 % d'une limite.")
        .onAppear {
            Task {
                let v = try? await model.client.call("settings.get", ["key": "quota.alerts.enabled"])
                on = v?.boolValue ?? true
            }
        }
    }
}

struct MCPRow: Identifiable, Hashable {
    var id: String
    var name: String
    var scope: String
    var project: String?
    var transport: String
    var target: String
    /// Où le serveur est déclaré : profils (portée utilisateur), « projet x » ou « dépôt x » (.mcp.json).
    var profiles: [String]
    var secrets: [String]
    var calls: Int
    var lastUsedAt: Int64?
    /// Copies lancées par les sessions ouvertes et leur mémoire.
    var copies: Int = 0
    var memoryBytes: Int64 = 0
}

/// Poids des sessions ouvertes (`tools.mcp` › `weight`).
struct SessionWeight: Equatable {
    var sessions: Int
    var claudeBytes: Int64
    var mcpBytes: Int64
    var mcpCopies: Int
    var idleBytes: Int64
    var idleNames: [String]
    var others: [(label: String, copies: Int, bytes: Int64)]
    /// Serveurs MCP retirés de la configuration, encore lancés par des sessions ouvertes avant.
    var undeclaredBytes: Int64 = 0
    /// Copies partagées par le pont du démon, hors des sessions.
    var sharedBytes: Int64 = 0
    var sharedCopies = 0
    static func == (a: Self, b: Self) -> Bool {
        a.sessions == b.sessions && a.claudeBytes == b.claudeBytes && a.mcpBytes == b.mcpBytes && a.undeclaredBytes == b.undeclaredBytes
            && a.sharedBytes == b.sharedBytes
    }
}

struct HookRow: Identifiable, Hashable {
    var id: String { "\(configDir)|\(event)|\(group)|\(index)" }
    var profile: String
    var configDir: String
    var event: String
    var group: Int
    var index: Int
    var matcher: String?
    var command: String?
}

struct ToolsView: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @State private var mcp: [MCPRow] = []
    @State private var weight: SessionWeight?
    @State private var undeclared: [(String, Int)] = []
    @State private var hooks: [HookRow] = []
    @State private var fingerprints: [String: String] = [:]
    @State private var events: [String] = []
    @State private var confirmRemove: HookRow?
    @State private var adding = false
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let error { Text(error).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled) }
                mcpSection
                MCPBridgeSection()
                hooksSection
                TeamReportSection()
            }
            .padding(18)
        }
        .onAppear { load() }
        // Le titre de la vue est celui de la fenêtre ; ses commandes vont dans la barre d'outils.
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { load() } label: { Label("Recharger", systemImage: "arrow.clockwise") }
                    .help("Relire les MCP et les hooks des profils (⌘R)")
                    .keyboardShortcut("r", modifiers: .command)
            }
        }
        .sheet(isPresented: $adding) { AddHookSheet(profiles: model.quotaCards, events: events, fingerprints: fingerprints) { load() } }
        .confirmationDialog("Retirer ce hook de settings.json ?", isPresented: Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } }),
                            presenting: confirmRemove) { h in
            Button("Retirer", role: .destructive) { remove(h) }
        } message: { h in
            Text("\(h.profile) · \(h.event)\(h.matcher.map { " [\($0)]" } ?? "")\n\(h.command ?? "")\n\nUne copie settings.json.agt-bak est gardée avant la première écriture.")
        }
    }

    var mcpSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Serveurs MCP").font(Typo.section).foregroundStyle(theme.muted)
            Text("Déclarés dans les profils et les .mcp.json des projets. Les valeurs d'env et d'en-têtes ne sont jamais lues : seulement leurs noms.")
                .font(Typo.secondary).foregroundStyle(theme.muted)
            if let w = weight, w.sessions > 0 { weightCard(w) }
            ForEach(mcp) { s in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(s.name).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text)
                        Chip(text: s.transport)
                        ForEach(s.profiles.prefix(4), id: \.self) { Chip(text: $0) }
                        if s.profiles.count > 4 { Text("+\(s.profiles.count - 4)").font(Typo.secondary).foregroundStyle(theme.muted).help(s.profiles.joined(separator: ", ")) }
                        Spacer()
                        if s.copies > 0 {
                            // Deux serveurs qui lancent la même commande ne se distinguent pas dans la liste des processus.
                            let twins = mcp.filter { $0.target == s.target && $0.transport == s.transport && $0.name != s.name }.map(\.name)
                            Text("\(s.copies) copie\(s.copies > 1 ? "s" : "") · \(Format.bytes(s.memoryBytes))" + (twins.isEmpty ? "" : " avec \(twins.joined(separator: ", "))"))
                                .font(Typo.secondary).monospacedDigit()
                                .foregroundStyle(s.calls <= 1 && s.memoryBytes > 500_000_000 ? theme.warn : theme.muted)
                                .help("Copies lancées par les sessions ouvertes, une par session, et leur mémoire. Les serveurs qui lancent la même commande sont comptés ensemble.")
                        }
                        Text(s.calls > 0 ? "\(s.calls) appel\(s.calls > 1 ? "s" : "") en 30 j · \(Format.ago(s.lastUsedAt))" : "inutilisé depuis 30 j")
                            .font(Typo.secondary).foregroundStyle(s.calls > 0 ? theme.muted : theme.text)
                    }
                    Text(s.target).font(Typo.monoSmall).foregroundStyle(theme.muted).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    if !s.secrets.isEmpty { Text(s.secrets.joined(separator: " · ")).font(Typo.secondary).foregroundStyle(theme.muted) }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(theme.panel))
                .accessibilityElement(children: .combine)
            }
            if !undeclared.isEmpty {
                Text("Appelés sans déclaration dans les profils (plugins, connecteurs) : " + undeclared.map { "\($0.0) (\($0.1))" }.joined(separator: ", "))
                    .font(Typo.secondary).foregroundStyle(theme.muted)
            }
        }
    }

    /// Ce que pèsent les sessions ouvertes, et la part des serveurs qui ne servent pas.
    func weightCard(_ w: SessionWeight) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Poids des sessions ouvertes").font(Typo.body.weight(.semibold)).foregroundStyle(theme.text)
            Text("\(w.sessions) session\(w.sessions > 1 ? "s" : "") : \(Format.bytes(w.claudeBytes)) pour Claude Code, \(Format.bytes(w.mcpBytes)) pour leurs serveurs MCP (\(w.mcpCopies) copies : chaque session lance les siennes).")
                .font(Typo.secondary).foregroundStyle(theme.text).fixedSize(horizontal: false, vertical: true)
            if w.idleBytes > 0 {
                Text("\(Format.bytes(w.idleBytes)) vont à des serveurs appelés au plus une fois en 30 jours : \(w.idleNames.joined(separator: ", ")). Les retirer de la configuration des profils libère cette mémoire au prochain démarrage de chaque session.")
                    .font(Typo.secondary).foregroundStyle(theme.warn).fixedSize(horizontal: false, vertical: true)
            }
            if w.sharedCopies > 0 {
                Text(w.sharedCopies == 1
                     ? L(format: "Serveurs partagés par le démon : 1 copie, %@, en plus des sessions.", Format.bytes(w.sharedBytes))
                     : L(format: "Serveurs partagés par le démon : %lld copies, %@, en plus des sessions.", w.sharedCopies, Format.bytes(w.sharedBytes)))
                    .font(Typo.secondary).foregroundStyle(theme.muted)
            }
            if w.undeclaredBytes > 0 {
                Text(L(format: "%@ vont à des serveurs MCP qui ne sont plus déclarés : des sessions ouvertes avant leur retrait les font encore tourner. La mémoire revient quand ces sessions s'endorment ou se ferment.",
                       Format.bytes(w.undeclaredBytes)))
                    .font(Typo.secondary).foregroundStyle(theme.bad).fixedSize(horizontal: false, vertical: true)
            }
            if !w.others.isEmpty {
                Text("Autres processus des sessions : " + w.others.prefix(4).map { "\($0.label) \(Format.bytes($0.bytes))\($0.copies > 1 ? " (\($0.copies))" : "")" }.joined(separator: ", "))
                    .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(theme.panel))
        .accessibilityElement(children: .combine)
    }

    var hooksSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Hooks").font(Typo.section).foregroundStyle(theme.muted)
                Spacer()
                Button("Ajouter un hook…") { adding = true }.disabled(model.quotaCards.isEmpty)
            }
            ForEach(Array(Dictionary(grouping: hooks, by: \.profile).sorted { $0.key < $1.key }), id: \.key) { profile, list in
                Text(profile).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text).padding(.top, 4)
                ForEach(list) { h in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(h.event).font(Typo.mono).foregroundStyle(theme.text).frame(width: 150, alignment: .leading)
                        Text(h.matcher ?? "—").font(Typo.monoSmall).foregroundStyle(theme.muted).frame(width: 150, alignment: .leading)
                        Text(h.command ?? "").font(Typo.monoSmall).foregroundStyle(theme.muted).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Spacer()
                        Button("Retirer…") { confirmRemove = h }.buttonStyle(.link).font(Typo.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    func load() {
        Task {
            error = nil
            if let r = try? await model.client.call("tools.mcp") {
                var grouped: [String: MCPRow] = [:]
                var order: [String] = []
                for s in r["servers"]?.arrayValue ?? [] {
                    // Un même serveur déclaré dans plusieurs profils ou dépôts tient sur une carte, avec la liste des déclarations.
                    let key = [s["name"], s["transport"], s["target"]].map { $0?.stringValue ?? "" }.joined(separator: "|")
                    if grouped[key] == nil {
                        var secrets: [String] = []
                        if let e = s["envKeys"]?.stringArray, !e.isEmpty { secrets.append("env : \(e.joined(separator: ", "))") }
                        if let h = s["headerKeys"]?.stringArray, !h.isEmpty { secrets.append("en-têtes : \(h.joined(separator: ", "))") }
                        if s["headersHelper"]?.boolValue == true { secrets.append("en-têtes par headersHelper") }
                        grouped[key] = MCPRow(id: key, name: s["name"]?.stringValue ?? "?", scope: s["scope"]?.stringValue ?? "", project: s["project"]?.stringValue,
                                              transport: s["transport"]?.stringValue ?? "", target: s["target"]?.stringValue ?? "", profiles: [],
                                              secrets: secrets, calls: Int(s["calls30d"]?.intValue ?? 0), lastUsedAt: s["lastUsedAt"]?.intValue,
                                              copies: Int(s["copies"]?.intValue ?? 0), memoryBytes: s["memoryBytes"]?.intValue ?? 0)
                        order.append(key)
                    }
                    let scope = s["scope"]?.stringValue ?? ""
                    let place = scope == "utilisateur" ? (s["profile"]?.stringValue ?? "?")
                        : "\(scope == "fichier" ? "dépôt" : "projet") \((s["project"]?.stringValue as NSString?)?.lastPathComponent ?? "?")"
                    if grouped[key]?.profiles.contains(place) == false { grouped[key]?.profiles.append(place) }
                }
                // Les plus lourds d'abord : c'est là que se gagne la place pour d'autres sessions.
                mcp = order.compactMap { grouped[$0] }.enumerated().sorted {
                    ($0.element.memoryBytes, -$0.offset) > ($1.element.memoryBytes, -$1.offset)
                }.map(\.element)
                if let w = r["weight"] {
                    weight = SessionWeight(sessions: Int(w["sessions"]?.intValue ?? 0), claudeBytes: w["claude_bytes"]?.intValue ?? 0,
                                           mcpBytes: w["mcp_bytes"]?.intValue ?? 0, mcpCopies: Int(w["mcp_copies"]?.intValue ?? 0),
                                           idleBytes: w["idle_mcp_bytes"]?.intValue ?? 0, idleNames: w["idle_mcp"]?.stringArray ?? [],
                                           others: (w["others"]?.arrayValue ?? []).map { ($0["label"]?.stringValue ?? "?", Int($0["copies"]?.intValue ?? 0), $0["bytes"]?.intValue ?? 0) },
                                           undeclaredBytes: w["undeclared_mcp_bytes"]?.intValue ?? 0,
                                           sharedBytes: w["shared_mcp_bytes"]?.intValue ?? 0,
                                           sharedCopies: Int(w["shared_mcp_copies"]?.intValue ?? 0))
                }
                undeclared = (r["undeclared"]?.arrayValue ?? []).map { ($0["name"]?.stringValue ?? "?", Int($0["calls_30d"]?.intValue ?? 0)) }
            }
            if let r = try? await model.client.call("tools.hooks") {
                hooks = (r["hooks"]?.arrayValue ?? []).map { h in
                    HookRow(profile: h["profile"]?.stringValue ?? "?", configDir: h["configDir"]?.stringValue ?? "", event: h["event"]?.stringValue ?? "",
                            group: Int(h["group"]?.intValue ?? 0), index: Int(h["index"]?.intValue ?? 0), matcher: h["matcher"]?.stringValue,
                            command: h["command"]?.stringValue)
                }
                fingerprints = (r["fingerprints"]?.objectValue ?? [:]).compactMapValues(\.stringValue)
                events = r["events"]?.stringArray ?? []
            }
        }
    }

    func remove(_ h: HookRow) {
        Task {
            var p: [String: JSONValue] = ["config_dir": .string(h.configDir), "event": .string(h.event), "group": .int(Int64(h.group)),
                                          "index": .int(Int64(h.index)), "command": h.command.map(JSONValue.string) ?? .null]
            if let fp = fingerprints[h.configDir] { p["fingerprint"] = .string(fp) }
            _ = await model.act("tools.hooks.remove", p, onRefused: { error = $0 })
            load()
        }
    }
}

struct AddHookSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var model: AppModel
    let profiles: [QuotaCardData]
    let events: [String]
    let fingerprints: [String: String]
    let done: () -> Void
    @State private var profile = ""
    @State private var event = "SessionStart"
    @State private var matcher = ""
    @State private var command = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Ajouter un hook").font(Typo.sessionTitle)
            Picker("Profil", selection: $profile) { ForEach(profiles) { Text($0.label).tag($0.configDir) } }
            Picker("Événement", selection: $event) { ForEach(events, id: \.self) { Text($0).tag($0) } }
            TextField("Filtre (facultatif : Bash, Edit|Write, startup|resume…)", text: $matcher).textFieldStyle(.roundedBorder)
            TextField("Commande", text: $command).textFieldStyle(.roundedBorder).font(Typo.mono)
            Text("Écrit dans \(profile)/settings.json. Une copie settings.json.agt-bak est gardée avant la première écriture.")
                .font(Typo.secondary).foregroundStyle(.secondary)
            if let error { Text(error).font(Typo.secondary).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Annuler") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Ajouter") { add() }.keyboardShortcut(.defaultAction)
                    .disabled(profile.isEmpty || command.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear { profile = profiles.first?.configDir ?? "" }
    }

    func add() {
        Task {
            var p: [String: JSONValue] = ["config_dir": .string(profile), "event": .string(event), "command": .string(command)]
            if !matcher.trimmingCharacters(in: .whitespaces).isEmpty { p["matcher"] = .string(matcher) }
            if let fp = fingerprints[profile] { p["fingerprint"] = .string(fp) }
            if await model.act("tools.hooks.add", p, onRefused: { error = $0 }) != nil { done(); dismiss() }
        }
    }
}
