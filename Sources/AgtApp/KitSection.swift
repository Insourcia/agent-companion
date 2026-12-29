import AgtCore
import AppKit
import SwiftUI

/// Published kit, as returned by `kit.status`.
struct KitInfo: Decodable, Equatable {
    struct Plugin: Decodable, Equatable, Identifiable {
        var name: String
        var description: String?
        var version: String
        var mcp: [String]
        var hooks: Bool
        var files: Int
        var id: String { name }
    }
    struct Skills: Decodable, Equatable {
        var repo: String
        var skills: [String]
        var ref: String?
    }
    struct Secret: Decodable, Equatable, Hashable {
        var key: String
        var plugin: String?
        var bitwarden: String?
        var note: String?
    }
    var version: Int
    var at: Int64
    var by: String
    var fingerprint: String
    var note: String?
    var claude_md: String?
    var settings: JSONValue?
    var plugins: [Plugin]
    var skills: [Skills]
    var secrets: [Secret]

    var skillNames: [String] { skills.flatMap(\.skills) }

    /// "3 éléments" of the settings layer, for the summary row.
    var settingsSummary: String {
        guard let o = settings?.objectValue else { return "" }
        var parts: [String] = []
        for k in o.keys.sorted() {
            switch o[k] {
            case .object(let sub)?:
                let n = sub.values.reduce(0) { $0 + ($1.arrayValue?.count ?? 1) }
                parts.append("\(k) (\(n))")
            case .array(let a)?: parts.append("\(k) (\(a.count))")
            default: parts.append(k)
            }
        }
        return parts.joined(separator: ", ")
    }

    var settingsText: String {
        guard let r = settings else { return "" }
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? String(decoding: e.encode(r), as: UTF8.self)) ?? ""
    }
}

struct KitStatus: Decodable {
    enum CodingKeys: String, CodingKey { case published, installed, proposals, updateAvailable = "update_available", admin, profiles, tools, error }
    struct Installed: Decodable {
        struct Choice: Decodable { var settings: Bool; var claude_md: Bool; var plugins: [String]; var skills: [String]; var profiles: [String] }
        var version: Int
        var fingerprint: String
        var at: Int64
        var choice: Choice
        var conflicts: [String]
    }
    struct Proposal: Decodable, Identifiable {
        var id: String
        var by: String
        var at: Int64
        var base: Int
        var note: String?
        var kit: KitInfo
    }
    struct Profile: Decodable, Identifiable { var folder: String; var name: String; var id: String { folder } }
    struct Tools: Decodable { var claude: Bool; var npx: Bool }
    var published: KitInfo?
    var installed: Installed
    var proposals: [Proposal]?
    var updateAvailable: Bool
    var admin: Bool
    var profiles: [Profile]
    var tools: Tools
    var error: String?
}

struct KitReport: Decodable {
    var done: [String]
    var errors: [String]
    var conflicts: [String]
    var restart: Bool
}

/// A team's kit in Settings › Team, Kit tab: what is published, what this Mac has installed from it, the proposals.
/// Nothing is checked in advance: everyone chooses what to install, and in which profiles.
struct KitSection: View {
    @EnvironmentObject var model: AppModel
    let server: String
    let team: String

    @State private var status: KitStatus?
    @State private var loadError: String?
    @State private var busy = false
    @State private var message: String?
    @State private var report: KitReport?
    @State private var settings = false
    @State private var claudeMd = false
    @State private var plugins: Set<String> = []
    @State private var skills: Set<String> = []
    @State private var profiles: Set<String> = []
    /// Fingerprint of the kit the choice was initialized from.
    @State private var choiceFrom: String?
    @State private var note = ""

