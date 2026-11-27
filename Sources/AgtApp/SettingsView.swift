import AgtCore
import AgtQuota
import GRDB
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

/// Volets des Réglages, rangés par thème dans une barre latérale, comme Réglages Système. Neuf onglets dans une
/// fenêtre de 640 points débordaient et ne disaient pas ce qui va ensemble. La clé enregistrée (`settingsTab`)
/// reste celle des anciens onglets, et les noms ceux que citent le README et la doc (« Réglages › Profils »).
enum SettingsPane: String, CaseIterable, Identifiable {
    case apparence, profils, hibernation, terminal, notifications, llm, projets, destinations, espace, equipe, demon, misesajour
    var id: String { rawValue }

    enum Group: CaseIterable {
        case general, sessions, analyses, collaboration, systeme
        var title: LocalizedStringKey? {
            switch self {
            case .general: nil
            case .sessions: "Sessions"
            case .analyses: "Analyses"
            case .collaboration: "Collaboration"
            case .systeme: "Système"
            }
        }
    }

    var group: Group {
        switch self {
        case .apparence, .profils: .general
        case .hibernation, .terminal, .notifications: .sessions
        case .llm, .projets, .destinations: .analyses
        case .espace, .equipe: .collaboration
        case .demon, .misesajour: .systeme
        }
    }

    var label: String {
        switch self {
        case .apparence: L("Apparence")
        case .profils: L("Profils")
        case .hibernation: L("Hibernation")
        case .terminal: L("Terminal")
        case .notifications: L("Notifications")
        case .llm: L("Moteur LLM")
        case .projets: L("Projets")
        case .destinations: L("Destinations")
        case .espace: L("Espace")
        case .equipe: L("Équipe")
        case .demon: L("Démon")
        case .misesajour: L("Mises à jour")
        }
    }

    var symbol: String {
        switch self {
        case .apparence: "paintpalette.fill"
        case .profils: "person.2.fill"
        case .hibernation: "moon.zzz.fill"
        case .terminal: "terminal.fill"
        case .notifications: "bell.badge.fill"
        case .llm: "sparkles"
        case .projets: "folder.fill"
        case .destinations: "paperplane.fill"
        case .espace: "cloud.fill"
        case .equipe: "person.3.fill"
        case .demon: "gearshape.2.fill"
        case .misesajour: "arrow.down.circle.fill"
        }
    }

    /// Couleur de la tuile : fixe, comme dans Réglages Système, quel que soit le thème.
    var tint: Color {
        switch self {
        case .apparence: .indigo
        case .profils: .blue
        case .hibernation: .purple
        case .terminal: Color(white: 0.28)
        case .notifications: .red
        case .llm: .orange
        case .projets: .teal
        case .destinations: .pink
        case .espace: .cyan
        case .equipe: .green
        case .demon: .gray
        case .misesajour: .mint
        }
    }

    /// Ce que la recherche de la barre latérale trouve dans ce volet, en français et en anglais.
    var keywords: String {
        switch self {
        case .apparence: "thème graphite braise clair sombre système densité liste barre des menus icône raccourci global theme dark light density menu bar hotkey shortcut"
        case .profils: "compte claude profil dossier libellé statusline jeton relevé quotas fonction shell zshrc partager configuration ajouter nouvelles sessions account profile token share"
        case .hibernation: "veille endormir mémoire budget pression ram inactivité récentes réactivité observer sleep memory pressure idle"
        case .terminal: "iterm iterm2 terminal onglet fenêtre autorisation automatisation applescript tab window permission"
        case .notifications: "notification bannière hook hooks permission tour fini inactivité doublon settings.json claude code alert banner turn idle duplicate"
        case .llm: "fournisseur clé api openrouter anthropic openai claude -p routage chaîne modèle journal titre plafond tâche de fond provider key routing model"
        case .projets: "projet fournisseurs autorisés restriction client project providers"
        case .destinations: "obsidian notion envoi rétrospective note coffre jeton destination export"
        case .espace: "serveur e-mail code équipe invitation empreinte clé de secours kit appareil mac compte server invite fingerprint"
        case .equipe: "même sujet cartes bus participer membres dépôts collègue team cards members"
        case .demon: "démon daemon index réindexer diagnostic signature base version schéma fonctions avancées anciens outils erreurs transcript reindex"
        case .misesajour: "mise à jour version build sparkle télécharger installer automatique nouvelle version flux update download install automatic feed"
        }
    }

    /// Tous les mots tapés se trouvent dans le nom ou les mots du volet, sans tenir compte des accents ni de la casse.
    func matches(_ query: String) -> Bool {
        let fold = { (s: String) in s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
        let hay = fold(label + " " + keywords)
        return fold(query).split(separator: " ").allSatisfy { hay.contains($0) }
    }
}

/// Réglages (document UX §4.8) : barre latérale de volets groupés, avec recherche, et le volet choisi à droite.
struct SettingsView: View {
    @AppStorage("settingsTab") private var tab = SettingsPane.apparence.rawValue
    @State private var query = ""

    var pane: SettingsPane { SettingsPane(rawValue: tab) ?? .apparence }
    var found: [SettingsPane] { query.isEmpty ? SettingsPane.allCases : SettingsPane.allCases.filter { $0.matches(query) } }

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { pane }, set: { if let p = $0 { tab = p.rawValue } })) {
                ForEach(SettingsPane.Group.allCases, id: \.self) { g in
                    let panes = found.filter { $0.group == g }
                    if !panes.isEmpty {
                        Section {
                            ForEach(panes) { SettingsSidebarRow(pane: $0).tag($0) }
                        } header: {
                            if let t = g.title { Text(t) }
                        }
                    }
                }
                if found.isEmpty {
                    Text("Aucun réglage ne correspond.").font(Typo.secondary).foregroundStyle(.secondary)
                }
            }
            .searchable(text: $query, placement: .sidebar, prompt: Text("Rechercher"))
            // La recherche montre tout de suite le premier volet trouvé, comme Réglages Système.
            .onChange(of: query) { _, _ in
                if !query.isEmpty, !found.contains(pane), let first = found.first { tab = first.rawValue }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
            .toolbar(removing: .sidebarToggle)
            .background(SidebarLock())
        } detail: {
            detail(pane)
                .navigationTitle(pane.label)
        }
        .frame(minWidth: 780, idealWidth: 860, maxWidth: 1240, minHeight: 480, idealHeight: 660)
    }

    @ViewBuilder func detail(_ p: SettingsPane) -> some View {
        switch p {
        case .apparence: AppearanceSettings()
        case .profils: ProfilesSettings()
        case .hibernation: HibernationSettings()
        case .terminal: TerminalSettings()
        case .notifications: NotificationSettings()
        case .llm: LLMSettings()
        case .projets: ProjectsSettings()
        case .destinations: DestinationsSettings()
        case .espace: EspaceSettingsView()
        case .equipe: TeamSettingsView()
        case .demon: DaemonSettings()
        case .misesajour: UpdateSettings()
        }
    }
}

