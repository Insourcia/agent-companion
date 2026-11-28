import AgtCore
import AppKit
import SwiftUI

/// Kit publié, tel que le rend `kit.etat`.
struct KitInfo: Decodable, Equatable {
    struct Plugin: Decodable, Equatable, Identifiable {
        var nom: String
        var description: String?
        var version: String
        var mcp: [String]
        var hooks: Bool
        var fichiers: Int
        var id: String { nom }
    }
    struct Skills: Decodable, Equatable {
        var depot: String
        var skills: [String]
        var ref: String?
    }
    struct Secret: Decodable, Equatable, Hashable {
        var cle: String
        var plugin: String?
        var bitwarden: String?
        var note: String?
    }
    var version: Int
    var le: Int64
    var par: String
    var empreinte: String
    var note: String?
    var claude_md: String?
    var reglages: JSONValue?
    var plugins: [Plugin]
    var skills: [Skills]
    var secrets: [Secret]

    var skillNames: [String] { skills.flatMap(\.skills) }

    /// « 3 éléments » de la couche de réglages, pour la ligne de résumé.
    var settingsSummary: String {
        guard let o = reglages?.objectValue else { return "" }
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
        guard let r = reglages else { return "" }
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? String(decoding: e.encode(r), as: UTF8.self)) ?? ""
    }
}

struct KitStatus: Decodable {
    struct Installed: Decodable {
        struct Choice: Decodable { var reglages: Bool; var claude_md: Bool; var plugins: [String]; var skills: [String]; var profils: [String] }
        var version: Int
        var empreinte: String
        var le: Int64
        var choix: Choice
        var conflits: [String]
    }
    struct Proposal: Decodable, Identifiable {
        var id: String
        var par: String
        var le: Int64
        var base: Int
        var note: String?
        var kit: KitInfo
    }
    struct Profile: Decodable, Identifiable { var dossier: String; var nom: String; var id: String { dossier } }
    struct Tools: Decodable { var claude: Bool; var npx: Bool }
    var publie: KitInfo?
    var installe: Installed
    var propositions: [Proposal]?
    var maj: Bool
    var admin: Bool
    var profils: [Profile]
    var outils: Tools
    var erreur: String?
}

struct KitReport: Decodable {
    var fait: [String]
    var erreurs: [String]
    var conflits: [String]
    var redemarrer: Bool
}

