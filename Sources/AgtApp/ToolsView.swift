import AgtCore
import Charts
import SwiftUI

/// After v1: cost per project (Quotas view), MCP view and hook editor (Tools view).

struct ProjectCostsSection: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @State private var days = 30
    @State private var rows: [ProjectCost] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Cost per project").font(Typo.section).foregroundStyle(theme.muted)
                Spacer()
                Picker("Period", selection: $days) {
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 160)
            }
            let shown = Array(rows.prefix(10))
            if shown.isEmpty {
                Text("No sessions in the period.").font(Typo.secondary).foregroundStyle(theme.muted)
            } else {
                Chart(shown) { r in
                    BarMark(x: .value("Cost", r.costUSD ?? 0), y: .value("Project", r.projectName))
                        .foregroundStyle(theme.accent)
                        .annotation(position: .trailing) {
                            Text(r.costUSD.map { Format.dollars($0, digits: 0) } ?? "—").font(Typo.secondary).foregroundStyle(theme.muted)
                        }
                }
                .chartXAxis(.hidden)
                .frame(height: CGFloat(shown.count) * 26 + 10)
                Text("Claude Code cost per session, spread over the period in proportion to tokens. Total: \(Format.dollars(rows.compactMap(\.costUSD).reduce(0, +))).")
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

/// Quota alerts: `quota.alerts.enabled` setting (on by default), thresholds 80 and 95 %.
/// Quota alerts (20 and 5 % remaining), as a button in the Quotas view toolbar: a slashed bell
/// when they are off. Written on user action only: reading the setting does not send it back to the daemon.
struct QuotaAlertsToggle: View {
    @EnvironmentObject var model: AppModel
    @State private var on = true

    var body: some View {
        Toggle(isOn: Binding(get: { on }, set: { new in
            on = new
            Task { await model.act("settings.set", ["key": "quota.alerts.enabled", "value": .bool(new)]) }
        })) {
            Label(on ? "Quota alerts on" : "Quota alerts off", systemImage: on ? "bell.badge" : "bell.slash")
        }
        .toggleStyle(.button)
        .help(on ? "Alerts when 20 and 5 % of a limit remain. Click to turn off." : "Alerts off. Click to be alerted when 20 and 5 % of a limit remain.")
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
    /// Where the server is declared: profiles (user scope), "projet x" or "dépôt x" (.mcp.json).
    var profiles: [String]
    var secrets: [String]
    var calls: Int
    var lastUsedAt: Int64?
    /// Instances launched by open sessions and their memory.
    var copies: Int = 0
    var memoryBytes: Int64 = 0
}

/// Weight of open sessions (`tools.mcp` › `weight`).
struct SessionWeight: Equatable {
    var sessions: Int
    var claudeBytes: Int64
    var mcpBytes: Int64
    var mcpCopies: Int
    var idleBytes: Int64
    var idleNames: [String]
    var others: [(label: String, copies: Int, bytes: Int64)]
    /// MCP servers removed from the configuration, still launched by sessions opened before.
    var undeclaredBytes: Int64 = 0
    /// Instances shared by the daemon's bridge, outside sessions.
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
        // The view title is the window title; its commands go in the toolbar.
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { load() } label: { Label("Reload", systemImage: "arrow.clockwise") }
                    .help("Reread the profiles' MCP servers and hooks (⌘R)")
                    .keyboardShortcut("r", modifiers: .command)
            }
        }
        .sheet(isPresented: $adding) { AddHookSheet(profiles: model.quotaCards, events: events, fingerprints: fingerprints) { load() } }
        .confirmationDialog("Remove this hook from settings.json?", isPresented: Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } }),
                            presenting: confirmRemove) { h in
            Button("Remove", role: .destructive) { remove(h) }
        } message: { h in
            Text("\(h.profile) · \(h.event)\(h.matcher.map { " [\($0)]" } ?? "")\n\(h.command ?? "")\n\nA settings.json.agt-bak copy is kept before the first write.")
        }
    }

    var mcpSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("MCP servers").font(Typo.section).foregroundStyle(theme.muted)
            Text("Declared in the profiles and the projects' .mcp.json files. Env and header values are never read: only their names.")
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
                            // Two servers launching the same command cannot be told apart in the process list.
                            let twins = mcp.filter { $0.target == s.target && $0.transport == s.transport && $0.name != s.name }.map(\.name)
                            Text((s.copies > 1 ? L(format: "%lld copies · %@", s.copies, Format.bytes(s.memoryBytes)) : L(format: "1 copy · %@", Format.bytes(s.memoryBytes)))
                                 + (twins.isEmpty ? "" : L(format: " with %@", twins.joined(separator: ", "))))
                                .font(Typo.secondary).monospacedDigit()
                                .foregroundStyle(s.calls <= 1 && s.memoryBytes > 500_000_000 ? theme.warn : theme.muted)
                                .help("Copies started by the open sessions, one per session, and their memory. Servers that run the same command are counted together.")
                        }
                        Text(s.calls > 0 ? "\(s.calls) call\(s.calls > 1 ? "s" : "") in 30 d · \(Format.ago(s.lastUsedAt))" : "unused for 30 d")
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
                Text(L(format: "Called without a declaration in the profiles (plugins, connectors): %@", undeclared.map { "\($0.0) (\($0.1))" }.joined(separator: ", ")))
                    .font(Typo.secondary).foregroundStyle(theme.muted)
            }
        }
    }

    /// What open sessions weigh, and the share of servers that go unused.
    func weightCard(_ w: SessionWeight) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Weight of open sessions").font(Typo.body.weight(.semibold)).foregroundStyle(theme.text)
            Text("\(w.sessions) session\(w.sessions > 1 ? "s" : ""): \(Format.bytes(w.claudeBytes)) for Claude Code, \(Format.bytes(w.mcpBytes)) for their MCP servers (\(w.mcpCopies) copies: each session starts its own).")
                .font(Typo.secondary).foregroundStyle(theme.text).fixedSize(horizontal: false, vertical: true)
            if w.idleBytes > 0 {
                Text("\(Format.bytes(w.idleBytes)) goes to servers called at most once in 30 days: \(w.idleNames.joined(separator: ", ")). Removing them from the profiles' configuration frees this memory the next time each session starts.")
                    .font(Typo.secondary).foregroundStyle(theme.warn).fixedSize(horizontal: false, vertical: true)
            }
            if w.sharedCopies > 0 {
                Text(w.sharedCopies == 1
                     ? L(format: "Servers shared by the daemon: 1 copy, %@, on top of the sessions.", Format.bytes(w.sharedBytes))
                     : L(format: "Servers shared by the daemon: %lld copies, %@, on top of the sessions.", w.sharedCopies, Format.bytes(w.sharedBytes)))
                    .font(Typo.secondary).foregroundStyle(theme.muted)
            }
            if w.undeclaredBytes > 0 {
                Text(L(format: "%@ goes to MCP servers that are no longer declared: sessions opened before their removal still run them. The memory comes back when those sessions sleep or close.",
                       Format.bytes(w.undeclaredBytes)))
                    .font(Typo.secondary).foregroundStyle(theme.bad).fixedSize(horizontal: false, vertical: true)
            }
            if !w.others.isEmpty {
                Text(L(format: "Other session processes: %@", w.others.prefix(4).map { "\($0.label) \(Format.bytes($0.bytes))\($0.copies > 1 ? " (\($0.copies))" : "")" }.joined(separator: ", ")))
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
                Button("Add a hook…") { adding = true }.disabled(model.quotaCards.isEmpty)
            }
            ForEach(Array(Dictionary(grouping: hooks, by: \.profile).sorted { $0.key < $1.key }), id: \.key) { profile, list in
                Text(profile).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text).padding(.top, 4)
                ForEach(list) { h in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(h.event).font(Typo.mono).foregroundStyle(theme.text).frame(width: 150, alignment: .leading)
                        Text(h.matcher ?? "—").font(Typo.monoSmall).foregroundStyle(theme.muted).frame(width: 150, alignment: .leading)
                        Text(h.command ?? "").font(Typo.monoSmall).foregroundStyle(theme.muted).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Spacer()
                        Button("Remove…") { confirmRemove = h }.buttonStyle(.link).font(Typo.secondary)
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
                    // The same server declared in several profiles or repos fits on one card, with the list of declarations.
                    let key = [s["name"], s["transport"], s["target"]].map { $0?.stringValue ?? "" }.joined(separator: "|")
                    if grouped[key] == nil {
                        var secrets: [String] = []
                        if let e = s["envKeys"]?.stringArray, !e.isEmpty { secrets.append(L(format: "env: %@", e.joined(separator: ", "))) }
                        if let h = s["headerKeys"]?.stringArray, !h.isEmpty { secrets.append(L(format: "headers: %@", h.joined(separator: ", "))) }
                        if s["headersHelper"]?.boolValue == true { secrets.append(L("headers via headersHelper")) }
                        grouped[key] = MCPRow(id: key, name: s["name"]?.stringValue ?? "?", scope: s["scope"]?.stringValue ?? "", project: s["project"]?.stringValue,
                                              transport: s["transport"]?.stringValue ?? "", target: s["target"]?.stringValue ?? "", profiles: [],
                                              secrets: secrets, calls: Int(s["calls30d"]?.intValue ?? 0), lastUsedAt: s["lastUsedAt"]?.intValue,
                                              copies: Int(s["copies"]?.intValue ?? 0), memoryBytes: s["memoryBytes"]?.intValue ?? 0)
                        order.append(key)
                    }
                    let scope = s["scope"]?.stringValue ?? ""
                    let place = scope == "utilisateur" ? (s["profile"]?.stringValue ?? "?")
                        : { let name = (s["project"]?.stringValue as NSString?)?.lastPathComponent ?? "?"; return scope == "fichier" ? L(format: "repo %@", name) : L(format: "project %@", name) }()
                    if grouped[key]?.profiles.contains(place) == false { grouped[key]?.profiles.append(place) }
                }
                // Heaviest first: that is where room for other sessions is gained.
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
            Text("Add a hook").font(Typo.sessionTitle)
            Picker("Profile", selection: $profile) { ForEach(profiles) { Text($0.label).tag($0.configDir) } }
            Picker("Event", selection: $event) { ForEach(events, id: \.self) { Text($0).tag($0) } }
            TextField("Filter (optional: Bash, Edit|Write, startup|resume…)", text: $matcher).textFieldStyle(.roundedBorder)
            TextField("Command", text: $command).textFieldStyle(.roundedBorder).font(Typo.mono)
            Text("Written to \(profile)/settings.json. A settings.json.agt-bak copy is kept before the first write.")
                .font(Typo.secondary).foregroundStyle(.secondary)
            if let error { Text(error).font(Typo.secondary).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") { add() }.keyboardShortcut(.defaultAction)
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