/// Garde la barre latérale des Réglages ouverte. La scène Settings n'a pas de barre d'outils, donc pas de bouton
/// pour la rouvrir si on la repliait en tirant le séparateur : `toolbar(removing: .sidebarToggle)` laisse le repli
/// permis (mesuré sur macOS 15). On le coupe sur le contrôleur AppKit qui porte le `NavigationSplitView`.
private struct SidebarLock: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.lock() }
        }

        func lock() {
            var r: NSResponder? = self
            while let n = r {
                if let split = n as? NSSplitViewController { split.splitViewItems.first?.canCollapse = false; return }
                r = n.nextResponder
            }
            if let root = window?.contentViewController, let split = Self.find(root) { split.splitViewItems.first?.canCollapse = false }
        }

        static func find(_ vc: NSViewController) -> NSSplitViewController? {
            if let s = vc as? NSSplitViewController { return s }
            for c in vc.children { if let s = find(c) { return s } }
            return nil
        }
    }
}

/// Entrée de la barre latérale : le symbole blanc sur une tuile de couleur, puis le nom.
struct SettingsSidebarRow: View {
    let pane: SettingsPane
    var body: some View {
        Label {
            Text(pane.label)
        } icon: {
            Image(systemName: pane.symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(pane.tint.gradient, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityHidden(true)
        }
    }
}

/// Retour d'une action des Réglages : réussite ou échec.
struct SettingsMessage: Equatable {
    var text: String
    var failed = false
    static func ok(_ t: String) -> SettingsMessage { SettingsMessage(text: t) }
    static func failure(_ t: String) -> SettingsMessage { SettingsMessage(text: t, failed: true) }
}

/// Le retour d'une action s'affiche en bas du volet, là où l'œil le voit : écrit à la fin d'un formulaire long,
/// il tombait hors de vue de l'action qui l'avait produit.
struct SettingsToast: ViewModifier {
    @Environment(\.theme) private var theme
    @Binding var message: SettingsMessage?

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let m = message {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: m.failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(m.failed ? theme.bad : theme.ok).accessibilityHidden(true)
                        Text(m.text).font(Typo.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        Spacer(minLength: 4)
                        Button { message = nil } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
                            .buttonStyle(.borderless).help("Fermer").accessibilityLabel("Fermer")
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .frame(maxWidth: 560)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(m.failed ? theme.bad.opacity(0.5) : theme.line))
                    .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
                    .padding(14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .accessibilityElement(children: .combine)
                    // Une réussite s'efface seule ; un échec reste jusqu'à ce qu'on le ferme.
                    .task(id: m) {
                        guard !m.failed else { return }
                        try? await Task.sleep(for: .seconds(6))
                        if message == m { message = nil }
                    }
                }
            }
            .animation(.snappy(duration: 0.25), value: message)
    }
}

extension View {
    func settingsToast(_ message: Binding<SettingsMessage?>) -> some View { modifier(SettingsToast(message: message)) }
}

/// Aide sous une section des Réglages. Sur macOS, le pied d'une section groupée est aligné à droite (la place des
/// boutons) et en texte courant : l'aide passe à gauche, en petit et en gris, comme dans Réglages Système.
struct SettingsNote<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        content()
            .font(Typo.secondary).foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Titre d'une section des Réglages suivi d'une phrase qui dit à quoi sert la section.
struct SectionHeading: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    init(_ title: LocalizedStringKey, _ subtitle: LocalizedStringKey) { self.title = title; self.subtitle = subtitle }
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(subtitle).font(Typo.secondary).fontWeight(.regular).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct AppearanceSettings: View {
    @AppStorage("theme") private var themeChoice = ThemeChoice.graphite.rawValue
    @AppStorage("darkTheme") private var darkTheme = ThemeChoice.graphite.rawValue
    @AppStorage("density") private var density = "compacte"
    @AppStorage("menuBarExtra") private var menuBar = true
    @AppStorage("globalHotKey") private var hotKey = true

    var body: some View {
        Form {
            Section {
                ThemePicker(selection: $themeChoice, darkTheme: darkTheme)
                if themeChoice == ThemeChoice.systeme.rawValue {
                    Picker("Thème sombre", selection: $darkTheme) {
                        ForEach(ThemeChoice.allCases.filter { $0 != .systeme && $0 != .clair }) { Text($0.label).tag($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                }
            } header: {
                Text("Thème")
            } footer: {
                SettingsNote {
                    if themeChoice == ThemeChoice.systeme.rawValue {
                        Text("Système suit l'apparence de macOS : Clair quand elle est claire, le thème sombre choisi quand elle est sombre.")
                    }
                }
            }
            Section("Liste des sessions") {
                Picker("Densité", selection: $density) {
                    Text("Compacte").tag("compacte"); Text("Confortable").tag("confortable")
                }
                .pickerStyle(.segmented)
            }
            Section {
                Toggle("Icône dans la barre des menus", isOn: $menuBar)
                Toggle("Raccourci global ⌃⌥Espace", isOn: $hotKey)
                    .onChange(of: hotKey) { _, on in HotKey.shared.setEnabled(on) }
            } header: {
                Text("Accès rapide")
            } footer: {
                SettingsNote {
                    Text("Le raccourci global met Agent Companion au premier plan, le champ de filtre prêt.")
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Choix du thème par aperçus : une fenêtre miniature dessinée avec les jetons de chaque thème. « Système » montre
/// le thème clair et le thème sombre choisi, coupés en biais.
struct ThemePicker: View {
    @Binding var selection: String
    let darkTheme: String

    var body: some View {
        HStack(spacing: 14) {
            ForEach(ThemeChoice.allCases) { c in
                let on = selection == c.rawValue
                Button { selection = c.rawValue } label: {
                    VStack(spacing: 6) {
                        preview(c)
                            .frame(width: 108, height: 70)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(on ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: on ? 2.5 : 1))
                            .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
                        Text(c.label).font(Typo.secondary.weight(on ? .semibold : .regular))
                            .foregroundStyle(on ? .primary : .secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L(format: "Thème %@", c.label))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    @ViewBuilder func preview(_ c: ThemeChoice) -> some View {
        switch c {
        case .systeme:
            ZStack {
                MiniWindow(theme: .clair)
                MiniWindow(theme: darkTheme == ThemeChoice.braise.rawValue ? .braise : .graphite)
                    .mask(DiagonalHalf())
            }
        case .graphite: MiniWindow(theme: .graphite)
        case .braise: MiniWindow(theme: .braise)
        case .clair: MiniWindow(theme: .clair)
        }
    }
}

/// Fenêtre miniature : barre latérale, lignes de liste, une carte avec son bouton d'action.
private struct MiniWindow: View {
    let theme: Theme
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(0..<4, id: \.self) { i in
                    Capsule().fill(i == 0 ? theme.accent : theme.muted.opacity(0.55)).frame(width: i == 0 ? 18 : 14, height: 3)
                }
                Spacer()
            }
            .padding(.top, 10).padding(.leading, 6)
            .frame(width: 30, alignment: .leading)
            .frame(maxHeight: .infinity)
            .background(theme.side)
            VStack(alignment: .leading, spacing: 5) {
                ForEach(0..<3, id: \.self) { i in
                    HStack(spacing: 3) {
                        Circle().fill(i == 1 ? theme.warn : theme.ok).frame(width: 4, height: 4)
                        Capsule().fill(theme.text.opacity(0.75)).frame(width: i == 1 ? 26 : 34, height: 3)
                    }
                }
                RoundedRectangle(cornerRadius: 3).fill(theme.panel)
                    .overlay(alignment: .bottomTrailing) {
                        Capsule().fill(theme.accent).frame(width: 16, height: 5).padding(4)
                    }
                    .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(theme.line))
            }
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(theme.bg)
        }
    }
}

/// Moitié inférieure droite d'un rectangle, coupée en diagonale.
private struct DiagonalHalf: Shape {
    func path(in r: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: r.maxX, y: r.minY))
            p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
            p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
            p.closeSubpath()
        }
    }
}

/// Réglages › Profils : les comptes suivis d'abord, chacun sous son nom (le chemin du dossier en second), puis
/// l'ajout d'un compte (une feuille), les dossiers non suivis regroupés, et le relevé des quotas.
struct ProfilesSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var labels: [Int64: String] = [:]
    @State private var pinned: Int64? = nil
    @State private var shellInstalled = false
    @State private var message: SettingsMessage?
    @State private var direct = false
    /// Notification « compte de nouveau disponible » (`quota.recovery.enabled`, activée par défaut).
    @State private var recovery = true
    @State private var shellConflict: String?
    @State private var addingAccount = false

    private var rc: String { ShellHook.rcFile(home: NSHomeDirectory()) }
    private var agco: String { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/agco").path }
    private var claudeProfiles: [ProfileRow] { model.profiles.filter { $0.agent == "claude-code" } }

    private func load() {
        shellInstalled = ShellHook.installed(rc: rc)
        shellConflict = ShellHook.conflict(rc: rc)
        let v = (try? model.openDB()?.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key='profiles.pinned'") }) ?? nil
        pinned = v.flatMap { Int64($0) }
        direct = model.quotaCards.first?.direct ?? false
        let r = (try? model.openDB()?.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key='quota.recovery.enabled'") }) ?? nil
        recovery = r != "false"
    }

    private func follow(_ p: ProfileRow) -> Binding<Bool> {
        Binding(get: { p.enabled }, set: { on in
            UserDefaults.standard.set(true, forKey: "profilesChosen")
            Task { await model.act("profiles.set", ["id": .int(p.id), "enabled": .bool(on)], onRefused: { message = .failure($0) }) }
        })
    }

    /// Spec multi-comptes : profil des nouvelles sessions et fonction claude du shell.
    private var newSessions: some View {
        Section("Nouvelles sessions") {
            Picker("Profil utilisé", selection: Binding(get: { pinned ?? -1 }, set: { v in
                pinned = v < 0 ? nil : v
                Task { await model.act("profiles.pin", v < 0 ? [:] : ["id": .int(v)], onRefused: { message = .failure($0) }) }
            })) {
                Text("Automatique : le plus de marge").tag(Int64(-1))
                ForEach(claudeProfiles.filter(\.enabled), id: \.id) { p in Text(p.displayLabel).tag(p.id) }
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Fonction claude du shell")
                    Text(shellInstalled ? "Installée dans \(Format.path(rc)) : claude part sur ce profil, sauf si CLAUDE_CONFIG_DIR est déjà posé."
                                        : "Fait partir claude sur ce profil. Ajoute un bloc à \(Format.path(rc)), retiré d'un clic.")
                        .font(Typo.secondary).foregroundStyle(.secondary)
                    if !shellInstalled, let line = shellConflict {
                        Label("\((rc as NSString).lastPathComponent) définit déjà sa propre commande claude (« \(line) ») : l'installer la remplacerait.",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(Typo.secondary).foregroundStyle(.orange)
                    }
                }
                Spacer()
                Button(shellInstalled ? "Retirer" : "Installer") {
                    do {
                        if shellInstalled { try ShellHook.uninstall(rc: rc) } else { try ShellHook.install(rc: rc, agco: agco) }
                        message = .ok(shellInstalled ? L("Fonction retirée. Les terminaux déjà ouverts la gardent jusqu'à leur fermeture.")
                                                     : L("Fonction installée : elle vaut pour les nouveaux terminaux."))
                    } catch { message = .failure(L(format: "Échec : %@", "\(error)")) }
                    load()
                }
                .disabled(!shellInstalled && shellConflict != nil)
            }
        }
    }

    /// Un compte suivi : son nom en titre, son offre et son dossier à côté, puis ses réglages.
    private func trackedSection(_ p: ProfileRow) -> some View {
        let card = model.quotaCards.first(where: { $0.profileID == p.id })
        return Section {
            Toggle("Suivre ce profil", isOn: follow(p))
            TextField("Libellé", text: Binding(get: { labels[p.id] ?? p.label ?? "" }, set: { labels[p.id] = $0 }),
                      prompt: Text((p.configDir as NSString).lastPathComponent))
                .onSubmit {
                    let l = labels[p.id] ?? ""
                    Task {
                        if await model.act("profiles.set", ["id": .int(p.id), "label": .string(l)], onRefused: { message = .failure($0) }) != nil {
                            message = .ok(L("Libellé enregistré."))
                        }
                    }
                }
            if let line = card?.accountLine {
                LabeledContent("Compte", value: line)
            } else if p.agent == "claude-code" && p.accountUUID == nil {
                LabeledContent("Compte") { Text("Aucun compte connecté dans ce dossier").foregroundStyle(.secondary) }
            }
            if let card { StatuslineRow(card: card) }
            LabeledContent("Configuration") { shareMenu(p) }
        } header: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(p.displayLabel)
                if let plan = card?.plan { Text("Claude \(plan)").font(Typo.secondary).foregroundStyle(.secondary) }
                Spacer()
                Text(Format.path(p.configDir)).font(Typo.monoSmall).fontWeight(.regular).foregroundStyle(.secondary)
                    .textSelection(.enabled).help(p.configDir)
            }
        }
    }

    var body: some View {
        let tracked = model.profiles.filter(\.enabled)
        let others = model.profiles.filter { !$0.enabled }
        Form {
            if model.profiles.isEmpty {
                Section {
                    Text("Aucun profil Claude Code détecté. Le démon cherche ~/.claude, ~/.claude-* et les CLAUDE_CONFIG_DIR des sessions vues.")
                }
            }
            if !UserDefaults.standard.bool(forKey: "profilesChosen") && model.profiles.count > 1 {
                Section {
                    Label("Premier lancement : choisis plus bas les profils à suivre. Les autres restent ignorés, sans rien lire.", systemImage: "hand.point.down")
                }
            }
            newSessions
            ForEach(tracked, id: \.id) { trackedSection($0) }
            Section {
                Button { addingAccount = true } label: { Label("Ajouter un compte Claude…", systemImage: "plus.circle") }
                    .buttonStyle(.borderless)
            } footer: {
                SettingsNote {
                    Text("Crée un dossier ~/.claude-<nom>, y partage la configuration d'un profil existant, puis ouvre un onglet du terminal pour s'y connecter avec l'autre compte.")
                }
            }
            if !others.isEmpty {
                Section {
                    ForEach(others, id: \.id) { p in
                        Toggle(isOn: follow(p)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.displayLabel)
                                Text("\(Format.path(p.configDir)) · \(p.accountEmail ?? L("aucun compte connecté"))")
                                    .font(Typo.secondary).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Autres dossiers, non suivis")
                } footer: {
                    SettingsNote {
                        Text("Un dossier non suivi n'est jamais lu : ni ses sessions, ni ses quotas.")
                    }
                }
            }
            Section {
                Toggle("Relevé direct par le jeton de Claude Code", isOn: Binding(get: { direct }, set: { on in
                    direct = on
                    Task { await model.act("quota.direct", ["enabled": .bool(on)], onRefused: { message = .failure($0) }); model.refreshQuotas() }
                }))
                Toggle("Prévenir quand un compte épuisé redevient disponible", isOn: Binding(get: { recovery }, set: { on in
                    recovery = on
                    Task { await model.act("settings.set", ["key": "quota.recovery.enabled", "value": .bool(on)], onRefused: { message = .failure($0) }) }
                }))
                .help("Une notification à la réinitialisation d'une limite atteinte. Aucune session n'est basculée seule vers un autre compte.")
            } header: {
                Text("Relevé des quotas")
            } footer: {
                SettingsNote {
                    Text("Toutes les 5 minutes, avec le jeton de Claude Code. Coupé, les quotas arrivent par la statusline, à chaque réponse.")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: load)
        .sheet(isPresented: $addingAccount) {
            AddAccountSheet(profiles: claudeProfiles) { message = $0 }
        }
        .settingsToast($message)
    }

    /// Partage vers `p` de la configuration d'un autre profil (spec multi-comptes, étape 3).
    private func shareMenu(_ p: ProfileRow) -> some View {
        Menu("Partager depuis…") {
            ForEach(claudeProfiles.filter { $0.id != p.id }, id: \.id) { src in
                Button(src.displayLabel) {
                    Task {
                        if let r = await model.act("profiles.share", ["from": .int(src.id), "to": .int(p.id)], onRefused: { message = .failure($0) }) {
                            let linked = r["report"]?["linked"]?.stringArray ?? []
                            let mcp = r["report"]?["mcp_added"]?.stringArray ?? []
                            message = .ok("\(src.displayLabel) → \(p.displayLabel) : \(linked.isEmpty ? L("rien de nouveau à lier") : L(format: "liés : %@", linked.joined(separator: ", ")))"
                                + (mcp.isEmpty ? "" : " · " + L(format: "MCP ajoutés : %@", mcp.joined(separator: ", ")))
                                + (r["mcp_skipped"]?.stringValue.map { " · \($0)" } ?? ""))
                        }
                    }
                }
            }
        }
        .fixedSize()
    }
}

/// Ajout d'un compte Claude (spec multi-comptes, étape 2) : un dossier `~/.claude-<nom>`, la configuration partagée
/// depuis un profil, puis un onglet du terminal pour s'y connecter. Rare : une feuille plutôt qu'un formulaire
/// toujours ouvert en tête des Réglages.
struct AddAccountSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let profiles: [ProfileRow]
    let done: (SettingsMessage) -> Void
    @State private var newName = ""
    @State private var shareFrom: Int64?
    @State private var refused: String?
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Ajouter un compte Claude").font(Typo.viewTitle)
                Text("Un dossier par compte : chacun garde sa connexion, la configuration est partagée.")
                    .font(Typo.secondary).foregroundStyle(.secondary)
            }
            .padding([.horizontal, .top], 20)
            Form {
                Section {
                    TextField("Nom (dossier ~/.claude-<nom>)", text: $newName, prompt: Text("travail"))
                    Picker("Partager la configuration de", selection: Binding(get: { shareFrom ?? -1 }, set: { shareFrom = $0 < 0 ? nil : $0 })) {
                        Text("Aucun profil").tag(Int64(-1))
                        ForEach(profiles, id: \.id) { p in Text(p.displayLabel).tag(p.id) }
                    }
                } footer: {
                    SettingsNote {
                        Text("Skills, agents, commandes, CLAUDE.md et mémoire des projets sont partagés par lien ; settings.json est copié ; les serveurs MCP manquants sont ajoutés. Rien n'est écrasé.")
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .frame(height: 190)
            HStack(spacing: 10) {
                if let refused {
                    Label(refused, systemImage: "exclamationmark.triangle.fill").font(Typo.secondary).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let preview = ProfileSetup.sanitize(newName) {
                    Text("~/.claude-\(preview)").font(Typo.mono).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Annuler", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(working ? "Création…" : "Créer et se connecter") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(ProfileSetup.sanitize(newName) == nil || working)
            }
            .padding(20)
        }
        .frame(width: 520)
        .onAppear { if shareFrom == nil { shareFrom = profiles.first(where: \.enabled)?.id } }
    }

    func create() {
        var params: [String: JSONValue] = ["name": .string(newName), "open": true]
        if let f = shareFrom { params["share_from"] = .int(f) }
        working = true
        refused = nil
        Task {
            if let r = await model.act("profiles.add", params, onRefused: { refused = $0 }) {
                done(.ok(L(format: "Profil %@ créé. Un onglet du terminal est ouvert : connecte-toi avec l'autre compte quand Claude Code le propose.", r["label"]?.stringValue ?? newName)))
                dismiss()
            }
            working = false
        }
    }
}

/// Second canal de quotas, installé seulement sur action explicite. Le relevé par jeton est la source de départ.
struct StatuslineRow: View {
    @EnvironmentObject var model: AppModel
    let card: QuotaCardData
    @State private var confirm = false
    @State private var result: String?

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Relevé de quotas par la statusline")
                Text(card.statusline
                     ? "Installé : la statusline d'origine s'affiche toujours, derrière le relevé."
                     : "Second canal, si le relevé par jeton s'arrête. Ajoute un relais dans settings.json de ce profil, qui garde ta statusline (copie de sauvegarde gardée). Les quotas arrivent alors à chaque réponse de Claude Code.")
                    .font(Typo.secondary).foregroundStyle(.secondary)
                if let result { Text(result).font(Typo.secondary).foregroundStyle(.secondary) }
            }
            Spacer()
            Button(card.statusline ? "Retirer" : "Installer…") { confirm = true }
        }
        .confirmationDialog(card.statusline ? "Retirer le relevé et remettre la statusline d'origine ?" : "Installer le relevé par la statusline sur \(card.label) ?",
                            isPresented: $confirm) {
            Button(card.statusline ? "Retirer" : "Installer") {
                let on = !card.statusline
                Task {
                    if let r = await model.act("quota.statusline.install", ["profile": .int(card.profileID), "enabled": .bool(on)],
                                               onRefused: { result = L(format: "Échec : %@", $0) }) {
                        if on {
                            result = r["chained"]?.stringValue.map { L(format: "Enchaîné à : %@", $0) } ?? L("Aucune statusline d'origine.")
                        } else {
                            result = L("Statusline d'origine remise en place.")
                        }
                    }
                    model.refreshQuotas()
                }
            }
        } message: {
            Text("Fichier : \(card.configDir)/settings.json")
        }
    }
}

@MainActor
final class HibernationSettingsModel: ObservableObject {
    @Published var enabled = false
    @Published var observe = false
    @Published var idleHours = 24.0
    @Published var keepRecent = 5
    @Published var policy = "equilibre"
    @Published var adaptive = true
    @Published var sensitivity = "normale"
    @Published var floorMinutes = 30.0
    @Published var keepFloor = 3
    @Published var now: Snapshot?
    @Published var lastRun: String?
    @Published var message: SettingsMessage?
    @Published var loaded = false
    /// Valeurs lues sur le démon : un `onChange` déclenché par le chargement ne réécrit rien.
    private var server: [String: JSONValue] = [:]

    /// Un seul relevé du démon (`hibernation.preview`) pour toute la section « En ce moment » : pression, règles
    /// appliquées, budget et sessions à endormir viennent du même instant et ne peuvent pas se contredire.
    struct Snapshot: Equatable {
        struct Effect: Equatable {
            var hours: Double
            var keep: Int
            var budgetFactor: Double
            var intervalMinutes: Double
        }
        var pressure: Double
        var freePct: Int?
        var macosLevel: Int
        var applied: Effect
        var calm: Effect?
        var full: Effect?
        var budget: Int64?
        var total: Int64?
        var live: Int
        var toSleep: [String]
    }

    var memoryRule: Bool { policy != "heures" }
    var level: HibernationLevel { HibernationSettings.level(policy) }
    /// Délai d'inactivité au calme : celui du budget choisi, ou le délai fixe.
    var calmHours: Double { memoryRule ? level.minIdleHours : idleHours }
    var nominalBudget: Int64 { Int64(Double(ProcessInfo.processInfo.physicalMemory) * level.fraction) }

    func load(_ model: AppModel) {
        Task {
            guard let v = try? await model.client.call("settings.get") else { return }
            enabled = v["hibernation.enabled"]?.boolValue ?? true
            observe = v["hibernation.mode"]?.stringValue == "observe"
            idleHours = v["hibernation.idle_hours"]?.doubleValue ?? 24
            keepRecent = Int(v["hibernation.keep_recent"]?.intValue ?? 5)
            policy = v["hibernation.policy"]?.stringValue ?? "equilibre"
            adaptive = v["hibernation.adaptive"]?.boolValue ?? true
            sensitivity = v["hibernation.sensitivity"]?.stringValue ?? "normale"
            floorMinutes = v["hibernation.floor_minutes"]?.doubleValue ?? 30
            keepFloor = Int(v["hibernation.keep_floor"]?.intValue ?? 3)
            server = ["enabled": .bool(enabled), "mode": .string(observe ? "observe" : "act"), "idle_hours": .double(idleHours),
                      "keep_recent": .int(Int64(keepRecent)), "policy": .string(policy), "adaptive": .bool(adaptive),
                      "sensitivity": .string(sensitivity), "floor_minutes": .double(floorMinutes), "keep_floor": .int(Int64(keepFloor))]
            if let lr = v["hibernation.last_run"], lr != .null {
                let date = Format.date(lr["at"]?.intValue)
                lastRun = lr["mode"]?.stringValue == "observe"
                    ? L(format: "Dernière passe : %@, %lld auraient été endormies (bilan : agco hibernate --report)", date,
                        Int64((lr["candidates"]?.arrayValue ?? []).filter { $0["reason"] == nil || $0["reason"] == .null }.count))
                    : L(format: "Dernière passe : %@, %lld endormies", date, Int64((lr["slept"]?.stringArray ?? []).count))
            }
            loaded = true
            await refresh(model)
        }
    }

    func set(_ model: AppModel, _ key: String, _ value: JSONValue) {
        guard loaded, server[key] != value else { return }
        server[key] = value
        Task {
            await model.act("settings.set", ["key": .string("hibernation.\(key)"), "value": value], onRefused: { self.message = .failure($0) })
            await refresh(model)
        }
    }

    func refresh(_ model: AppModel) async {
        var params: [String: JSONValue] = ["keep_recent": .int(Int64(keepRecent)), "policy": .string(policy)]
        if policy == "heures" { params["idle_hours"] = .double(idleHours) }
        guard let r = try? await model.client.call("hibernation.preview", .object(params)) else { return }
        func effect(_ v: JSONValue?) -> Snapshot.Effect? {
            guard let v, v != .null else { return nil }
            return .init(hours: v["thresholdHours"]?.doubleValue ?? 0, keep: Int(v["keepRecent"]?.intValue ?? 0),
                         budgetFactor: v["budgetFactor"]?.doubleValue ?? 1, intervalMinutes: v["intervalMinutes"]?.doubleValue ?? 10)
        }
        let candidates = r["candidates"]?.arrayValue ?? []
        now = Snapshot(
            pressure: r["pressure_index"]?.doubleValue ?? 0, freePct: r["free_pct"]?.intValue.map(Int.init),
            macosLevel: Int(r["macos_level"]?.intValue ?? 1),
            applied: .init(hours: r["threshold_h"]?.doubleValue ?? 0, keep: Int(r["keep_recent"]?.intValue ?? 0), budgetFactor: 1,
                           intervalMinutes: r["interval_min"]?.doubleValue ?? 10),
            calm: effect(r["calm"]), full: effect(r["full"]), budget: r["budget_bytes"]?.intValue, total: r["total_bytes"]?.intValue,
            live: candidates.count,
            toSleep: candidates.filter { $0["reason"]?.stringValue == nil }
                .map { "\($0["title"]?.stringValue ?? "?") · \(PressureTable.delay($0["idle_h"]?.doubleValue ?? 0)) · \(Format.bytes($0["rss_bytes"]?.intValue))" })
    }
}

/// Réglages › Hibernation, en quatre blocs : l'interrupteur, les règles, leur resserrement sous pression mémoire
/// (chaque règle au calme et sous pression maximale, côte à côte), et l'état en ce moment, tiré d'un seul relevé.
struct HibernationSettings: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var h = HibernationSettingsModel()

    enum Auto: Hashable { case off, observe, on }

    static func level(_ policy: String) -> HibernationLevel { HibernationLevel(rawValue: policy) ?? .equilibre }

    var auto: Binding<Auto> {
        Binding(get: { !h.enabled ? .off : h.observe ? .observe : .on },
                set: { a in
                    switch a {
                    case .off: h.enabled = false
                    case .observe: h.enabled = true; h.observe = true
                    case .on: h.enabled = true; h.observe = false
                    }
                })
    }

    static func autoCaption(_ a: Auto) -> String {
        switch a {
        case .off: L("Aucune session n'est endormie automatiquement.")
        case .observe: L("Les passes notent ce qu'elles endormiraient, sans rien endormir. Bilan : agco hibernate --report.")
        case .on: L("Les sessions inactives sont endormies pour libérer leur mémoire, selon les règles ci-dessous.")
        }
    }

    static func explain(_ policy: String) -> String {
        let l = level(policy)
        let min = PressureTable.delay(l.minIdleHours)
        guard let max = l.maxIdleHours else {
            return L(format: "Au-delà de ce budget, les sessions inactives depuis au moins %@ sont endormies, les plus inactives d'abord, jusqu'à revenir à 80 %% du budget. En dessous, rien n'est endormi.", min)
        }
        let maxText = max >= 24 ? (max == 24 ? L("1 jour") : L(format: "%lld jours", Int64(max / 24))) : PressureTable.delay(max)
        return L(format: "Au-delà de ce budget, les sessions inactives depuis au moins %@ sont endormies, les plus inactives d'abord, jusqu'à revenir à 80 %% du budget. En dessous, seules celles inactives depuis plus de %@ le sont.", min, maxText)
    }

    /// « 30 % de la RAM · 7,2 Go » ; les trois anciens réglages gardent leur nom devant.
    static func levelLabel(_ policy: String) -> String {
        let l = level(policy)
        let bytes = Format.bytes(Int64(Double(ProcessInfo.processInfo.physicalMemory) * l.fraction))
        let base = L(format: "%lld %% de la RAM · %@", Int64(l.percent), bytes)
        switch l.percent {
        case 15: return L("Économe") + " · " + base
        case 25: return L("Équilibré") + " · " + base
        case 40: return L("Large") + " · " + base
        default: return base
        }
    }

    static func explainSensitivity(_ s: String) -> String {
        let (calm, full): (Int64, Int64) = switch s { case "douce": (35, 10); case "forte": (65, 25); default: (50, 15) }
        return L(format: "La pression monte quand la mémoire libre selon macOS passe sous %lld %%, et atteint son maximum sous %lld %% (ou dès une alerte de macOS). Entre les deux, chaque règle glisse de sa valeur au calme vers sa valeur sous pression maximale.", calm, full)
    }

    static func keepLabel(_ n: Int) -> String {
        switch n {
        case 0: L("Ne protéger aucune session récente")
        case 1: L("Garder la session la plus récente")
        default: L(format: "Garder les %lld sessions les plus récentes", Int64(n))
        }
    }

    var body: some View {
        Form {
            Section {
                Picker("Mise en veille automatique", selection: auto) {
                    Text("Désactivée").tag(Auto.off)
                    Text("Observer").tag(Auto.observe)
                    Text("Activée").tag(Auto.on)
                }
                .pickerStyle(.segmented)
                Text(Self.autoCaption(auto.wrappedValue)).font(Typo.secondary).foregroundStyle(.secondary)
            }

            Section {
                Picker("Quand endormir", selection: Binding(
                    get: { h.memoryRule ? "memoire" : "heures" },
                    set: { h.policy = $0 == "heures" ? "heures" : HibernationLevel.equilibre.rawValue })) {
                    Text("Selon la mémoire").tag("memoire")
                    Text("Après un délai fixe").tag("heures")
                }
                .pickerStyle(.segmented)
                if h.memoryRule {
                    BudgetGauge(policy: $h.policy)
                    Text(Self.explain(h.policy)).font(Typo.secondary).foregroundStyle(.secondary)
                } else {
                    Stepper(L(format: "Après %@ d'inactivité", PressureTable.delay(h.idleHours)), value: $h.idleHours, in: 1...168)
                }
                Stepper(Self.keepLabel(h.keepRecent), value: $h.keepRecent, in: 0...30)
                Text("Jamais endormies non plus : les sessions épinglées, occupées, ou avec une commande en cours ou un réveil programmé.")
                    .font(Typo.secondary).foregroundStyle(.secondary)
            } header: {
                SectionHeading("Règles", "Ce qui décide, en temps normal, quelles sessions inactives sont endormies.")
            }
            .disabled(!h.enabled)

            Section {
                Toggle("Resserrer les règles quand la mémoire manque", isOn: $h.adaptive)
                if h.adaptive {
                    Picker("Réactivité", selection: $h.sensitivity) {
                        Text("Douce").tag("douce")
                        Text("Normale").tag("normale")
                        Text("Forte").tag("forte")
                    }
                    .pickerStyle(.segmented)
                    Text(Self.explainSensitivity(h.sensitivity)).font(Typo.secondary).foregroundStyle(.secondary)
                    PressureTable(h: h)
                } else {
                    Text("Les mêmes règles, quelle que soit la mémoire libre.").font(Typo.secondary).foregroundStyle(.secondary)
                }
            } header: {
                SectionHeading("Sous pression mémoire", "Quand le Mac manque de mémoire, les règles ci-dessus se durcissent : les sessions sont endormies plus tôt et en plus grand nombre.")
            }
            .disabled(!h.enabled)

            Section {
                if let n = h.now {
                    HibernationNow(n: n, h: h, auto: auto.wrappedValue)
                } else {
                    Text("Relevé en cours…").font(Typo.secondary).foregroundStyle(.secondary)
                }
                HStack {
                    if let lr = h.lastRun { Text(lr).font(Typo.secondary).foregroundStyle(.secondary) }
                    Spacer()
                    Button("Historique dans Performance") { model.pane = .performance }
                        .buttonStyle(.link)
                }
            } header: {
                SectionHeading("En ce moment", "Ce que ces réglages donnent à l'instant, avec la mémoire actuelle du Mac.")
            }
        }
        .formStyle(.grouped)
        .onChange(of: h.enabled) { _, v in h.set(model, "enabled", .bool(v)) }
        .onChange(of: h.observe) { _, v in h.set(model, "mode", .string(v ? "observe" : "act")) }
        .onChange(of: h.policy) { _, v in h.set(model, "policy", .string(v)) }
        .onChange(of: h.idleHours) { _, v in h.set(model, "idle_hours", .double(v)) }
        .onChange(of: h.keepRecent) { _, v in
            h.set(model, "keep_recent", .int(Int64(v)))
            if h.keepFloor > v { h.keepFloor = v }
        }
        .onChange(of: h.adaptive) { _, v in h.set(model, "adaptive", .bool(v)) }
        .onChange(of: h.sensitivity) { _, v in h.set(model, "sensitivity", .string(v)) }
        .onChange(of: h.floorMinutes) { _, v in h.set(model, "floor_minutes", .double(v)) }
        .onChange(of: h.keepFloor) { _, v in h.set(model, "keep_floor", .int(Int64(v))) }
        .onAppear { h.load(model) }
        // Le relevé suit la mesure du démon (un relevé de pression par minute, lissé sur 5 min) tant que la page est ouverte.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                await h.refresh(model)
            }
        }
        .settingsToast($h.message)
    }
}

/// Jauge du budget mémoire de l'hibernation : de 10 à 50 % de la RAM par crans de 5. Plus le budget est haut,
/// plus les sessions sont gardées longtemps ; les délais suivent `HibernationLevel`.
struct BudgetGauge: View {
    @Binding var policy: String
    @Environment(\.theme) private var theme

    private var percent: Double { Double(HibernationSettings.level(policy).percent) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Budget mémoire des sessions")
                Spacer()
                Text(HibernationSettings.levelLabel(policy)).foregroundStyle(theme.muted).monospacedDigit()
            }
            Slider(value: Binding(get: { percent }, set: { policy = HibernationLevel(percent: Int($0.rounded())).rawValue }),
                   in: 10...50, step: 5) {
                EmptyView()
            } minimumValueLabel: {
                Text("Économe").font(Typo.secondary)
            } maximumValueLabel: {
                Text("Large").font(Typo.secondary)
            }
            .labelsHidden()
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(HibernationSettings.levelLabel(policy))
    }
}

/// Chaque règle au calme et sous pression maximale, côte à côte. Les valeurs sous pression maximale du délai et
/// des sessions gardées se règlent ici ; le budget et la fréquence des passes suivent seuls.
struct PressureTable: View {
    @ObservedObject var h: HibernationSettingsModel

    static func delay(_ hours: Double) -> String {
        let m = Int64((hours * 60).rounded())
        if m < 60 { return L(format: "%lld min", m) }
        return m % 60 == 0 ? L(format: "%lld h", m / 60) : L(format: "%lld h %02lld", m / 60, m % 60)
    }

    static func every(_ minutes: Double) -> String { L(format: "toutes les %lld min", Int64(minutes.rounded())) }

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 10) {
            GridRow {
                Color.clear.frame(width: 1, height: 1)
                Text("Au calme").font(Typo.secondary).foregroundStyle(.secondary)
                Text("Pression maximale").font(Typo.secondary).foregroundStyle(.secondary)
            }
            Divider().gridCellUnsizedAxes(.horizontal)
            GridRow {
                Text("Endormir après")
                Text(Self.delay(h.calmHours)).monospacedDigit()
                HStack(spacing: 6) {
                    Text(Self.delay(min(h.floorMinutes / 60, h.calmHours))).monospacedDigit()
                    Stepper("", value: $h.floorMinutes, in: 15...120, step: 15).labelsHidden()
                        .accessibilityLabel(Text("Délai sous pression maximale"))
                }
            }
            GridRow {
                Text("Sessions récentes gardées")
                Text("\(h.keepRecent)").monospacedDigit()
                HStack(spacing: 6) {
                    Text("\(min(h.keepFloor, h.keepRecent))").monospacedDigit()
                    Stepper("", value: $h.keepFloor, in: 0...max(0, h.keepRecent)).labelsHidden()
                        .accessibilityLabel(Text("Sessions gardées sous pression maximale"))
                }
            }
            if h.memoryRule {
                GridRow {
                    Text("Budget mémoire")
                    Text(Format.bytes(h.nominalBudget)).monospacedDigit()
                    Text(Format.bytes(Int64(Double(h.nominalBudget) * (h.now?.full?.budgetFactor ?? 0.4)))).monospacedDigit()
                }
            }
            if let calm = h.now?.calm, let full = h.now?.full {
                GridRow {
                    Text("Passes")
                    Text(Self.every(calm.intervalMinutes)).monospacedDigit()
                    Text(Self.every(full.intervalMinutes)).monospacedDigit()
                }
            }
        }
        .padding(.vertical, 4)
    }
}

/// État en ce moment, tiré d'un seul relevé : pression, mémoire des sessions face au budget, règles appliquées,
/// sessions que la prochaine passe endormirait.
struct HibernationNow: View {
    @Environment(\.theme) private var theme
    let n: HibernationSettingsModel.Snapshot
    @ObservedObject var h: HibernationSettingsModel
    let auto: HibernationSettings.Auto