/// Kit d'une équipe dans Réglages › Équipe, onglet Kit : ce qui est publié, ce que ce Mac en a installé, les propositions.
/// Rien n'est coché d'avance : chacun choisit ce qu'il installe, et dans quels profils.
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
    /// Empreinte du kit à partir duquel le choix a été initialisé.
    @State private var choiceFrom: String?
    @State private var note = ""

    var params: [String: JSONValue] { ["serveur": .string(server), "equipe": .string(team)] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                Text("Kit d'équipe").font(Typo.secondary).fontWeight(.semibold)
                Spacer()
                Button { load() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Relire le kit dans l'espace").disabled(busy)
            }
            if let st = status {
                content(st)
            } else if let loadError {
                Text(loadError).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled)
            } else {
                Text("Lecture du kit…").font(Typo.secondary).foregroundStyle(.secondary)
            }
            if let message { Text(message).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled) }
        }
        .task { load() }
    }

    @ViewBuilder
    func content(_ st: KitStatus) -> some View {
        if let e = st.erreur { Text(e).font(Typo.secondary).foregroundStyle(.orange) }
        if let k = st.publie {
            published(st, k)
        } else {
            Text(st.admin ? "Aucun kit publié. Publier un dossier : kit.json, CLAUDE.md, settings.json, plugins/<nom>/."
                          : "Aucun kit publié pour cette équipe.")
                .font(Typo.secondary).foregroundStyle(.secondary)
        }
        if let r = report { reportView(r) }
        publishing(st)
        ForEach(st.propositions ?? []) { p in proposalRow(st, p) }
    }

    @ViewBuilder
    func published(_ st: KitStatus, _ k: KitInfo) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L(format: "Version %lld, publiée par %@ %@", Int64(k.version), k.par, Format.ago(k.le)))
            if let n = k.note { Text(n).font(Typo.secondary).foregroundStyle(.secondary) }
            Text(installedLine(st, k)).font(Typo.secondary).foregroundStyle(st.maj ? Color.orange : Color.secondary)
        }
        if k.reglages != nil {
            item(L("Réglages communs"), $settings, detail: L(format: "Fusionnés dans le settings.json des profils, retirables : %@", k.settingsSummary)) {
                Text(k.settingsText).font(Typo.mono).textSelection(.enabled)
            }
        }
        if let md = k.claude_md {
            item(L("CLAUDE.md commun"), $claudeMd, detail: L("Importé par une ligne @ dans le CLAUDE.md des profils.")) {
                Text(md).font(Typo.mono).textSelection(.enabled)
            }
        }
        ForEach(k.plugins) { p in
            Toggle(isOn: setBinding($plugins, p.nom)) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L(format: "Plugin %@", p.nom))
                    Text(pluginLine(p)).font(Typo.secondary).foregroundStyle(p.hooks ? Color.orange : Color.secondary)
                }
            }.toggleStyle(.checkbox)
        }
        ForEach(k.skills, id: \.depot) { src in
            ForEach(src.skills, id: \.self) { name in
                Toggle(isOn: setBinding($skills, name)) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L(format: "Skill %@", name))
                        Text(L(format: "npx skills, depuis %@", src.ref.map { "\(src.depot)#\($0)" } ?? src.depot))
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
                Text("Profils").font(Typo.secondary).foregroundStyle(.secondary)
                ForEach(profileList) { p in Toggle(p.nom, isOn: setBinding($profiles, p.dossier)).toggleStyle(.checkbox) }
            }
        }
        if !plugins.isEmpty, !st.outils.claude {
            Text("Commande claude introuvable : les plugins ne peuvent pas s'installer.").font(Typo.secondary).foregroundStyle(.red)
        }
        if !skills.isEmpty, !st.outils.npx {
            Text("npx introuvable (Node.js) : les skills ne peuvent pas s'installer.").font(Typo.secondary).foregroundStyle(.red)
        }
        HStack {
            Button(st.installe.version > 0 ? L("Appliquer") : L("Installer")) { install(k) }
                .disabled(busy || nothingChosen(st) || (profileList.count > 1 && profiles.isEmpty))
            if st.installe.version > 0 {
                Button("Tout retirer") {
                    run("kit.retirer", params) { r in report = try? r["bilan"]?.decode(KitReport.self); choiceFrom = nil }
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
            DisclosureGroup("Voir") { content().frame(maxWidth: .infinity, alignment: .leading) }
                .font(Typo.secondary).padding(.leading, 20)
        }
    }

    func installedLine(_ st: KitStatus, _ k: KitInfo) -> String {
        guard st.installe.version > 0 else { return L("Rien d'installé sur ce Mac : cocher ce que vous voulez.") }
        if st.maj { return L(format: "Installé : version %lld. Nouvelle version publiée : Appliquer pour la prendre.", Int64(st.installe.version)) }
        let conflicts = st.installe.conflits
        return conflicts.isEmpty ? L(format: "Installé : version %lld.", Int64(st.installe.version))
            : L(format: "Installé : version %lld. Réglages du profil gardés (différents du kit) : %@", Int64(st.installe.version), conflicts.joined(separator: ", "))
    }

    func pluginLine(_ p: KitInfo.Plugin) -> String {
        var parts: [String] = []
        if let d = p.description { parts.append(d) }
        if !p.mcp.isEmpty { parts.append(L(format: "serveurs MCP : %@", p.mcp.joined(separator: ", "))) }
        if p.hooks { parts.append(L("hooks : lance des commandes")) }
        return parts.isEmpty ? L(format: "%lld fichier(s)", Int64(p.fichiers)) : parts.joined(separator: " · ")
    }

    func secretLine(_ h: KitInfo.Secret) -> String {
        let who = h.plugin.map { L(format: "Le plugin %@ demandera « %@ »", $0, h.cle) } ?? L(format: "Secret « %@ »", h.cle)
        let where_ = h.bitwarden.map { L(format: " : Bitwarden › %@", $0) } ?? ""
        return who + where_ + (h.note.map { " (\($0))" } ?? "")
    }

    func nothingChosen(_ st: KitStatus) -> Bool {
        !settings && !claudeMd && plugins.isEmpty && skills.isEmpty && st.installe.version == 0
    }

    @ViewBuilder
    func publishing(_ st: KitStatus) -> some View {
        HStack {
            TextField("Note", text: $note, prompt: Text(st.admin ? "Ce qui change, pour les membres (facultatif)" : "Ce que vous proposez (facultatif)"))
            if st.admin {
                Button("Publier un dossier…") {
                    guard let dir = pickFolder(L("Publier")) else { return }
                    run("kit.publier", params.merging(["dossier": .string(dir.path), "note": .string(note)]) { $1 }) { _ in note = "" }
                }.disabled(busy)
            } else {
                Button("Proposer un dossier…") {
                    guard let dir = pickFolder(L("Proposer")) else { return }
                    run("kit.proposer", params.merging(["dossier": .string(dir.path), "note": .string(note)]) { $1 }) { _ in note = "" }
                }.disabled(busy)
            }
            if st.publie != nil {
                Button("Exporter…") { export(nil) }.disabled(busy).help("Écrire le kit publié dans un dossier vide, pour le modifier et le proposer")
            }
        }
    }

    func proposalRow(_ st: KitStatus, _ p: KitStatus.Proposal) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L(format: "Proposition de %@ %@", p.par, Format.ago(p.le)))
                Text(proposalLine(st, p)).font(Typo.secondary).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Exporter…") { export(p.id) }.disabled(busy)
            if st.admin {
                Button("Publier") { run("kit.proposition.accepter", params.merging(["id": .string(p.id)]) { $1 }) }.disabled(busy)
            }
            Button(st.admin ? L("Refuser") : L("Retirer")) { run("kit.proposition.retirer", params.merging(["id": .string(p.id)]) { $1 }) }.disabled(busy)
        }
    }

    func proposalLine(_ st: KitStatus, _ p: KitStatus.Proposal) -> String {
        var parts: [String] = []
        if let n = p.note { parts.append(n) }
        if let cur = st.publie, p.base != cur.version { parts.append(L(format: "partie de la version %lld", Int64(p.base))) }
        parts.append(L(format: "%lld plugin(s), %lld skill(s)", Int64(p.kit.plugins.count), Int64(p.kit.skillNames.count)))
        if let cur = st.publie {
            if p.kit.claude_md != cur.claude_md { parts.append(L("CLAUDE.md modifié")) }
            if p.kit.reglages != cur.reglages { parts.append(L("réglages modifiés")) }
        }
        return parts.joined(separator: " · ")
    }

    func reportView(_ r: KitReport) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(r.fait, id: \.self) { Text("✓ " + $0).font(Typo.secondary).foregroundStyle(.secondary) }
            ForEach(r.erreurs, id: \.self) { Text("✗ " + $0).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled) }
            if r.redemarrer { Text("Relancer les sessions Claude Code pour charger les plugins.").font(Typo.secondary).foregroundStyle(.orange) }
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
        guard let dir = pickFolder(L("Exporter ici")) else { return }
        var p = params
        p["dossier"] = .string(dir.path)
        if let proposal { p["proposition"] = .string(proposal) }
        run("kit.exporter", p) { _ in NSWorkspace.shared.activateFileViewerSelecting([dir]) }
    }

    func install(_ k: KitInfo) {
        var p = params
        p["empreinte"] = .string(k.empreinte)
        p["choix"] = ["reglages": .bool(settings), "claude_md": .bool(claudeMd), "plugins": .array(plugins.sorted().map { .string($0) }),
                      "skills": .array(skills.sorted().map { .string($0) }), "profils": .array(profiles.sorted().map { .string($0) })]
        run("kit.installer", p) { r in report = try? r["bilan"]?.decode(KitReport.self) }
    }

    /// Profils proposés : les profils Claude Code actifs, plus ceux où le kit est déjà posé et qui n'en font plus
    /// partie (profil désactivé, dossier choisi à la main avec `agco kit installer --profil`). Les montrer évite
    /// qu'Appliquer les retire en silence, ou installe dans des profils qu'on n'avait pas choisis.
    static func profileList(_ st: KitStatus) -> [KitStatus.Profile] {
        let known = Set(st.profils.map(\.dossier))
        let extra = (st.installe.version > 0 ? st.installe.choix.profils : []).filter { !known.contains($0) }
        return st.profils + extra.map { KitStatus.Profile(dossier: $0, nom: ($0 as NSString).lastPathComponent) }
    }

    /// Choix repris de l'installation en place ; rien de coché sinon. Profils : ceux de l'installation, ou tous.
    func initChoice(_ st: KitStatus) {
        guard let k = st.publie, choiceFrom != k.empreinte else { return }
        choiceFrom = k.empreinte
        let c = st.installe.version > 0 ? st.installe.choix : nil
        settings = (c?.reglages ?? false) && k.reglages != nil
        claudeMd = (c?.claude_md ?? false) && k.claude_md != nil
        plugins = Set(c?.plugins ?? []).intersection(k.plugins.map(\.nom))
        skills = Set(c?.skills ?? []).intersection(k.skillNames)
        let previous = Set(c?.profils ?? [])
        profiles = previous.isEmpty ? Set(st.profils.map(\.dossier)) : previous
    }

    func load() {
        Task {
            do {
                let r = try await model.client.call("kit.etat", .object(params))
                let st = try r.decode(KitStatus.self)
                status = st
                loadError = nil
                initChoice(st)
            } catch {
                loadError = L(format: "Kit illisible : %@", "\(error)")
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