    var params: [String: JSONValue] { ["server": .string(server), "team": .string(team)] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                Text("Team kit").font(Typo.secondary).fontWeight(.semibold)
                Spacer()
                Button { load() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Reload the kit from the space").disabled(busy)
            }
            if let st = status {
                content(st)
            } else if let loadError {
                Text(loadError).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled)
            } else {
                Text("Reading the kit…").font(Typo.secondary).foregroundStyle(.secondary)
            }
            if let message { Text(message).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled) }
        }
        .task { load() }
    }

    @ViewBuilder
    func content(_ st: KitStatus) -> some View {
        if let e = st.error { Text(e).font(Typo.secondary).foregroundStyle(.orange) }
        if let k = st.published {
            published(st, k)
        } else {
            Text(st.admin ? "No kit published. Publish a folder: kit.json, CLAUDE.md, settings.json, plugins/<name>/."
                          : "No kit published for this team.")
                .font(Typo.secondary).foregroundStyle(.secondary)
        }
        if let r = report { reportView(r) }
        publishing(st)
        ForEach(st.proposals ?? []) { p in proposalRow(st, p) }
    }

    @ViewBuilder
    func published(_ st: KitStatus, _ k: KitInfo) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L(format: "Version %lld, published by %@ %@", Int64(k.version), k.by, Format.ago(k.at)))
            if let n = k.note { Text(n).font(Typo.secondary).foregroundStyle(.secondary) }
            Text(installedLine(st, k)).font(Typo.secondary).foregroundStyle(st.updateAvailable ? Color.orange : Color.secondary)
        }
        if k.settings != nil {
            item(L("Shared settings"), $settings, detail: L(format: "Merged into the profiles' settings.json, removable: %@", k.settingsSummary)) {
                Text(k.settingsText).font(Typo.mono).textSelection(.enabled)
            }
        }
        if let md = k.claude_md {
            item(L("Shared CLAUDE.md"), $claudeMd, detail: L("Imported by an @ line in the profiles' CLAUDE.md.")) {
                Text(md).font(Typo.mono).textSelection(.enabled)
            }
        }
        ForEach(k.plugins) { p in
            Toggle(isOn: setBinding($plugins, p.name)) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L(format: "Plugin %@", p.name))
                    Text(pluginLine(p)).font(Typo.secondary).foregroundStyle(p.hooks ? Color.orange : Color.secondary)
                }
            }.toggleStyle(.checkbox)
        }
        ForEach(k.skills, id: \.repo) { src in
            ForEach(src.skills, id: \.self) { name in
                Toggle(isOn: setBinding($skills, name)) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L(format: "Skill %@", name))
                        Text(L(format: "npx skills, from %@", src.ref.map { "\(src.repo)#\($0)" } ?? src.repo))
                            .font(Typo.secondary).foregroundStyle(.secondary)
                    }
                }.toggleStyle(.checkbox)
            }
        }
        ForEach(k.secrets, id: \.self) { h in
            Text(secretLine(h)).font(Typo.secondary).foregroundStyle(.secondary).textSelection(.enabled)
        }
        let profileList = Self.profileList(st)
        if profileList.count > 1 {
            HStack(spacing: 12) {
                Text("Profiles").font(Typo.secondary).foregroundStyle(.secondary)
                ForEach(profileList) { p in Toggle(p.name, isOn: setBinding($profiles, p.folder)).toggleStyle(.checkbox) }
            }
        }
        if !plugins.isEmpty, !st.tools.claude {
            Text("claude command not found: plugins cannot be installed.").font(Typo.secondary).foregroundStyle(.red)
        }
        if !skills.isEmpty, !st.tools.npx {
            Text("npx not found (Node.js): skills cannot be installed.").font(Typo.secondary).foregroundStyle(.red)
        }
        HStack {
            Button(st.installed.version > 0 ? L("Apply") : L("Install")) { install(k) }
                .disabled(busy || nothingChosen(st) || (profileList.count > 1 && profiles.isEmpty))
            if st.installed.version > 0 {
                Button("Remove all") {
                    run("kit.uninstall", params) { r in report = try? r["report"]?.decode(KitReport.self); choiceFrom = nil }
                }.disabled(busy)
            }
            if busy { ProgressView().controlSize(.small) }
        }
    }

    func item<Detail: View>(_ title: String, _ isOn: Binding<Bool>, detail: String, @ViewBuilder content: @escaping () -> Detail) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(isOn: isOn) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                    Text(detail).font(Typo.secondary).foregroundStyle(.secondary)
                }
            }.toggleStyle(.checkbox)
            DisclosureGroup("Show") { content().frame(maxWidth: .infinity, alignment: .leading) }
                .font(Typo.secondary).padding(.leading, 20)
        }
    }

    func installedLine(_ st: KitStatus, _ k: KitInfo) -> String {
        guard st.installed.version > 0 else { return L("Nothing installed on this Mac: tick what you want.") }
        if st.updateAvailable { return L(format: "Installed: version %lld. A new version is published: Apply to take it.", Int64(st.installed.version)) }
        let conflicts = st.installed.conflicts
        return conflicts.isEmpty ? L(format: "Installed: version %lld.", Int64(st.installed.version))
            : L(format: "Installed: version %lld. Profile settings kept (different from the kit): %@", Int64(st.installed.version), conflicts.joined(separator: ", "))
    }

    func pluginLine(_ p: KitInfo.Plugin) -> String {
        var parts: [String] = []
        if let d = p.description { parts.append(d) }
        if !p.mcp.isEmpty { parts.append(L(format: "MCP servers: %@", p.mcp.joined(separator: ", "))) }
        if p.hooks { parts.append(L("hooks: runs commands")) }
        return parts.isEmpty ? L(format: "%lld file(s)", Int64(p.files)) : parts.joined(separator: " · ")
    }

    func secretLine(_ h: KitInfo.Secret) -> String {
        let who = h.plugin.map { L(format: "Plugin %@ will ask for “%@”", $0, h.key) } ?? L(format: "Secret “%@”", h.key)
        let where_ = h.bitwarden.map { L(format: ": Bitwarden › %@", $0) } ?? ""
        return who + where_ + (h.note.map { " (\($0))" } ?? "")
    }

    func nothingChosen(_ st: KitStatus) -> Bool {
        !settings && !claudeMd && plugins.isEmpty && skills.isEmpty && st.installed.version == 0
    }

    @ViewBuilder
    func publishing(_ st: KitStatus) -> some View {
        HStack {
            TextField("Note", text: $note, prompt: Text(st.admin ? "What changes, for members (optional)" : "What you propose (optional)"))
            if st.admin {
                Button("Publish a folder…") {
                    guard let dir = pickFolder(L("Publish")) else { return }
                    run("kit.publish", params.merging(["folder": .string(dir.path), "note": .string(note)]) { $1 }) { _ in note = "" }
                }.disabled(busy)
            } else {
                Button("Propose a folder…") {
                    guard let dir = pickFolder(L("Propose")) else { return }
                    run("kit.propose", params.merging(["folder": .string(dir.path), "note": .string(note)]) { $1 }) { _ in note = "" }
                }.disabled(busy)
            }
            if st.published != nil {
                Button("Export…") { export(nil) }.disabled(busy).help("Write the published kit to an empty folder, to edit and propose it")
            }
        }
    }

    func proposalRow(_ st: KitStatus, _ p: KitStatus.Proposal) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L(format: "Proposal from %@ %@", p.by, Format.ago(p.at)))
                Text(proposalLine(st, p)).font(Typo.secondary).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Export…") { export(p.id) }.disabled(busy)
            if st.admin {
                Button("Publish") { run("kit.proposal.accept", params.merging(["id": .string(p.id)]) { $1 }) }.disabled(busy)
            }
            Button(st.admin ? L("Reject") : L("Remove")) { run("kit.proposal.remove", params.merging(["id": .string(p.id)]) { $1 }) }.disabled(busy)
        }
    }

    func proposalLine(_ st: KitStatus, _ p: KitStatus.Proposal) -> String {
        var parts: [String] = []
        if let n = p.note { parts.append(n) }
        if let cur = st.published, p.base != cur.version { parts.append(L(format: "based on version %lld", Int64(p.base))) }
        parts.append(L(format: "%lld plugin(s), %lld skill(s)", Int64(p.kit.plugins.count), Int64(p.kit.skillNames.count)))
        if let cur = st.published {
            if p.kit.claude_md != cur.claude_md { parts.append(L("CLAUDE.md changed")) }
            if p.kit.settings != cur.settings { parts.append(L("settings changed")) }
        }
        return parts.joined(separator: " · ")
    }

    func reportView(_ r: KitReport) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(r.done, id: \.self) { Text("✓ " + $0).font(Typo.secondary).foregroundStyle(.secondary) }
            ForEach(r.errors, id: \.self) { Text("✗ " + $0).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled) }
            if r.restart { Text("Restart Claude Code sessions to load the plugins.").font(Typo.secondary).foregroundStyle(.orange) }
        }
    }

    func setBinding(_ set: Binding<Set<String>>, _ value: String) -> Binding<Bool> {
        Binding(get: { set.wrappedValue.contains(value) }, set: { on in
            if on { set.wrappedValue.insert(value) } else { set.wrappedValue.remove(value) }
        })
    }

    func pickFolder(_ prompt: String) -> URL? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.allowsMultipleSelection = false
        p.prompt = prompt
        return p.runModal() == .OK ? p.url : nil
    }

    func export(_ proposal: String?) {
        guard let dir = pickFolder(L("Export here")) else { return }
        var p = params
        p["folder"] = .string(dir.path)
        if let proposal { p["proposal"] = .string(proposal) }
        run("kit.export", p) { _ in NSWorkspace.shared.activateFileViewerSelecting([dir]) }
    }

    func install(_ k: KitInfo) {
        var p = params
        p["fingerprint"] = .string(k.fingerprint)
        p["choice"] = ["settings": .bool(settings), "claude_md": .bool(claudeMd), "plugins": .array(plugins.sorted().map { .string($0) }),
                      "skills": .array(skills.sorted().map { .string($0) }), "profiles": .array(profiles.sorted().map { .string($0) })]
        run("kit.install", p) { r in report = try? r["report"]?.decode(KitReport.self) }
    }

    /// Offered profiles: the active Claude Code profiles, plus those where the kit is already installed but that are
    /// no longer among them (disabled profile, folder chosen by hand with `agco kit install --profile`). Showing them
    /// keeps Apply from silently removing them, or installing into profiles nobody chose.
    static func profileList(_ st: KitStatus) -> [KitStatus.Profile] {
        let known = Set(st.profiles.map(\.folder))
        let extra = (st.installed.version > 0 ? st.installed.choice.profiles : []).filter { !known.contains($0) }
        return st.profiles + extra.map { KitStatus.Profile(folder: $0, name: ($0 as NSString).lastPathComponent) }
    }

    /// Choice taken from the current install; nothing checked otherwise. Profiles: those of the install, or all.
    func initChoice(_ st: KitStatus) {
        guard let k = st.published, choiceFrom != k.fingerprint else { return }
        choiceFrom = k.fingerprint
        let c = st.installed.version > 0 ? st.installed.choice : nil
        settings = (c?.settings ?? false) && k.settings != nil
        claudeMd = (c?.claude_md ?? false) && k.claude_md != nil
        plugins = Set(c?.plugins ?? []).intersection(k.plugins.map(\.name))
        skills = Set(c?.skills ?? []).intersection(k.skillNames)
        let previous = Set(c?.profiles ?? [])
        profiles = previous.isEmpty ? Set(st.profiles.map(\.folder)) : previous
    }

    func load() {
        Task {
            do {
                let r = try await model.client.call("kit.status", .object(params))
                let st = try r.decode(KitStatus.self)
                status = st
                loadError = nil
                initChoice(st)
            } catch {
                loadError = L(format: "Kit unreadable: %@", "\(error)")
            }
        }
    }

    func run(_ method: String, _ p: [String: JSONValue], then: @escaping (JSONValue) -> Void = { _ in }) {
        busy = true
        message = nil
        Task {
            let r = await model.act(method, p) { message = $0 }
            busy = false
            if let r { then(r) }
            load()
        }
    }
}