    var pressureTint: Color { n.pressure >= 0.75 ? theme.bad : n.pressure >= 0.4 ? theme.warn : theme.ok }

    var source: String {
        guard let f = n.freePct.map(Int64.init) else { return L("Mémoire libre inconnue : macOS ne la donne pas.") }
        return switch n.macosLevel {
        case 4...: L(format: "%lld %% de mémoire libre selon macOS, qui signale une alerte critique", f)
        case 2...: L(format: "%lld %% de mémoire libre selon macOS, qui signale une alerte", f)
        default: L(format: "%lld %% de mémoire libre selon macOS", f)
        }
    }

    var budgetNote: String {
        guard let budget = n.budget else { return "" }
        let live = n.live == 1 ? L("1 session vivante") : L(format: "%lld sessions vivantes", Int64(n.live))
        if budget < h.nominalBudget * 99 / 100 {
            return L(format: "%@. Budget ramené de %@ à %@ par la pression.", live, Format.bytes(h.nominalBudget), Format.bytes(budget))
        }
        return live + "."
    }

    var rules: String {
        L(format: "À cette pression : endormir après %@ d'inactivité, garder les %lld plus récentes, une passe %@.",
          PressureTable.delay(n.applied.hours), Int64(n.applied.keep), PressureTable.every(n.applied.intervalMinutes))
    }

