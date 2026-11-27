import AgtCore
import GRDB
import SwiftUI

/// Équipe, étape « observer » : espace d'équipe (Réglages › Équipe), session
/// discrète (menu d'une session) et bilan de la semaine (vue Outils). Aucun rapprochement n'est montré ailleurs.
extension AppModel {
    func refreshTeam() {
        Task {
            guard let st = try? await client.call("team.status") else { return }
            teamEnabled = st["settings"]?["enabled"]?.boolValue == true
            teamDiscreet = Set(st["settings"]?["discreet"]?.stringArray ?? [])
        }
    }

    func setDiscreet(_ s: SessionSummary, _ on: Bool) {
        Task {
            if await act("team.discreet", ["session": .string(s.id), "discreet": .bool(on)]) != nil {
                if on { teamDiscreet.insert(s.id) } else { teamDiscreet.remove(s.id) }
            }
        }
    }
}

/// Réglages › Équipe, en parcours guidé selon l'état de l'espace (`team.space`) :
/// pas de bus d'équipe actif → l'expliquer et mener aux fils du bus ; pas d'espace → le créer (ou le décrire si le
/// seau existe déjà) ; espace prêt → sa fiche, « Participer », les membres, la vérification de l'accès et les étapes
/// à donner à un collègue. Un collègue qui rejoint n'a qu'à choisir le bus et cocher « Participer ».
struct TeamSettingsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var view: TeamSpaceView?
    @State private var buses: [String] = []
    /// Nom montré de chaque bus : l'équipe pour un bus de l'espace.
    @State private var busLabels: [String: String] = [:]
    @State private var bus = ""
    @State private var enabled = false
    @State private var name = ""
    @State private var localRules: [String] = []
    @State private var known: [String] = []
    @State private var draftName = ""
    @State private var draftRules: [String] = []
    @State private var drafted = false
    @State private var editing = false
    @State private var newLocalRule = ""
    @State private var check: TeamAccessCheck?
    @State private var checkError: String?
    @State private var checking = false
    @State private var confirmCreate = false
    @State private var busy = false
    @State private var copied = false
    @State private var message: String?
    @State private var loaded = false

    var body: some View {
        Form {
            Section {
                Text(L("Savoir qu'un collègue traite déjà le même sujet. Chaque session vivante des dépôts de l'équipe publie une carte dans l'espace d'équipe, sur le bus de l'équipe : dépôt, branche, titre, résumé de deux phrases masqué, fichiers modifiés, ticket et état. Jamais de transcript. Pendant l'observation, rien n'est affiché : le bilan est dans Outils."))
                    .font(Typo.secondary).foregroundStyle(.secondary)
                if buses.count > 1 || (!bus.isEmpty && !buses.contains(bus)) {
                    Picker(L("Bus d'équipe"), selection: $bus) {
                        Text(L("Premier bus d'équipe actif")).tag("")
                        ForEach(buses, id: \.self) { Text(busLabels[$0] ?? $0).tag($0) }
                        if !bus.isEmpty && !buses.contains(bus) { Text(L(format: "%@ (inactif)", bus)).tag(bus) }
                    }
                    .onChange(of: bus) { _, v in if loaded { save(["bus": .string(v)]) } }
                }
            }
            if let v = view {
                switch v.state {
                case "sans_bus": noBus(v)
                case "injoignable": unreachable(v)
                case "seau_absent", "sans_espace": describe(v)
                default: ready(v)
                }
            } else {
                Section {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(L("Lecture de l'espace d'équipe…")).font(Typo.secondary)
                    }
                }
            }
            if let message { Section { Text(message).font(Typo.secondary).textSelection(.enabled) } }
        }
        .formStyle(.grouped)
        .onAppear { load() }
        .confirmationDialog(L(format: "Créer l'espace « %@ » sur le bus « %@ » ?", draftName, label(view?.bus)),
                            isPresented: $confirmCreate, titleVisibility: .visible) {
            Button(L("Créer l'espace")) { create() }
            Button(L("Annuler"), role: .cancel) {}
        } message: {
            Text(L("Un seau clé-valeur sur le bus : une valeur par clé, entrées effacées au bout de 72 h, et la description de l'espace. À faire une fois pour toute l'équipe, avec son accord."))
        }
    }

    // MARK: États

    @ViewBuilder func noBus(_ v: TeamSpaceView) -> some View {
        Section(L("Bus d'équipe")) {
            Text(L("Aucun bus d'équipe actif. L'espace vit sur le bus de l'équipe : active-le d'abord dans la vue Fils du bus. Le bus doit être déclaré sur ce Mac (dossier ~/.agent-bus) : demande-le à qui gère le bus de l'équipe."))
                .font(Typo.secondary)
            HStack {
                Button(L("Ouvrir les fils du bus")) { openBus() }
                Button(L("Réessayer")) { load() }
            }
        }
        participation(v, compact: true)
    }

    @ViewBuilder func unreachable(_ v: TeamSpaceView) -> some View {
        Section(L("Bus d'équipe")) {
            Text(L(format: "Le bus « %@ » ne répond pas : %@", label(v.bus), v.detail ?? "?"))
                .font(Typo.secondary).foregroundStyle(.orange).textSelection(.enabled)
            Button(L("Réessayer")) { load() }
        }
        participation(v, compact: true)
    }

    /// Pas encore d'espace : le créer (seau absent) ou le décrire (seau présent sans description).
    @ViewBuilder func describe(_ v: TeamSpaceView) -> some View {
        let creating = v.state == "seau_absent"
        Section(creating ? L("Créer l'espace") : L("Décrire l'espace")) {
            Text(creating
                 ? L(format: "Aucun espace sur le bus « %@ ». À créer une fois pour toute l'équipe, avec son accord. Les collègues n'auront ensuite qu'à cocher « Participer » : le nom et les dépôts viennent du bus.", label(v.bus))
                 : L(format: "Le seau « %@ » existe sur le bus « %@ », mais l'espace n'y est pas décrit. Le décrire une fois : les collègues n'auront ensuite qu'à cocher « Participer ».", v.bucket, label(v.bus)))
                .font(Typo.secondary)
            if let d = v.detail { Text(d).font(Typo.secondary).foregroundStyle(.secondary) }
            TextField(L("Nom de l'espace"), text: $draftName)
        }
        Section(L("Dépôts de l'équipe")) {
            TeamRulesEditor(rules: $draftRules, known: known)
            HStack {
                Spacer()
                Button(creating ? L("Créer l'espace…") : L("Décrire l'espace")) {
                    if creating { confirmCreate = true } else { create() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy || draftName.trimmingCharacters(in: .whitespaces).isEmpty || draftRules.isEmpty)
            }
        }
        participation(v, compact: true)
    }

    @ViewBuilder func ready(_ v: TeamSpaceView) -> some View {
        if let s = v.space {
            Section(L("Espace")) {
                LabeledContent(L("Nom"), value: s.name)
                LabeledContent(L("Dépôts suivis")) {
                    VStack(alignment: .trailing, spacing: 2) {
                        ForEach(s.repos, id: \.self) { Text($0).font(Typo.mono).textSelection(.enabled) }
                    }
                }
                if let pending = v.me.pendingRules, !pending.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L(format: "Ajoutés à l'espace depuis que ce Mac l'a rejoint : %@. Ce Mac ne les suit pas encore : ses sessions dans ces dépôts ne publient pas de carte.", pending.joined(separator: ", ")))
                            .font(Typo.secondary).foregroundStyle(.orange).textSelection(.enabled)
                        Button(L("Suivre aussi ces dépôts")) { acceptRules() }.disabled(busy)
                    }
                }
                LabeledContent(L("Créé"), value: L(format: "par %@, %@", v.displayName(s.createdBy), Format.date(s.createdAt)))
                if s.edition > 1 {
                    LabeledContent(L("Modifié"), value: L(format: "par %@, %@", v.displayName(s.updatedBy), Format.date(s.updatedAt)))
                }
                if !editing {
                    Button(L("Modifier l'espace…")) {
                        draftName = s.name; draftRules = s.repos; editing = true
                    }
                }
            }
            if editing {
                Section(L("Modifier l'espace")) {
                    TextField(L("Nom de l'espace"), text: $draftName)
                    TeamRulesEditor(rules: $draftRules, known: known)
                    HStack {
                        Text(L("La modification vaut pour toute l'équipe. Si quelqu'un l'a changé entre-temps, elle est refusée : relis-le et recommence."))
                            .font(Typo.secondary).foregroundStyle(.secondary)
                        Spacer()
                        Button(L("Annuler")) { editing = false }
                        Button(L("Enregistrer")) { update(s) }
                            .buttonStyle(.borderedProminent)
                            .disabled(busy || draftName.trimmingCharacters(in: .whitespaces).isEmpty || draftRules.isEmpty)
                    }
                }
            }
        } else {
            Section(L("Espace")) {
                Text(v.detail ?? L("Description de l'espace illisible.")).font(Typo.secondary).foregroundStyle(.orange)
            }
        }
        participation(v, compact: false)
        members(v)
        access(v)
        if let s = v.space { join(v, s) }
    }

    // MARK: Sections

    /// « Participer » et le nom affiché. `compact` : hors d'un espace prêt, seulement pour pouvoir arrêter.
    @ViewBuilder func participation(_ v: TeamSpaceView, compact: Bool) -> some View {
        if !compact || v.me.enabled || !localRules.isEmpty {
            Section(L("Ma participation")) {
                Toggle(isOn: $enabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Participer"))
                        Text(L("Mes sessions des dépôts suivis publient leur carte, et celles des collègues sont rapprochées des miennes sur ce Mac. Une session peut être rendue discrète depuis son menu."))
                            .font(Typo.secondary).foregroundStyle(.secondary)
                    }
                }
                .onChange(of: enabled) { _, on in if loaded { save(["enabled": .bool(on)]) } }
                if !compact {
                    TextField(L("Nom affiché"), text: $name, prompt: Text(v.identity ?? ""))
                        .onSubmit { save(["name": .string(name)]) }
                }
                if v.me.enabled {
                    LabeledContent(L("État"), value: Self.stateLabel(v.me.status)
                                   + (v.me.status == "actif" ? " · " + L(format: "%lld cartes publiées", v.me.published) : ""))
                }
                localAdditions(v)
            }
        }
    }

    /// Ajouts de ce Mac aux règles de l'espace (`team.repos`). Avant les espaces, c'était la seule liste.
    @ViewBuilder func localAdditions(_ v: TeamSpaceView) -> some View {
        let spaceRules = v.space?.repos ?? []
        let covered = localRules.filter { TeamRules.follows($0, rules: spaceRules) }
        DisclosureGroup(localRules.isEmpty ? L("Dépôts en plus, sur ce Mac seulement")
                                           : L(format: "Dépôts en plus, sur ce Mac seulement (%lld)", localRules.count)) {
            if !covered.isEmpty {
                HStack {
                    Text(covered.count == localRules.count
                         ? L("Tous ces dépôts sont déjà couverts par l'espace.")
                         : L(format: "%lld de ces dépôts sont déjà couverts par l'espace.", covered.count))
                        .font(Typo.secondary).foregroundStyle(.secondary)
                    Spacer()
                    Button(L("Retirer ceux couverts")) { setLocalRules(localRules.filter { !covered.contains($0) }) }
                }
            }
            ForEach(localRules, id: \.self) { r in
                HStack {
                    Text(r).font(Typo.mono)
                    Spacer()
                    Button(L("Retirer")) { setLocalRules(localRules.filter { $0 != r }) }.buttonStyle(.link)
                }
            }
            HStack {
                TextField(L("Règle"), text: $newLocalRule, prompt: Text(L("gitlab.com/groupe")))
                    .onSubmit { addLocalRule() }
                Button(L("Ajouter")) { addLocalRule() }.disabled(newLocalRule.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Text(L("Suivis par ce Mac seulement, en plus des dépôts de l'espace. Les collègues ne les voient pas comme règle, seulement les cartes qui en partent."))
                .font(Typo.secondary).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder func members(_ v: TeamSpaceView) -> some View {
        Section(L("Membres")) {
            if v.members.isEmpty {
                Text(L("Personne ne participe encore.")).font(Typo.secondary).foregroundStyle(.secondary)
            }
            ForEach(v.members) { m in
                HStack(spacing: 8) {
                    Text(m.me ? L(format: "%@ (toi)", m.name) : m.name)
                    if let ver = m.version { Text(ver).font(Typo.monoSmall).foregroundStyle(.secondary) }
                    Spacer()
                    Text(m.cards == 1 ? L("1 carte") : L(format: "%lld cartes", m.cards)).font(Typo.secondary).foregroundStyle(.secondary)
                    if let t = m.lastSeen { Text(L(format: "vu %@", Format.ago(t))).font(Typo.secondary).foregroundStyle(.secondary) }
                }
                .accessibilityElement(children: .combine)
            }
            Text(L("« Vu » : dernière carte ou présence, à cinq minutes près. Aucun historique n'est gardé."))
                .font(Typo.secondary).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder func access(_ v: TeamSpaceView) -> some View {
        Section(L("Accès au bus")) {
            HStack {
                Text(L("Écrit une clé d'essai dans le seau, la relit puis l'efface."))
                    .font(Typo.secondary).foregroundStyle(.secondary)
                Spacer()
                if checking { ProgressView().controlSize(.small) }
                Button(L("Vérifier l'accès")) { runCheck() }.disabled(checking)
            }
            if let c = check {
                Label(c.ok ? L("Écriture et relecture : OK") : L("Accès incomplet"),
                      systemImage: c.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(c.ok ? Color.green : Color.orange)
                Text(Self.checkDetail(c)).font(Typo.secondary).foregroundStyle(.secondary)
                if let e = c.error { Text(e).font(Typo.secondary).foregroundStyle(.orange).textSelection(.enabled) }
            } else if let e = checkError {
                Text(e).font(Typo.secondary).foregroundStyle(.orange).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder func join(_ v: TeamSpaceView, _ s: TeamSpace) -> some View {
        let steps = Self.joinSteps(bus: label(v.bus), space: s.name, espace: v.bus?.hasPrefix("espace-") == true)
        Section(L("Pour qu'un collègue rejoigne")) {
            Text(steps).font(Typo.secondary).textSelection(.enabled)
            HStack {
                Spacer()
                Button(copied ? L("Copié") : L("Copier les étapes")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(steps, forType: .string)
                    copied = true
                }
            }
        }
    }

    // MARK: Textes

    static func joinSteps(bus: String, space: String, espace: Bool = false) -> String {
        [L(format: "Pour rejoindre l'espace d'équipe « %@ » dans Agent Companion :", space),
         L(format: "1. Installer Agent Companion, version %@ ou plus récente.", AgtIdentity.version),
         espace ? L(format: "2. Dans Réglages › Espace, rejoindre l'équipe « %@ » avec le code d'invitation reçu.", bus)
                : L(format: "2. Dans la vue Fils du bus, lire le bus « %@ ».", bus),
         L("3. Ouvrir Réglages › Équipe."),
         L("4. Cocher « Participer ». Le nom de l'espace et ses dépôts viennent du bus : rien d'autre à taper.")]
            .joined(separator: "\n")
    }

    static func checkDetail(_ c: TeamAccessCheck) -> String {
        var parts: [String] = []
        if let ms = c.latencyMs { parts.append(L(format: "%lld ms", ms)) }
        if let h = c.ttlHours { parts.append(L(format: "entrées gardées %lld h", Int(h.rounded()))) }
        if let n = c.history { parts.append(L(format: "historique %lld", n)) }
        if !c.cleaned && c.write { parts.append(L("clé d'essai non effacée")) }
        return parts.joined(separator: " · ")
    }

    static func stateLabel(_ s: String) -> String {
        switch s {
        case "desactive": return L("désactivé")
        case "sans_bus": return L("aucun bus d'équipe actif")
        case "seau_absent": return L("seau absent du bus")
        case "injoignable": return L("bus injoignable")
        case "actif": return L("actif")
        default: return s
        }
    }

    /// Nom montré d'un bus : l'équipe pour un bus de l'espace.
    func label(_ bus: String?) -> String { bus.flatMap { busLabels[$0] } ?? bus ?? "" }

    static func defaultName(_ bus: String?) -> String {
        guard let b = bus, !b.isEmpty, b != "local" else { return L("Équipe") }
        return b.prefix(1).uppercased() + b.dropFirst()
    }

    // MARK: Actions

    func openBus() {
        model.pane = .fils
        AppActivation.bringToFront(openWindow)
    }

    func load() {
        Task {
            guard let raw = try? await model.client.call("team.space"), let v = try? raw.decode(TeamSpaceView.self) else {
                message = L("Le démon ne répond pas : espace d'équipe illisible pour l'instant.")
                return
            }
            let st = try? await model.client.call("team.status")
            loaded = false
            view = v
            enabled = v.me.enabled
            name = v.me.name
            localRules = v.me.localRules
            buses = st?["buses"]?.stringArray ?? []
            busLabels = (st?["bus_labels"]?.objectValue ?? [:]).compactMapValues(\.stringValue)
            bus = st?["settings"]?["bus"]?.stringValue ?? ""
            // Brouillon de création : le nom du bus, et les ajouts de ce Mac (d'avant les espaces) comme règles de départ.
            if !drafted, v.state == "seau_absent" || v.state == "sans_espace" {
                // Équipe de l'espace : son nom (« Essai (espace) » → « Essai »).
                draftName = v.bus.flatMap { busLabels[$0] }.map { $0.replacingOccurrences(of: " (espace)", with: "") } ?? Self.defaultName(v.bus)
                draftRules = v.me.localRules
                drafted = true
            }
            try? await Task.sleep(for: .milliseconds(50))
            loaded = true
            if known.isEmpty, let k = try? await model.client.call("team.repos.known") { known = k["repos"]?.stringArray ?? [] }
        }
    }

    func save(_ p: [String: JSONValue]) {
        Task {
            if await model.act("team.set", p, onRefused: { message = $0 }) != nil {
                model.refreshTeam()
                try? await Task.sleep(for: .seconds(1))
                load()
            }
        }
    }

    func create() {
        busy = true
        message = nil
        Task {
            let r = await model.act("team.space.create", ["name": .string(draftName), "repos": .array(draftRules.map { .string($0) })],
                                    onRefused: { message = $0 })
            busy = false
            if r != nil {
                message = enabled ? L(format: "Espace « %@ » créé.", draftName)
                                  : L(format: "Espace « %@ » créé. Coche « Participer » pour y publier tes cartes.", draftName)
            }
            load()
        }
    }

    func acceptRules() {
        busy = true
        message = nil
        Task {
            _ = await model.act("team.space.accept", [:], onRefused: { message = $0 })
            busy = false
            load()
        }
    }

    func update(_ s: TeamSpace) {
        busy = true
        message = nil
        Task {
            let r = await model.act("team.space.update", ["name": .string(draftName), "repos": .array(draftRules.map { .string($0) }),
                                                          "edition": .int(Int64(s.edition))], onRefused: { message = $0 })
            busy = false
            if r != nil { message = L("Espace modifié pour toute l'équipe.") }
            editing = false
            load()
        }
    }

    func runCheck() {
        checking = true
        check = nil
        checkError = nil
        Task {
            let r = await model.act("team.space.check", [:], onRefused: { checkError = $0 })
            check = try? r?.decode(TeamAccessCheck.self)
            checking = false
        }
    }

    func addLocalRule() {
        guard let n = TeamRules.normalize(newLocalRule) else { message = L("Règle illisible : hôte/groupe ou URL de dépôt attendu."); return }
        newLocalRule = ""
        if !localRules.contains(n) { setLocalRules(localRules + [n]) }
    }

    func setLocalRules(_ list: [String]) {
        localRules = list
        save(["repos": .array(list.map { .string($0) })])
    }
}

/// Règles de dépôts d'un espace : celles retenues, une saisie libre, et les groupes des sessions récentes de
/// l'utilisateur à cocher (avec le nombre de ses dépôts dans chacun). Cocher un groupe remplace les règles qu'il couvre.
struct TeamRulesEditor: View {
    @Binding var rules: [String]
    let known: [String]
    @State private var newRule = ""
    @State private var error: String?

    var proposals: [TeamRules.Proposal] { TeamRules.proposals(known) }
    var hosts: [String] {
        var out: [String] = []
        for p in proposals where !out.contains(p.host) { out.append(p.host) }
        return out
    }

    var body: some View {
        if rules.isEmpty {
            Text(L("Aucune règle pour l'instant : coche un groupe ci-dessous, ou saisis une règle."))
                .font(Typo.secondary).foregroundStyle(.secondary)
        }
        ForEach(rules, id: \.self) { r in
            HStack {
                Text(r).font(Typo.mono)
                let n = known.filter { TeamRules.matches($0, rule: r) }.count
                if n > 0 {
                    Text(n == 1 ? L("1 dépôt de tes sessions") : L(format: "%lld dépôts de tes sessions", n))
                        .font(Typo.secondary).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("Retirer")) { rules.removeAll { $0 == r } }.buttonStyle(.link)
            }
        }
        HStack {
            TextField(L("Règle"), text: $newRule, prompt: Text(L("gitlab.com/groupe")))
                .onSubmit { add() }
            Button(L("Ajouter")) { add() }.disabled(newRule.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        if let error { Text(error).font(Typo.secondary).foregroundStyle(.orange) }
        if !proposals.isEmpty {
            Text(L("Groupes de tes sessions récentes")).font(Typo.secondary.weight(.semibold))
            ForEach(hosts, id: \.self) { host in
                Text(host).font(Typo.secondary).foregroundStyle(.secondary)
                ForEach(proposals.filter { $0.host == host }) { p in
                    Toggle(isOn: binding(p.rule)) {
                        HStack(spacing: 8) {
                            Text(p.path).font(Typo.mono)
                            Text(p.repos.count == 1 ? L("1 dépôt") : L(format: "%lld dépôts", p.repos.count))
                                .font(Typo.secondary).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.leading, CGFloat(p.depth - 1) * 18)
                    .disabled(coveredByAnother(p.rule))
                    .help(p.repos.joined(separator: "\n"))
                }
            }
        }
        Text(L("Un groupe suit tous ses dépôts, sous-groupes compris ; une URL ne suit que ce dépôt. Seulement les dépôts de l'équipe, jamais les projets perso."))
            .font(Typo.secondary).foregroundStyle(.secondary)
    }

    /// Coché : la règle, ou une règle plus large qui la couvre. Cocher un groupe retire les règles qu'il couvre.
    func binding(_ rule: String) -> Binding<Bool> {
        Binding(get: { rules.contains(rule) || coveredByAnother(rule) }, set: { on in
            if on {
                rules.removeAll { TeamRules.matches($0, rule: rule) }
                rules.append(rule)
            } else {
                rules.removeAll { $0 == rule }
            }
        })
    }

    func coveredByAnother(_ rule: String) -> Bool { rules.contains { $0 != rule && TeamRules.matches(rule, rule: $0) } }

    func add() {
        guard let n = TeamRules.normalize(newRule) else { error = L("Règle illisible : hôte/groupe ou URL de dépôt attendu."); return }
        error = nil
        newRule = ""
        if !rules.contains(where: { $0.lowercased() == n.lowercased() }) { rules.append(n) }
    }
}

/// Nom du seau par défaut, côté app (l'app ne dépend pas d'AgtBus).
enum TeamServiceInfo {
    static let defaultBucket = "agco-equipe"
}

/// Vue Outils : bilan des rapprochements de la semaine, avec l'avis de l'utilisateur sur chaque paire.
struct TeamReportSection: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @State private var report: TeamReport?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Équipe : même sujet").font(Typo.section).foregroundStyle(theme.muted)
            if let r = report, r.pairs > 0 {
                Text(L(format: "%lld paires sur 7 jours : %@. Avis : %lld vrais doublons, %lld faux.", r.pairs,
                       TeamReport.kindOrder.compactMap { k in r.byKind[k].map { "\(Self.kindLabel(k)) \($0)" } }.joined(separator: ", "),
                       r.verdicts["vrai"] ?? 0, r.verdicts["faux"] ?? 0))
                    .font(Typo.secondary).foregroundStyle(theme.text)
                ForEach(r.items.prefix(30)) { i in row(i) }
            } else {
                Text(model.teamEnabled ? "Aucun rapprochement cette semaine." : "Désactivé : Réglages › Équipe.")
                    .font(Typo.secondary).foregroundStyle(theme.muted)
            }
        }
        .onAppear { load() }
    }

    func row(_ i: TeamReport.Item) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Chip(text: Self.kindLabel(i.kind))
                Text(i.myTitle ?? L("(sans titre)")).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text).lineLimit(1)
                Text("↔").foregroundStyle(theme.muted)
                Text(L(format: "%@ : %@", i.otherName ?? i.otherPerson, i.otherTitle ?? L("(sans titre)"))).font(Typo.body).foregroundStyle(theme.text).lineLimit(1)
                Spacer()
                Button("Vrai doublon") { verdict(i, i.verdict == "vrai" ? "aucun" : "vrai") }
                    .buttonStyle(.link).font(Typo.secondary).fontWeight(i.verdict == "vrai" ? .bold : .regular)
                Button("Pas le même sujet") { verdict(i, i.verdict == "faux" ? "aucun" : "faux") }
                    .buttonStyle(.link).font(Typo.secondary).fontWeight(i.verdict == "faux" ? .bold : .regular)
            }
            if let e = i.evidence, !e.isEmpty {
                Text(e).font(Typo.monoSmall).foregroundStyle(theme.muted).lineLimit(2).textSelection(.enabled)
            }
            Text(L(format: "%@ · vu %@", i.repo ?? "", Format.ago(i.lastSeen))).font(Typo.secondary).foregroundStyle(theme.muted)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(theme.panel))
        .accessibilityElement(children: .combine)
    }

    static func kindLabel(_ k: String) -> String {
        switch k {
        case "ticket": return L("ticket")
        case "branche": return L("branche")
        case "fichiers": return L("fichiers")
        case "mots": return L("mots")
        default: return k
        }
    }

    func load() {
        guard let db = model.openDB() else { return }
        Task {
            report = try? await db.read { try TeamReport.load($0, days: 7) }
        }
    }

    func verdict(_ i: TeamReport.Item, _ v: String) {
        Task {
            _ = await model.act("team.verdict", ["id": .int(i.id), "verdict": .string(v)])
            load()
        }
    }
}