    var verdict: String {
        let c = n.toSleep.count
        switch auto {
        case .off: return L("Mise en veille désactivée : rien ne sera endormi")
        case .observe:
            return c == 0 ? L("Aucune session ne serait endormie") : c == 1 ? L("1 session serait endormie")
                : L(format: "%lld sessions seraient endormies", Int64(c))
        case .on:
            return c == 0 ? L("Aucune session à endormir") : c == 1 ? L("1 session à endormir à la prochaine passe")
                : L(format: "%lld sessions à endormir à la prochaine passe", Int64(c))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Pression mémoire")
                Spacer()
                Text(QuotaText.percent((n.pressure * 100).rounded())).monospacedDigit().fontWeight(.semibold).foregroundStyle(pressureTint)
            }
            ProgressView(value: min(1, max(0, n.pressure))).tint(pressureTint)
                .accessibilityLabel(Text("Pression mémoire"))
                .accessibilityValue(Text(QuotaText.percent((n.pressure * 100).rounded())))
            Text(source).font(Typo.secondary).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        if let total = n.total, let budget = n.budget, budget > 0 {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Mémoire des sessions")
                    Spacer()
                    Text(L(format: "%@ sur %@", Format.bytes(total), Format.bytes(budget))).monospacedDigit()
                        .foregroundStyle(total > budget ? theme.warn : theme.muted)
                }
                ProgressView(value: min(1, Double(total) / Double(budget))).tint(total > budget ? theme.warn : theme.ok)
                    .accessibilityLabel(Text("Mémoire des sessions face au budget"))
                Text(budgetNote).font(Typo.secondary).foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        }
        if h.adaptive, auto != .off, n.pressure >= 0.01 {
            Text(rules).font(Typo.secondary).foregroundStyle(.secondary)
        }
        VStack(alignment: .leading, spacing: 4) {
            Text(verdict).fontWeight(.semibold)
            if auto != .off {
                ForEach(n.toSleep, id: \.self) { Text($0).font(Typo.mono) }
            }
        }
    }
}

/// Réglages › Terminal : l'application des nouveaux onglets et ses autorisations d'automatisation. Sorti de
/// Réglages › Démon, où on ne le cherchait pas : c'est lui qui sert à aller à l'onglet d'une session, réveiller une
/// session endormie et ajouter un compte.
struct TerminalSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var permission = "?"
    @State private var terminalPermission = "?"
    @State private var terminalSetting = "auto"
    @State private var preferred = "iterm"
    @State private var itermInstalled = true
    @State private var message: SettingsMessage?

    var body: some View {
        Form {
            Section {
                // Écrit au choix seulement : la relecture de l'état par `refresh` ne renvoie pas le réglage au démon.
                Picker("Terminal des nouveaux onglets", selection: Binding(get: { terminalSetting }, set: { new in
                    terminalSetting = new
                    Task { await model.act("settings.set", ["key": "terminal.app", "value": .string(new)], onRefused: { message = .failure($0) }); refresh() }
                })) {
                    Text(itermInstalled ? "Automatique (iTerm2)" : "Automatique (Terminal)").tag("auto")
                    Text("iTerm2").tag("iterm")
                    Text("Terminal").tag("terminal")
                }
            } footer: {
                SettingsNote {
                    Text("Sert à aller à l'onglet d'une session, réveiller une session endormie et ajouter un compte. Avec Terminal, une session reprise s'ouvre dans une nouvelle fenêtre, et la commande de reprise d'une session endormie est affichée au lieu d'être tapée.")
                }
            }
            Section {
                PermissionRow(app: "iTerm2", permission: permission) { refresh(ask: "iterm") }
                PermissionRow(app: "Terminal", permission: terminalPermission) { refresh(ask: "terminal") }
            } header: {
                Text("Autorisations d'automatisation")
            } footer: {
                SettingsNote {
                    Text("macOS demande l'accord une fois par application, et seulement quand elle est lancée. Sans autorisation pour le démon, l'app exécute elle-même les scripts, avec la sienne.")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { refresh() }
        .settingsToast($message)
    }

    static func label(_ permission: String, app: String) -> String {
        switch permission {
        case "granted": return L("accordée")
        case "denied": return L("refusée (Réglages Système › Confidentialité › Automatisation)")
        case "a_demander": return L("pas encore demandée")
        case "iterm_ferme": return L(format: "%@ n'est pas lancé", app)
        default: return permission
        }
    }

    static func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") { NSWorkspace.shared.open(url) }
    }

    /// `ask` : application à qui demander l'autorisation (`iterm` ou `terminal`), sinon simple relecture.
    func refresh(ask: String? = nil) {
        Task {
            let st = try? await model.client.call("iterm.status", ["app": "iterm"])
            preferred = st?["preferred"]?.stringValue ?? "iterm"
            itermInstalled = st?["installed"]?.boolValue ?? true
            if let v = st?["setting"]?.stringValue { terminalSetting = v }
            if let r = try? await model.client.call("iterm.status", ["app": .string("iterm"), "ask": .bool(ask == "iterm")]) {
                permission = r["permission"]?.stringValue ?? "?"
            }
            if let r = try? await model.client.call("iterm.status", ["app": .string("terminal"), "ask": .bool(ask == "terminal")]) {
                terminalPermission = r["permission"]?.stringValue ?? "?"
            }
        }
    }
}

/// Une autorisation d'automatisation : l'état par une icône et un mot (pas la couleur seule), et le geste qui
/// le fait avancer. Une autorisation refusée ne se redemande pas : macOS ne repose pas la question, il faut passer
/// par Réglages Système.
private struct PermissionRow: View {
    @Environment(\.theme) private var theme
    let app: String
    let permission: String
    let ask: () -> Void

    private var look: (symbol: String, tint: Color, text: String) {
        switch permission {
        case "granted": return ("checkmark.circle.fill", theme.ok, L("accordée"))
        case "denied": return ("xmark.octagon.fill", theme.bad, L("refusée"))
        case "a_demander": return ("exclamationmark.circle.fill", theme.warn, L("pas encore demandée"))
        case "iterm_ferme": return ("moon.zzz", theme.muted, L("pas lancé, impossible à vérifier"))
        default: return ("questionmark.circle", theme.muted, L("inconnue"))
        }
    }

    var body: some View {
        LabeledContent {
            HStack(spacing: 10) {
                Label { Text(look.text) } icon: { Image(systemName: look.symbol).foregroundStyle(look.tint) }
                if permission == "a_demander" { Button("Demander", action: ask) }
                if permission == "denied" { Button("Ouvrir les Réglages Système") { TerminalSettings.openAutomationSettings() } }
            }
        } label: {
            Text(app)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Réglages › Démon : son état en une phrase, le détail, puis la maintenance, les fonctions avancées et les lignes
/// de transcript que l'indexeur n'a pas su lire.
struct DaemonSettings: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.theme) private var theme
    @State private var errors: [(String, Int)] = []
    @State private var reindexing = false
    @State private var message: SettingsMessage?

    private var summary: String {
        guard model.daemonConnected else { return L("Les vues ne se mettent plus à jour. Relance-le ; s'il ne repart pas, regarde l'enregistrement plus bas.") }
        guard let st = model.status else { return L("Connexion établie, état en cours de lecture.") }
        return L(format: "Version %@ · %@ sessions et %@ messages indexés", "\(st.daemon_version)", st.sessions.formatted(), st.messages.formatted())
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: model.daemonConnected ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 22)).foregroundStyle(model.daemonConnected ? theme.ok : theme.bad)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.daemonConnected ? "Le démon tourne" : "Le démon est injoignable").font(.headline)
                        Text(summary).font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button("Relancer le démon") { model.restartDaemon() }
                }
                .padding(.vertical, 2)
                if DaemonManager.needsApproval {
                    LabeledContent {
                        Button("Ouvrir les Réglages Système") { SMAppService.openSystemSettingsLoginItems() }
                    } label: {
                        Label("macOS attend ton accord pour lancer le démon à l'ouverture de session (Général › Ouverture).", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(theme.warn)
                    }
                }
            }
            Section("Détails") {
                LabeledContent("Enregistrement", value: model.registration)
                if let st = model.status {
                    LabeledContent("Version", value: st.daemon_build.map {
                        L(format: "%@ (build %@) · protocole %@", st.daemon_version, $0, "\(st.protocol_version)")
                    } ?? L(format: "%@ · protocole %@", "\(st.daemon_version)", "\(st.protocol_version)"))
                    LabeledContent("Schéma", value: "\(st.schema_version)")
                    LabeledContent("Signature", value: st.signed_identity ?? L("non signé"))
                    LabeledContent("Base") {
                        Text(Format.path(st.database)).font(Typo.monoSmall).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                            .help(st.database)
                    }
                }
            }
            Section("Maintenance") {
                LabeledContent {
                    Button(reindexing ? "Réindexation…" : "Tout réindexer") { reindex() }
                        .disabled(reindexing || !model.daemonConnected)
                } label: {
                    Text("Index des sessions")
                    Text("Relit depuis le début les transcripts encore présents sur le disque. Les sessions dont le fichier a disparu gardent leur archive.")
                }
                LabeledContent {
                    Button("Exporter un diagnostic…") { exportDiagnostic() }.disabled(!model.daemonConnected)
                } label: {
                    Text("Diagnostic")
                    Text("Pour signaler un problème : versions, profils, réglages et fin des journaux, sans transcript, jeton ni e-mail.")
                }
            }
            Section {
                Toggle(isOn: Binding(
                    get: { UserDefaults.standard.object(forKey: AdvancedFeatures.key) as? Bool ?? AdvancedFeatures.enabled },
                    set: { UserDefaults.standard.set($0, forKey: AdvancedFeatures.key) })) {
                    Text("Montrer les fonctions des anciens outils")
                    Text("Reprise de cc-notion-logger, recopie de la disposition iTerm dans Notion, lecture d'un bus d'équipe ~/.agent-bus. Utiles seulement si ces outils sont installés.")
                }
            } header: {
                Text("Fonctions avancées")
            }
            Section {
                if errors.isEmpty { Text("Aucune.").foregroundStyle(.secondary) }
                ForEach(errors, id: \.0) { e in LabeledContent(e.0, value: "\(e.1)") }
            } header: {
                Text("Lignes de transcript non lues")
            } footer: {
                SettingsNote {
                    Text("Lignes des transcripts que l'indexeur n'a pas su lire, regroupées par raison.")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { loadErrors() }
        .settingsToast($message)
    }

    func reindex() {
        reindexing = true
        Task {
            let r = await model.act("daemon.reindex", [:], onRefused: { message = .failure($0) })
            reindexing = false
            guard let r else { return }
            let seconds = Double(r["elapsed_ms"]?.intValue ?? 0) / 1000
            message = .ok(L(format: "Réindexation terminée : %lld fichiers relus, %lld erreurs, en %@ s.",
                            r["files"]?.intValue ?? 0, r["errors"]?.intValue ?? 0, seconds.formatted(.number.precision(.fractionLength(1)))))
            loadErrors()
        }
    }

    func exportDiagnostic() {
        Task {
            guard let text = try? await model.client.call("daemon.diagnostic")["text"]?.stringValue else {
                message = .failure(L("Le démon n'a pas rendu de diagnostic."))
                return
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "agent-companion-diagnostic-\(Date().formatted(.iso8601.year().month().day())).txt"
            panel.allowedContentTypes = [.plainText]
            guard panel.runModal() == .OK, let url = panel.url else { return }
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                message = .ok(L(format: "Diagnostic écrit : %@. Relis-le avant de l'envoyer.", url.lastPathComponent))
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { message = .failure(L(format: "Échec : %@", error.localizedDescription)) }
        }
    }

    func loadErrors() {
        guard let db = model.openDB() else { return }
        Task {
            let rows = (try? await db.read { db in
                try Row.fetchAll(db, sql: "SELECT reason, count(*) AS n FROM ingest_errors GROUP BY reason ORDER BY n DESC LIMIT 20")
            }) ?? []
            errors = rows.map { ($0["reason"] as String? ?? "?", $0["n"] as Int) }
        }
    }
}
