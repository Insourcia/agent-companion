import AgtCore
import AgtQuota
import AppKit
import GRDB
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

/// Settings panes, grouped by topic in a sidebar, like System Settings. Nine tabs in a
/// 640-point window overflowed and did not say what goes together. The stored key (`settingsTab`)
/// stays that of the former tabs, and the names those cited by the README and the docs ("Réglages › Profils").
enum SettingsPane: String, CaseIterable, Identifiable {
    case appearance = "apparence", profiles = "profils", hibernation, leftovers, terminal, notifications, llm, projects = "projets", integrations, team = "equipe", daemon = "demon", updates = "misesajour"
    var id: String { rawValue }

    enum Group: CaseIterable {
        case general, sessions, analyses, collaboration, system
        var title: LocalizedStringKey? {
            switch self {
            case .general: nil
            case .sessions: "Sessions"
            case .analyses: "Analyses"
            case .collaboration: "Collaboration"
            case .system: "System"
            }
        }
    }

    var group: Group {
        switch self {
        case .appearance, .profiles: .general
        case .hibernation, .leftovers, .terminal, .notifications: .sessions
        case .llm, .projects: .analyses
        case .integrations, .team: .collaboration
        case .daemon, .updates: .system
        }
    }

    var label: String {
        switch self {
        case .appearance: L("Appearance")
        case .profiles: L("Profiles")
        case .hibernation: L("Hibernation")
        case .leftovers: L("Leftover processes")
        case .terminal: L("Terminal")
        case .notifications: L("Notifications")
        case .llm: L("LLM engine")
        case .projects: L("Projects")
        case .integrations: L("Integrations")
        case .team: L("Team")
        case .daemon: L("Daemon")
        case .updates: L("Updates")
        }
    }

    var symbol: String {
        switch self {
        case .appearance: "paintpalette.fill"
        case .profiles: "person.2.fill"
        case .hibernation: "moon.zzz.fill"
        case .leftovers: "memorychip.fill"
        case .terminal: "terminal.fill"
        case .notifications: "bell.badge.fill"
        case .llm: "sparkles"
        case .projects: "folder.fill"
        case .integrations: "puzzlepiece.extension.fill"
        case .team: "person.3.fill"
        case .daemon: "gearshape.2.fill"
        case .updates: "arrow.down.circle.fill"
        }
    }

    /// Tile color: fixed, as in System Settings, whatever the theme.
    var tint: Color {
        switch self {
        case .appearance: .indigo
        case .profiles: .blue
        case .hibernation: .purple
        case .leftovers: .pink
        case .terminal: Color(white: 0.28)
        case .notifications: .red
        case .llm: .orange
        case .projects: .teal
        case .integrations: .cyan
        case .team: .green
        case .daemon: .gray
        case .updates: .mint
        }
    }

    /// What the sidebar search finds in this pane, in French and in English.
    var keywords: String {
        switch self {
        case .appearance: "thème graphite braise clair sombre système densité liste barre des menus icône raccourci global theme dark light density menu bar hotkey shortcut"
        case .profiles: "compte claude profil dossier libellé statusline jeton relevé quotas fonction shell zshrc partager configuration ajouter nouvelles sessions account profile token share"
        case .hibernation: "veille endormir mémoire budget pression ram inactivité récentes réactivité observer sleep memory pressure idle"
        case .leftovers: "processus restants orphelins serveur dev watcher navigateur playwright arrêter tuer nettoyer automatique mots protégés portly tmux mémoire leftover processes orphan kill stop clean auto protected words memory"
        case .terminal: "iterm iterm2 terminal onglet fenêtre autorisation automatisation applescript tab window permission"
        case .notifications: "notification bannière hook hooks permission tour fini inactivité doublon settings.json claude code alert banner turn idle duplicate"
        case .llm: "fournisseur clé api openrouter anthropic openai claude -p routage chaîne modèle journal titre plafond tâche de fond provider key routing model"
        case .projects: "projet fournisseurs autorisés restriction client project providers"
        case .integrations: "notion intégration miroir base jeton journal résumé points ouverts disposition iterm rétrospective envoi destination integration mirror database token export webhook home assistant n8n node-red zapier événements events signature ntfy téléphone phone notifications push"
        case .team: "équipe espace serveur e-mail code invitation lien rejoindre inviter membres empreinte clé de secours kit appareil mac même sujet cartes messages bus dépôts collègue team space server invite link join members fingerprint cards"
        case .daemon: "démon daemon index réindexer diagnostic signature base version schéma erreurs transcript reindex"
        case .updates: "mise à jour version build sparkle télécharger installer automatique nouvelle version flux update download install automatic feed"
        }
    }

    /// Every typed word is found in the pane's name or words, ignoring accents and case.
    func matches(_ query: String) -> Bool {
        let fold = { (s: String) in s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
        let hay = fold(label + " " + keywords)
        return fold(query).split(separator: " ").allSatisfy { hay.contains($0) }
    }
}

/// Settings (UX document §4.8): sidebar of grouped panes, with search, and the selected pane on the right.
struct SettingsView: View {
    @AppStorage("settingsTab") private var tab = SettingsPane.appearance.rawValue
    @State private var query = ""

    var pane: SettingsPane { SettingsPane(rawValue: tab == "espace" ? "equipe" : tab == "destinations" ? "integrations" : tab) ?? .appearance }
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
                    Text("No setting matches.").font(Typo.secondary).foregroundStyle(.secondary)
                }
            }
            .searchable(text: $query, placement: .sidebar, prompt: Text("Search"))
            // The search immediately shows the first matching pane, like System Settings.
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
        case .appearance: AppearanceSettings()
        case .profiles: ProfilesSettings()
        case .hibernation: HibernationSettings()
        case .leftovers: LeftoverSettings()
        case .terminal: TerminalSettings()
        case .notifications: NotificationSettings()
        case .llm: LLMSettings()
        case .projects: ProjectsSettings()
        case .integrations: DestinationsSettings()
        case .team: TeamView()
        case .daemon: DaemonSettings()
        case .updates: UpdateSettings()
        }
    }
}

/// Keeps the Settings sidebar open. The Settings scene has no toolbar, hence no button
/// to reopen it if it were collapsed by dragging the divider: `toolbar(removing: .sidebarToggle)` still allows
/// collapsing (measured on macOS 15). We disable it on the AppKit controller that hosts the `NavigationSplitView`.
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

/// Sidebar entry: the white symbol on a colored tile, then the name.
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

/// Feedback of a Settings action: success or failure.
struct SettingsMessage: Equatable {
    var text: String
    var failed = false
    static func ok(_ t: String) -> SettingsMessage { SettingsMessage(text: t) }
    static func failure(_ t: String) -> SettingsMessage { SettingsMessage(text: t, failed: true) }
}

/// An action's feedback shows at the bottom of the pane, where the eye sees it: written at the end of a long form,
/// it fell out of view of the action that produced it.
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
                            .buttonStyle(.borderless).help("Close").accessibilityLabel("Close")
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .frame(maxWidth: 560)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(m.failed ? theme.bad.opacity(0.5) : theme.line))
                    .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
                    .padding(14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .accessibilityElement(children: .combine)
                    // A success clears itself; a failure stays until dismissed.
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

/// Help under a Settings section. On macOS, the footer of a grouped section is right-aligned (where buttons
/// go) and in body text: the help moves to the left, small and gray, as in System Settings.
struct SettingsNote<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        content()
            .font(Typo.secondary).foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Title of a Settings section followed by a sentence saying what the section is for.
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
                if themeChoice == ThemeChoice.system.rawValue {
                    Picker("Dark theme", selection: $darkTheme) {
                        ForEach(ThemeChoice.allCases.filter { $0 != .system && $0 != .light }) { Text($0.label).tag($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                }
            } header: {
                Text("Theme")
            } footer: {
                SettingsNote {
                    if themeChoice == ThemeChoice.system.rawValue {
                        Text("System follows the macOS appearance: Light when it is light, the chosen dark theme when it is dark.")
                    }
                }
            }
            Section("Session list") {
                Picker("Density", selection: $density) {
                    Text("Compact").tag("compacte"); Text("Comfortable").tag("confortable")
                }
                .pickerStyle(.segmented)
            }
            Section {
                Toggle("Icon in the menu bar", isOn: $menuBar)
                Toggle("Global shortcut ⌃⌥Space", isOn: $hotKey)
                    .onChange(of: hotKey) { _, on in HotKey.shared.setEnabled(on) }
            } header: {
                Text("Quick access")
            } footer: {
                SettingsNote {
                    Text("The global shortcut brings Agent Companion to the front, with the filter field ready.")
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Theme picker with previews: a miniature window drawn with each theme's tokens. "Système" shows
/// the light theme and the chosen dark theme, split diagonally.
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
                .accessibilityLabel(L(format: "%@ theme", c.label))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    @ViewBuilder func preview(_ c: ThemeChoice) -> some View {
        switch c {
        case .system:
            ZStack {
                MiniWindow(theme: .light)
                MiniWindow(theme: darkTheme == ThemeChoice.ember.rawValue ? .ember : .graphite)
                    .mask(DiagonalHalf())
            }
        case .graphite: MiniWindow(theme: .graphite)
        case .ember: MiniWindow(theme: .ember)
        case .light: MiniWindow(theme: .light)
        }
    }
}

/// Miniature window: sidebar, list rows, a card with its action button.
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

/// Lower-right half of a rectangle, cut diagonally.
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

/// Settings › Profiles: tracked accounts first, each under its name (folder path second), then
/// adding an account (a sheet), untracked folders grouped together, and quota sampling.
struct ProfilesSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var labels: [Int64: String] = [:]
    @State private var shellInstalled = false
    @State private var message: SettingsMessage?
    @State private var direct = false
    /// "compte de nouveau disponible" notification (`quota.recovery.enabled`, on by default).
    @State private var recovery = true
    /// Automatic resume of sessions a limit stopped mid-task (`LimitWake.autoKey`, off by default).
    @State private var autoResume = false
    /// Wrap-up request to working sessions before a usage limit (`LimitGuard`, on by default), and its threshold.
    @State private var limitGuard = true
    @State private var limitGuardPercent = LimitGuard.defaultPercent
    /// Skills of the app in the followed profiles (`BundledSkill.settingKey`, on by default).
    @State private var helpSkill = true
    @State private var shellConflict: String?
    @State private var shellOutdated = false
    @State private var addingAccount = false
    @State private var rules: [FolderRule] = []
    /// Profile of the next folder rule; the first followed profile until one is chosen.
    @State private var ruleProfile: Int64?

    private var rc: String { ShellHook.rcFile(home: NSHomeDirectory()) }
    private var agco: String { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/agco").path }
    private var claudeProfiles: [ProfileRow] { model.profiles.filter { $0.agent == "claude-code" } }

    private func load() {
        shellInstalled = ShellHook.installed(rc: rc)
        shellConflict = ShellHook.conflict(rc: rc)
        shellOutdated = ShellHook.outdated(rc: rc)
        model.refreshSetup()
        rules = FolderRules.decode((try? model.openDB()?.read {
            try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key=?", arguments: [FolderRules.key])
        }) ?? nil)
        direct = model.quotaCards.first?.direct ?? false
        let r = (try? model.openDB()?.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key='quota.recovery.enabled'") }) ?? nil
        recovery = r != "false"
        let a = (try? model.openDB()?.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key=?", arguments: [LimitWake.autoKey]) }) ?? nil
        autoResume = a == "true"
        let g = (try? model.openDB()?.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key=?", arguments: [LimitGuard.enabledKey]) }) ?? nil
        limitGuard = g != "false"
        let gp = (try? model.openDB()?.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key=?", arguments: [LimitGuard.percentKey]) }) ?? nil
        limitGuardPercent = gp.flatMap(Double.init).flatMap { LimitGuard.percents.contains($0) ? $0 : nil } ?? LimitGuard.defaultPercent
        let h = (try? model.openDB()?.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key=?", arguments: [BundledSkill.settingKey]) }) ?? nil
        helpSkill = h != "false"
    }

    private func follow(_ p: ProfileRow) -> Binding<Bool> {
        Binding(get: { p.enabled }, set: { on in
            UserDefaults.standard.set(true, forKey: "profilesChosen")
            Task { await model.act("profiles.set", ["id": .int(p.id), "enabled": .bool(on)], onRefused: { message = .failure($0) }) }
        })
    }

    /// Multi-account spec: profile for new sessions and the shell's claude function.
    private var newSessions: some View {
        Section("Right now, I use") {
            Picker("Profile used", selection: Binding(get: { model.currentSetup.account ?? -1 }, set: { v in
                change(["account": v < 0 ? .null : .int(v)])
            })) {
                Text("Automatic: folder rule, otherwise the most headroom").tag(Int64(-1))
                ForEach(claudeProfiles.filter(\.enabled), id: \.id) { p in Text(p.displayLabel).tag(p.id) }
            }
            Picker("Model", selection: Binding(get: { model.currentSetup.model ?? "" }, set: { change(["model": $0.isEmpty ? .null : .string($0)]) })) {
                Text("Unchanged: the session's own, or the account's default").tag("")
                ForEach(modelChoices, id: \.self) { Text(CurrentSetupView.modelName($0)).tag($0) }
            }
            Picker("Effort", selection: Binding(get: { model.currentSetup.effort ?? "" }, set: { change(["effort": $0.isEmpty ? .null : .string($0)]) })) {
                Text("The account's default").tag("")
                ForEach(EffortLevel.order, id: \.self) { Text($0).tag($0) }
            }
            Toggle(isOn: Binding(get: { model.currentSetup.resumes }, set: { change(["resumes": .bool($0)]) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Also for resumed sessions")
                    Text("A session is copied to this account if needed. One used within the last hour keeps its account and its model, because its cache is still warm. Applies to sessions opened by Agent Companion.")
                        .font(Typo.secondary).foregroundStyle(.secondary)
                }
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Shell claude function")
                    Text(shellInstalled ? "Installed in \(Format.path(rc)): claude picks the account as described below, and claude --account <name> starts on the one you name."
                                        : "Makes claude pick the account: the pinned one, a folder rule, or the most headroom. Adds a block to \(Format.path(rc)), removed in one click.")
                        .font(Typo.secondary).foregroundStyle(.secondary)
                    if shellInstalled && shellOutdated {
                        Label("Installed by an earlier version: update it to get folder rules and claude --account.", systemImage: "arrow.triangle.2.circlepath")
                            .font(Typo.secondary).foregroundStyle(.orange)
                    }
                    if !shellInstalled, let line = shellConflict {
                        Label("\((rc as NSString).lastPathComponent) already defines its own claude command (“\(line)”): installing would replace it.",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(Typo.secondary).foregroundStyle(.orange)
                    }
                }
                Spacer()
                if shellInstalled && shellOutdated {
                    Button("Update") {
                        do {
                            try ShellHook.install(rc: rc, agco: agco, force: true)
                            message = .ok(L("Function updated: it applies to new terminals."))
                        } catch { message = .failure(L(format: "Failed: %@", "\(error)")) }
                        load()
                    }
                }
                Button(shellInstalled ? "Remove" : "Install") {
                    do {
                        if shellInstalled { try ShellHook.uninstall(rc: rc) } else { try ShellHook.install(rc: rc, agco: agco) }
                        message = .ok(shellInstalled ? L("Function removed. Terminals already open keep it until they close.")
                                                     : L("Function installed: it applies to new terminals."))
                    } catch { message = .failure(L(format: "Failed: %@", "\(error)")) }
                    load()
                }
                .disabled(!shellInstalled && shellConflict != nil)
            }
        }
    }

    /// A full model name set with `agco use` stays in the list.
    private var modelChoices: [String] {
        CurrentSetup.models + (model.currentSetup.model.map { CurrentSetup.models.contains($0) ? [] : [$0] } ?? [])
    }

    private func change(_ c: [String: JSONValue]) { model.setSetup(c, onRefused: { message = .failure($0) }) }

    private var followedProfiles: [ProfileRow] { claudeProfiles.filter(\.enabled) }

    /// Folder rules (`FolderRules`): claude started in a folder, or below it, uses its profile.
    private var folderRules: some View {
        Section {
            ForEach(rules, id: \.folder) { r in
                let p = claudeProfiles.first { $0.id == r.profile }
                HStack(spacing: 8) {
                    Text(Format.path(r.folder)).font(Typo.mono).lineLimit(1).truncationMode(.middle).help(r.folder)
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    Text(p?.displayLabel ?? L(format: "profile %lld", r.profile))
                    if p?.enabled != true {
                        Text("not followed: ignored").font(Typo.secondary).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { removeRule(r) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Remove this rule")
                }
            }
            HStack {
                Picker("New rule for", selection: Binding(get: { ruleProfile ?? followedProfiles.first?.id ?? -1 }, set: { ruleProfile = $0 })) {
                    ForEach(followedProfiles, id: \.id) { p in Text(p.displayLabel).tag(p.id) }
                }
                .fixedSize()
                Spacer()
                Button("Choose a folder…") { chooseRuleFolder() }
                    .disabled(followedProfiles.isEmpty)
            }
            if !shellInstalled && !rules.isEmpty {
                Label("Rules apply through the shell claude function, above.", systemImage: "info.circle")
                    .font(Typo.secondary).foregroundStyle(.secondary)
            }
        } header: {
            Text("Folder rules")
        } footer: {
            SettingsNote {
                Text("Order: claude --account <name> or CLAUDE_CONFIG_DIR, then the account that holds a resumed session, the pinned profile, the folder rule, the most headroom.")
            }
        }
    }

    private func chooseRuleFolder() {
        guard let id = ruleProfile ?? followedProfiles.first?.id, let p = claudeProfiles.first(where: { $0.id == id }) else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.prompt = L("Add the rule")
        panel.message = L(format: "claude started in this folder, or below it, will use %@.", p.displayLabel)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            if await model.act("profiles.rule_add", ["folder": .string(url.path), "profile": .int(id)], onRefused: { message = .failure($0) }) != nil {
                message = .ok(L(format: "Rule added: %@ → %@", Format.path(url.path), p.displayLabel))
            }
            load()
        }
    }

    private func removeRule(_ r: FolderRule) {
        Task {
            if await model.act("profiles.rule_remove", ["folder": .string(r.folder)], onRefused: { message = .failure($0) }) != nil {
                message = .ok(L(format: "Rule removed: %@", Format.path(r.folder)))
            }
            load()
        }
    }

    /// A tracked account: its name as title, its plan and folder next to it, then its settings.
    private func trackedSection(_ p: ProfileRow) -> some View {
        let card = model.quotaCards.first(where: { $0.profileID == p.id })
        return Section {
            Toggle("Follow this profile", isOn: follow(p))
            TextField("Label", text: Binding(get: { labels[p.id] ?? p.label ?? "" }, set: { labels[p.id] = $0 }),
                      prompt: Text((p.configDir as NSString).lastPathComponent))
                .onSubmit {
                    let l = labels[p.id] ?? ""
                    Task {
                        if await model.act("profiles.set", ["id": .int(p.id), "label": .string(l)], onRefused: { message = .failure($0) }) != nil {
                            message = .ok(L("Label saved."))
                        }
                    }
                }
            if let line = card?.accountLine {
                LabeledContent("Account", value: line)
            } else if p.agent == "claude-code" && p.accountUUID == nil {
                LabeledContent("Account") { Text("No account signed in in this folder").foregroundStyle(.secondary) }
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
                    Text("No Claude Code profile detected. The daemon looks in ~/.claude, ~/.claude-* and the CLAUDE_CONFIG_DIR of the sessions seen.")
                }
            }
            if !UserDefaults.standard.bool(forKey: "profilesChosen") && model.profiles.count > 1 {
                Section {
                    Label("First launch: choose below the profiles to follow. The others are ignored, with nothing read.", systemImage: "hand.point.down")
                }
            }
            newSessions
            folderRules
            ForEach(tracked, id: \.id) { trackedSection($0) }
            Section {
                Button { addingAccount = true } label: { Label("Add a Claude account…", systemImage: "plus.circle") }
                    .buttonStyle(.borderless)
            } footer: {
                SettingsNote {
                    Text("Creates a ~/.claude-<name> folder, shares an existing profile's configuration into it, then opens a terminal tab to sign in there with the other account.")
                }
            }
            if !others.isEmpty {
                Section {
                    ForEach(others, id: \.id) { p in
                        Toggle(isOn: follow(p)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.displayLabel)
                                Text("\(Format.path(p.configDir)) · \(p.accountEmail ?? L("no account signed in"))")
                                    .font(Typo.secondary).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Other folders, not followed")
                } footer: {
                    SettingsNote {
                        Text("A folder that is not followed is never read: neither its sessions nor its quotas.")
                    }
                }
            }
            Section {
                Toggle("Direct reading with Claude Code's token", isOn: Binding(get: { direct }, set: { on in
                    direct = on
                    Task { await model.act("quota.direct", ["enabled": .bool(on)], onRefused: { message = .failure($0) }); model.refreshQuotas() }
                }))
                Toggle("Notify me when a used-up account is available again", isOn: Binding(get: { recovery }, set: { on in
                    recovery = on
                    Task { await model.act("settings.set", ["key": "quota.recovery.enabled", "value": .bool(on)], onRefused: { message = .failure($0) }) }
                }))
                .help("A notification when a reached limit resets. No session is ever switched to another account on its own.")
                Toggle("Ask working sessions to wrap up before a limit", isOn: Binding(get: { limitGuard }, set: { on in
                    limitGuard = on
                    Task { await model.act("settings.set", ["key": .string(LimitGuard.enabledKey), "value": .bool(on)], onRefused: { message = .failure($0) }) }
                }))
                .help("When an account passes the threshold and, at its current pace, runs out before the reset, its working sessions are asked to finish their step and to end their turn with what is left, instead of stopping mid-step. Then a notification offers to move each one to the account with the most headroom. Nothing moves on its own.")
                if limitGuard {
                    Picker("Threshold", selection: Binding(get: { limitGuardPercent }, set: { v in
                        limitGuardPercent = v
                        Task { await model.act("settings.set", ["key": .string(LimitGuard.percentKey), "value": .double(v)], onRefused: { message = .failure($0) }) }
                    })) {
                        ForEach(LimitGuard.percents, id: \.self) { Text(QuotaText.percent($0)).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .help("Share of the 5-hour or weekly limit used before the sessions are asked to wrap up.")
                }
                Toggle("Resume sessions stopped by a limit when it resets", isOn: Binding(get: { autoResume }, set: { on in
                    autoResume = on
                    Task { await model.act("settings.set", ["key": .string(LimitWake.autoKey), "value": .bool(on)], onRefused: { message = .failure($0) }) }
                }))
                .help("A session that a limit stopped mid-task, with no message from you since, is asked to pick up where it stopped one minute after the reset: in its tab if it is still open, after reopening if it is asleep. A message from you, or cancelling the wake-up on its card, stops it.")
            } header: {
                Text("Quota reading")
            } footer: {
                SettingsNote {
                    Text("Every 5 minutes, with Claude Code's token. When off, quotas arrive through the statusline, with each reply.")
                }
            }
            Section {
                Toggle("Agent Companion skills in Claude Code", isOn: Binding(get: { helpSkill }, set: { on in
                    helpSkill = on
                    Task {
                        if let r = await model.act("help_skill.set", ["enabled": .bool(on)], onRefused: { message = .failure($0) }),
                           let failed = r["results"]?.arrayValue?.first(where: { $0["error"] != nil }) {
                            message = .failure(L(format: "%@: %@", failed["config_dir"]?.stringValue ?? "", failed["error"]?.stringValue ?? ""))
                        }
                    }
                }))
            } footer: {
                SettingsNote {
                    Text("Adds two skills to the skills folder of each followed profile: agent-companion, so a session can explain the app's screens and agco commands, and /open-items, which works through what is left to do in the session where you type it. Updated with the app; turning it off removes them.")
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

    /// Sharing another profile's configuration into `p` (multi-account spec, step 3).
    private func shareMenu(_ p: ProfileRow) -> some View {
        Menu("Share from…") {
            ForEach(claudeProfiles.filter { $0.id != p.id }, id: \.id) { src in
                Button(src.displayLabel) {
                    Task {
                        if let r = await model.act("profiles.share", ["from": .int(src.id), "to": .int(p.id)], onRefused: { message = .failure($0) }) {
                            let linked = r["report"]?["linked"]?.stringArray ?? []
                            let mcp = r["report"]?["mcp_added"]?.stringArray ?? []
                            message = .ok(L(format: "%@ → %@: %@", src.displayLabel, p.displayLabel, linked.isEmpty ? L("nothing new to link") : L(format: "linked: %@", linked.joined(separator: ", ")))
                                + (mcp.isEmpty ? "" : " · " + L(format: "MCP added: %@", mcp.joined(separator: ", ")))
                                + (r["mcp_skipped"]?.stringValue.map { " · \($0)" } ?? ""))
                        }
                    }
                }
            }
        }
        .fixedSize()
    }
}

/// Adding a Claude account (multi-account spec, step 2): a `~/.claude-<nom>` folder, configuration shared
/// from a profile, then a terminal tab to log in. Rare: a sheet rather than a form always
/// open at the top of Settings.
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
                Text("Add a Claude account").font(Typo.viewTitle)
                Text("One folder per account: each keeps its sign-in, the configuration is shared.")
                    .font(Typo.secondary).foregroundStyle(.secondary)
            }
            .padding([.horizontal, .top], 20)
            Form {
                Section {
                    TextField("Name (folder ~/.claude-<name>)", text: $newName, prompt: Text("work"))
                    Picker("Share the configuration of", selection: Binding(get: { shareFrom ?? -1 }, set: { shareFrom = $0 < 0 ? nil : $0 })) {
                        Text("No profile").tag(Int64(-1))
                        ForEach(profiles, id: \.id) { p in Text(p.displayLabel).tag(p.id) }
                    }
                } footer: {
                    SettingsNote {
                        Text("Skills, agents, commands, CLAUDE.md and project memory are shared by link; settings.json is copied; missing MCP servers are added. Nothing is overwritten.")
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
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(working ? "Creating…" : "Create and sign in") { create() }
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
                done(.ok(L(format: "Profile %@ created. A terminal tab is open: sign in with the other account when Claude Code asks.", r["label"]?.stringValue ?? newName)))
                dismiss()
            }
            working = false
        }
    }
}

/// Second quota channel, installed only on explicit action. Token sampling is the default source.
struct StatuslineRow: View {
    @EnvironmentObject var model: AppModel
    let card: QuotaCardData
    @State private var confirm = false
    @State private var result: String?

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Quota reading through the statusline")
                Text(card.statusline
                     ? "Installed: the original statusline still shows, behind the reading."
                     : "Second channel, in case reading by token stops. Adds a relay to this profile's settings.json that keeps your statusline (a backup copy is kept). Quotas then arrive with each Claude Code reply.")
                    .font(Typo.secondary).foregroundStyle(.secondary)
                if let result { Text(result).font(Typo.secondary).foregroundStyle(.secondary) }
            }
            Spacer()
            Button(card.statusline ? "Remove" : "Install…") { confirm = true }
        }
        .confirmationDialog(card.statusline ? "Remove the reading and restore the original statusline?" : "Install the statusline reading on \(card.label)?",
                            isPresented: $confirm) {
            Button(card.statusline ? "Remove" : "Install") {
                let on = !card.statusline
                Task {
                    if let r = await model.act("quota.statusline.install", ["profile": .int(card.profileID), "enabled": .bool(on)],
                                               onRefused: { result = L(format: "Failed: %@", $0) }) {
                        if on {
                            result = r["chained"]?.stringValue.map { L(format: "Chained to: %@", $0) } ?? L("No original statusline.")
                        } else {
                            result = L("Original statusline restored.")
                        }
                    }
                    model.refreshQuotas()
                }
            }
        } message: {
            Text("File: \(card.configDir)/settings.json")
        }
    }
}

@MainActor
final class HibernationSettingsModel: ObservableObject {
    @Published var enabled = false
    @Published var observe = false
    @Published var idleHours = 24.0
    @Published var keepRecent = 5
    @Published var policy = HibernationLevel.balanced.rawValue
    @Published var adaptive = true
    @Published var sensitivity = "normal"
    @Published var floorMinutes = 30.0
    @Published var keepFloor = 3
    /// Not a hibernation rule (`ScheduledWake.keepOnCloseKey`): it applies with automatic sleep off too.
    @Published var keepOnClose = true
    @Published var now: Snapshot?
    @Published var lastRun: String?
    @Published var message: SettingsMessage?
    @Published var loaded = false
    /// Values read from the daemon: an `onChange` triggered by loading writes nothing back.
    private var server: [String: JSONValue] = [:]

    /// A single daemon reading (`hibernation.preview`) for the whole "En ce moment" section: pressure, applied
    /// rules, budget and sessions to put to sleep come from the same instant and cannot contradict each other.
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

    var memoryRule: Bool { policy != HibernationLevel.hoursPolicy }
    var level: HibernationLevel { HibernationSettings.level(policy) }
    /// Idle delay when calm: that of the chosen budget, or the fixed delay.
    var calmHours: Double { memoryRule ? level.minIdleHours : idleHours }
    var nominalBudget: Int64 { Int64(Double(ProcessInfo.processInfo.physicalMemory) * level.fraction) }

    func load(_ model: AppModel) {
        Task {
            guard let v = try? await model.client.call("settings.get") else { return }
            enabled = v["hibernation.enabled"]?.boolValue ?? true
            observe = v["hibernation.mode"]?.stringValue == "observe"
            idleHours = v["hibernation.idle_hours"]?.doubleValue ?? 24
            keepRecent = Int(v["hibernation.keep_recent"]?.intValue ?? 5)
            policy = v["hibernation.policy"]?.stringValue ?? HibernationLevel.balanced.rawValue
            adaptive = v["hibernation.adaptive"]?.boolValue ?? true
            sensitivity = v["hibernation.sensitivity"]?.stringValue ?? "normal"
            floorMinutes = v["hibernation.floor_minutes"]?.doubleValue ?? 30
            keepFloor = Int(v["hibernation.keep_floor"]?.intValue ?? 3)
            keepOnClose = v[ScheduledWake.keepOnCloseKey]?.boolValue ?? true
            server = [ScheduledWake.keepOnCloseKey: .bool(keepOnClose),
                      "enabled": .bool(enabled), "mode": .string(observe ? "observe" : "act"), "idle_hours": .double(idleHours),
                      "keep_recent": .int(Int64(keepRecent)), "policy": .string(policy), "adaptive": .bool(adaptive),
                      "sensitivity": .string(sensitivity), "floor_minutes": .double(floorMinutes), "keep_floor": .int(Int64(keepFloor))]
            if let lr = v["hibernation.last_run"], lr != .null {
                let date = Format.date(lr["at"]?.intValue)
                lastRun = lr["mode"]?.stringValue == "observe"
                    ? L(format: "Last pass: %@, %lld would have been put to sleep (report: agco hibernate --report)", date,
                        Int64((lr["candidates"]?.arrayValue ?? []).filter { $0["reason"] == nil || $0["reason"] == .null }.count))
                    : L(format: "Last pass: %@, %lld put to sleep", date, Int64((lr["slept"]?.stringArray ?? []).count))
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

    func setKeepOnClose(_ model: AppModel, _ on: Bool) {
        let key = ScheduledWake.keepOnCloseKey
        guard loaded, server[key] != .bool(on) else { return }
        server[key] = .bool(on)
        Task { await model.act("settings.set", ["key": .string(key), "value": .bool(on)], onRefused: { self.message = .failure($0) }) }
    }

    func refresh(_ model: AppModel) async {
        var params: [String: JSONValue] = ["keep_recent": .int(Int64(keepRecent)), "policy": .string(policy)]
        if policy == HibernationLevel.hoursPolicy { params["idle_hours"] = .double(idleHours) }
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

/// Settings › Hibernation, in four blocks: the switch, the rules, their tightening under memory pressure
/// (each rule when calm and under maximum pressure, side by side), and the current state, from a single reading.
struct HibernationSettings: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var h = HibernationSettingsModel()

    enum Auto: Hashable { case off, observe, on }

    static func level(_ policy: String) -> HibernationLevel { HibernationLevel(rawValue: policy) ?? .balanced }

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
        case .off: L("No session is put to sleep automatically.")
        case .observe: L("Passes note what they would put to sleep, without putting anything to sleep. Report: agco hibernate --report.")
        case .on: L("Idle sessions are put to sleep to free their memory, following the rules below.")
        }
    }

    static func explain(_ policy: String) -> String {
        let l = level(policy)
        let min = PressureTable.delay(l.minIdleHours)
        guard let max = l.maxIdleHours else {
            return L(format: "Over this budget, sessions idle for at least %@ are put to sleep, most idle first, until usage is back to 80%% of the budget. Under it, nothing is put to sleep.", min)
        }
        let maxText = max >= 24 ? (max == 24 ? L("1 day") : L(format: "%lld days", Int64(max / 24))) : PressureTable.delay(max)
        return L(format: "Over this budget, sessions idle for at least %@ are put to sleep, most idle first, until usage is back to 80%% of the budget. Under it, only those idle for more than %@ are.", min, maxText)
    }

    /// "30 % de la RAM · 7,2 Go"; the three former settings keep their name in front.
    static func levelLabel(_ policy: String) -> String {
        let l = level(policy)
        let bytes = Format.bytes(Int64(Double(ProcessInfo.processInfo.physicalMemory) * l.fraction))
        let base = L(format: "%lld%% of RAM · %@", Int64(l.percent), bytes)
        switch l.percent {
        case 15: return L("Thrifty") + " · " + base
        case 25: return L("Balanced") + " · " + base
        case 40: return L("Generous") + " · " + base
        default: return base
        }
    }

    static func explainSensitivity(_ s: String) -> String {
        let (calm, full): (Int64, Int64) = switch s { case "gentle": (35, 10); case "strong": (65, 25); default: (50, 15) }
        return L(format: "Pressure rises when free memory per macOS drops below %lld%%, and peaks below %lld%% (or as soon as macOS raises an alert). In between, each rule slides from its calm value to its full-pressure value.", calm, full)
    }

    static func keepLabel(_ n: Int) -> String {
        switch n {
        case 0: L("Protect no recent session")
        case 1: L("Keep the most recent session")
        default: L(format: "Keep the %lld most recent sessions", Int64(n))
        }
    }

    var body: some View {
        Form {
            Section {
                Picker("Automatic sleep", selection: auto) {
                    Text("Off").tag(Auto.off)
                    Text("Observe").tag(Auto.observe)
                    Text("On").tag(Auto.on)
                }
                .pickerStyle(.segmented)
                Text(Self.autoCaption(auto.wrappedValue)).font(Typo.secondary).foregroundStyle(.secondary)
            }

            Section {
                Picker("When to put to sleep", selection: Binding(
                    get: { h.memoryRule ? "memory" : HibernationLevel.hoursPolicy },
                    set: { h.policy = $0 == HibernationLevel.hoursPolicy ? HibernationLevel.hoursPolicy : HibernationLevel.balanced.rawValue })) {
                    Text("Based on memory").tag("memory")
                    Text("After a fixed delay").tag(HibernationLevel.hoursPolicy)
                }
                .pickerStyle(.segmented)
                if h.memoryRule {
                    BudgetGauge(policy: $h.policy)
                    Text(Self.explain(h.policy)).font(Typo.secondary).foregroundStyle(.secondary)
                } else {
                    Stepper(L(format: "After %@ idle", PressureTable.delay(h.idleHours)), value: $h.idleHours, in: 1...168)
                }
                Stepper(Self.keepLabel(h.keepRecent), value: $h.keepRecent, in: 0...30)
                Text("Also never put to sleep: pinned or busy sessions, those with a running command, and those with a wake-up due within the hour or that sleep would cancel. A session with a later wake-up sleeps until then: Agent Companion reopens it for it.")
                    .font(Typo.secondary).foregroundStyle(.secondary)
            } header: {
                SectionHeading("Rules", "What decides, in normal conditions, which idle sessions are put to sleep.")
            }
            .disabled(!h.enabled)

            Section {
                Toggle("Tighten the rules when memory runs low", isOn: $h.adaptive)
                if h.adaptive {
                    Picker("Responsiveness", selection: $h.sensitivity) {
                        Text("Gentle").tag("gentle")
                        Text("Normal").tag("normal")
                        Text("Strong").tag("strong")
                    }
                    .pickerStyle(.segmented)
                    Text(Self.explainSensitivity(h.sensitivity)).font(Typo.secondary).foregroundStyle(.secondary)
                    PressureTable(h: h)
                } else {
                    Text("The same rules, whatever the free memory.").font(Typo.secondary).foregroundStyle(.secondary)
                }
            } header: {
                SectionHeading("Under memory pressure", "When the Mac runs low on memory, the rules above get stricter: sessions are put to sleep sooner, and more of them.")
            }
            .disabled(!h.enabled)

            Section {
                if let n = h.now {
                    HibernationNow(n: n, h: h, auto: auto.wrappedValue)
                } else {
                    Text("Reading…").font(Typo.secondary).foregroundStyle(.secondary)
                }
                HStack {
                    if let lr = h.lastRun { Text(lr).font(Typo.secondary).foregroundStyle(.secondary) }
                    Spacer()
                    Button("History in Performance") { model.pane = .performance }
                        .buttonStyle(.link)
                }
            } header: {
                SectionHeading("Right now", "What these settings produce right now, given the Mac's current memory.")
            }
            Section {
                Toggle("Reopen a closed session for its wake-up", isOn: $h.keepOnClose)
                Text("A session whose tab you close (⌘W) while it has a one-time wake-up to come (CronCreate) is reopened two minutes before, as if you had put it to sleep. A notification tells you when you close it, with a button to leave it closed. With /exit, Claude Code asks you first: “Exit and stop tasks” cancels the wake-up.")
                    .font(Typo.secondary).foregroundStyle(.secondary)
            } header: {
                SectionHeading("Scheduled wake-ups", "Sessions Claude Code has to wake at a given time.")
            }
            KeepAwakeSection()
        }
        .formStyle(.grouped)
        .onChange(of: h.keepOnClose) { _, v in h.setKeepOnClose(model, v) }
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
        // The reading follows the daemon's measurement (one pressure sample per minute, smoothed over 5 min) while the page is open.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                await h.refresh(model)
            }
        }
        .settingsToast($h.message)
    }
}

/// Hibernation memory budget gauge: from 10 to 50 % of RAM in steps of 5. The higher the budget,
/// the longer sessions are kept; the delays follow `HibernationLevel`.
struct BudgetGauge: View {
    @Binding var policy: String
    @Environment(\.theme) private var theme

    private var percent: Double { Double(HibernationSettings.level(policy).percent) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Session memory budget")
                Spacer()
                Text(HibernationSettings.levelLabel(policy)).foregroundStyle(theme.muted).monospacedDigit()
            }
            Slider(value: Binding(get: { percent }, set: { policy = HibernationLevel(percent: Int($0.rounded())).rawValue }),
                   in: 10...50, step: 5) {
                EmptyView()
            } minimumValueLabel: {
                Text("Thrifty").font(Typo.secondary)
            } maximumValueLabel: {
                Text("Generous").font(Typo.secondary)
            }
            .labelsHidden()
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(HibernationSettings.levelLabel(policy))
    }
}

/// Each rule when calm and under maximum pressure, side by side. The maximum-pressure values of the delay and
/// of kept sessions are set here; the budget and the pass frequency follow on their own.
struct PressureTable: View {
    @ObservedObject var h: HibernationSettingsModel

    static func delay(_ hours: Double) -> String {
        let m = Int64((hours * 60).rounded())
        if m < 60 { return L(format: "%lld min", m) }
        return m % 60 == 0 ? L(format: "%lld h", m / 60) : L(format: "%lld h %02lld", m / 60, m % 60)
    }

    static func every(_ minutes: Double) -> String { L(format: "every %lld min", Int64(minutes.rounded())) }

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 10) {
            GridRow {
                Color.clear.frame(width: 1, height: 1)
                Text("Calm").font(Typo.secondary).foregroundStyle(.secondary)
                Text("Full pressure").font(Typo.secondary).foregroundStyle(.secondary)
            }
            Divider().gridCellUnsizedAxes(.horizontal)
            GridRow {
                Text("Sleep after")
                Text(Self.delay(h.calmHours)).monospacedDigit()
                HStack(spacing: 6) {
                    Text(Self.delay(min(h.floorMinutes / 60, h.calmHours))).monospacedDigit()
                    Stepper("", value: $h.floorMinutes, in: 15...120, step: 15).labelsHidden()
                        .accessibilityLabel(Text("Delay at full pressure"))
                }
            }
            GridRow {
                Text("Recent sessions kept")
                Text("\(h.keepRecent)").monospacedDigit()
                HStack(spacing: 6) {
                    Text("\(min(h.keepFloor, h.keepRecent))").monospacedDigit()
                    Stepper("", value: $h.keepFloor, in: 0...max(0, h.keepRecent)).labelsHidden()
                        .accessibilityLabel(Text("Sessions kept at full pressure"))
                }
            }
            if h.memoryRule {
                GridRow {
                    Text("Memory budget")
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

/// Current state, from a single reading: pressure, session memory against the budget, applied rules,
/// sessions the next pass would put to sleep.
struct HibernationNow: View {
    @Environment(\.theme) private var theme
    let n: HibernationSettingsModel.Snapshot
    @ObservedObject var h: HibernationSettingsModel
    let auto: HibernationSettings.Auto

    var pressureTint: Color { n.pressure >= 0.75 ? theme.bad : n.pressure >= 0.4 ? theme.warn : theme.ok }

    var source: String {
        guard let f = n.freePct.map(Int64.init) else { return L("Free memory unknown: macOS does not report it.") }
        return switch n.macosLevel {
        case 4...: L(format: "%lld%% free memory per macOS, which reports a critical alert", f)
        case 2...: L(format: "%lld%% free memory per macOS, which reports an alert", f)
        default: L(format: "%lld%% free memory per macOS", f)
        }
    }

    var budgetNote: String {
        guard let budget = n.budget else { return "" }
        let live = n.live == 1 ? L("1 live session") : L(format: "%lld live sessions", Int64(n.live))
        if budget < h.nominalBudget * 99 / 100 {
            return L(format: "%@. Budget brought down from %@ to %@ by pressure.", live, Format.bytes(h.nominalBudget), Format.bytes(budget))
        }
        return live + "."
    }

    var rules: String {
        L(format: "At this pressure: sleep after %@ idle, keep the %lld most recent, one pass %@.",
          PressureTable.delay(n.applied.hours), Int64(n.applied.keep), PressureTable.every(n.applied.intervalMinutes))
    }

    var verdict: String {
        let c = n.toSleep.count
        switch auto {
        case .off: return L("Automatic sleep is off: nothing will be put to sleep")
        case .observe:
            return c == 0 ? L("No session would be put to sleep") : c == 1 ? L("1 session would be put to sleep")
                : L(format: "%lld sessions would be put to sleep", Int64(c))
        case .on:
            return c == 0 ? L("No session to put to sleep") : c == 1 ? L("1 session to put to sleep at the next pass")
                : L(format: "%lld sessions to put to sleep at the next pass", Int64(c))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Memory pressure")
                Spacer()
                Text(QuotaText.percent((n.pressure * 100).rounded())).monospacedDigit().fontWeight(.semibold).foregroundStyle(pressureTint)
            }
            ProgressView(value: min(1, max(0, n.pressure))).tint(pressureTint)
                .accessibilityLabel(Text("Memory pressure"))
                .accessibilityValue(Text(QuotaText.percent((n.pressure * 100).rounded())))
            Text(source).font(Typo.secondary).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        if let total = n.total, let budget = n.budget, budget > 0 {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Session memory")
                    Spacer()
                    Text(L(format: "%@ of %@", Format.bytes(total), Format.bytes(budget))).monospacedDigit()
                        .foregroundStyle(total > budget ? theme.warn : theme.muted)
                }
                ProgressView(value: min(1, Double(total) / Double(budget))).tint(total > budget ? theme.warn : theme.ok)
                    .accessibilityLabel(Text("Session memory against the budget"))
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

/// Settings › Terminal: the app for new tabs and its automation permissions. Moved out of
/// Settings › Daemon, where nobody looked for it: it is what is used to go to a session's tab, wake a
/// sleeping session and add an account.
struct TerminalSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var permission = "?"
    @State private var terminalPermission = "?"
    @State private var terminalSetting = "auto"
    @State private var preferred = "iterm"
    @State private var itermInstalled = true
    @State private var message: SettingsMessage?
    @State private var installingToolbelt = false

    var body: some View {
        Form {
            Section {
                // Written on selection only: rereading the state through `refresh` does not send the setting back to the daemon.
                Picker("Terminal for new tabs", selection: Binding(get: { terminalSetting }, set: { new in
                    terminalSetting = new
                    Task { await model.act("settings.set", ["key": "terminal.app", "value": .string(new)], onRefused: { message = .failure($0) }); refresh() }
                })) {
                    Text(itermInstalled ? "Automatic (iTerm2)" : "Automatic (Terminal)").tag("auto")
                    Text("iTerm2").tag("iterm")
                    Text("Terminal").tag("terminal")
                }
            } footer: {
                SettingsNote {
                    Text("Used to go to a session's tab, wake a sleeping session and add an account. With Terminal, a resumed session opens in a new window, and the resume command of a sleeping session is shown instead of being typed.")
                }
            }
            Section {
                HStack {
                    Text("Agent Companion panel in iTerm2's toolbelt")
                    Spacer()
                    Button(installingToolbelt ? "Adding…" : "Add") { installToolbelt() }
                        .disabled(installingToolbelt || !itermInstalled)
                }
            } header: {
                Text("iTerm2 toolbelt")
            } footer: {
                SettingsNote {
                    Text("A column on the right of iTerm2 windows: open and sleeping sessions, cache countdown, quotas. Needs iTerm2's Python API (iTerm2 › Settings › General › Magic). Then show it with View › Show Toolbelt.")
                }
            }
            Section {
                PermissionRow(app: "iTerm2", permission: permission) { refresh(ask: "iterm") }
                PermissionRow(app: "Terminal", permission: terminalPermission) { refresh(ask: "terminal") }
            } header: {
                Text("Automation permissions")
            } footer: {
                SettingsNote {
                    Text("macOS asks for consent once per application, and only while it is running. Without permission for the daemon, the app runs the scripts itself, with its own.")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { refresh() }
        .settingsToast($message)
    }

    /// Registration with iTerm2 from the app: the app has the automation permission the cookie request needs.
    func installToolbelt() {
        installingToolbelt = true
        Task {
            defer { installingToolbelt = false }
            guard let url = try? await model.client.call("toolbelt.url")["url"]?.stringValue, !url.isEmpty else {
                message = .failure(L("The daemon is not responding: action not possible.")); return
            }
            do {
                try await Task.detached { try ITermToolbelt.install(url: url) }.value
                message = .ok(L("Added to iTerm2's toolbelt. Show it with View › Show Toolbelt."))
            } catch {
                message = .failure("\(error)")
            }
        }
    }

    static func label(_ permission: String, app: String) -> String {
        switch permission {
        case "granted": return L("granted")
        case "denied": return L("denied (System Settings › Privacy › Automation)")
        case "a_demander": return L("not requested yet")
        case "iterm_ferme": return L(format: "%@ is not running", app)
        default: return permission
        }
    }

    static func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") { NSWorkspace.shared.open(url) }
    }

    /// `ask`: app to request permission for (`iterm` or `terminal`), otherwise a plain reread.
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

/// An automation permission: its state as an icon and a word (not color alone), and the action that
/// moves it forward. A denied permission is not asked again: macOS does not ask twice, you have to go
/// through System Settings.
private struct PermissionRow: View {
    @Environment(\.theme) private var theme
    let app: String
    let permission: String
    let ask: () -> Void

    private var look: (symbol: String, tint: Color, text: String) {
        switch permission {
        case "granted": return ("checkmark.circle.fill", theme.ok, L("granted"))
        case "denied": return ("xmark.octagon.fill", theme.bad, L("denied"))
        case "a_demander": return ("exclamationmark.circle.fill", theme.warn, L("not requested yet"))
        case "iterm_ferme": return ("moon.zzz", theme.muted, L("not running, cannot check"))
        default: return ("questionmark.circle", theme.muted, L("status unknown"))
        }
    }

    var body: some View {
        LabeledContent {
            HStack(spacing: 10) {
                Label { Text(look.text) } icon: { Image(systemName: look.symbol).foregroundStyle(look.tint) }
                if permission == "a_demander" { Button("Ask", action: ask) }
                if permission == "denied" { Button("Open System Settings") { TerminalSettings.openAutomationSettings() } }
            }
        } label: {
            Text(app)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Settings › Daemon: its state in one sentence, the details, then maintenance, advanced features and the
/// transcript lines the indexer could not read.
struct DaemonSettings: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.theme) private var theme
    @State private var errors: [(String, Int)] = []
    @State private var reindexing = false
    @State private var message: SettingsMessage?
    /// Anonymous daily ping (`UsagePing.enabledKey`, on unless turned off).
    @State private var usagePing = true

    private var summary: String {
        guard model.daemonConnected else { return L("Views are no longer updating. Restart it; if it does not come back, check the registration below.") }
        guard let st = model.status else { return L("Connected, reading the status.") }
        return L(format: "Version %@ · %@ sessions and %@ messages indexed", "\(st.daemon_version)", st.sessions.formatted(), st.messages.formatted())
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: model.daemonConnected ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 22)).foregroundStyle(model.daemonConnected ? theme.ok : theme.bad)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.daemonConnected ? "The daemon is running" : "The daemon is unreachable").font(.headline)
                        Text(summary).font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button("Restart the daemon") { model.restartDaemon() }
                }
                .padding(.vertical, 2)
                if DaemonManager.needsApproval {
                    LabeledContent {
                        Button("Open System Settings") { SMAppService.openSystemSettingsLoginItems() }
                    } label: {
                        Label("macOS is waiting for your approval to launch the daemon at login (General › Login Items).", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(theme.warn)
                    }
                }
            }
            Section {
                Toggle("Send anonymous usage statistics", isOn: Binding(get: { usagePing }, set: { on in
                    usagePing = on
                    Task { await model.act("settings.set", ["key": .string(UsagePing.enabledKey), "value": .bool(on)], onRefused: { message = .failure($0) }) }
                }))
            } footer: {
                SettingsNote {
                    Text("Once a day: the app version, the macOS version, a random identifier for this Mac, and a few rounded counts (followed profiles, sessions this week, bus on or off). Never a name, a path, a session title or any content. Sent to PostHog (EU), without the IP address. Details in docs/privacy.md.")
                }
            }
            .onAppear {
                let v = (try? model.openDB()?.read { try String.fetchOne($0, sql: "SELECT value FROM settings WHERE key=?", arguments: [UsagePing.enabledKey]) }) ?? nil
                usagePing = v != "false"
            }
            Section("Details") {
                LabeledContent("Registration", value: model.registration)
                if let st = model.status {
                    LabeledContent("Version", value: st.daemon_build.map {
                        L(format: "%@ (build %@) · protocol %@", st.daemon_version, $0, "\(st.protocol_version)")
                    } ?? L(format: "%@ · protocol %@", "\(st.daemon_version)", "\(st.protocol_version)"))
                    LabeledContent("Schema", value: "\(st.schema_version)")
                    LabeledContent("Signature", value: st.signed_identity ?? L("unsigned"))
                    LabeledContent("Database") {
                        Text(Format.path(st.database)).font(Typo.monoSmall).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                            .help(st.database)
                    }
                }
            }
            Section("Maintenance") {
                LabeledContent {
                    Button(reindexing ? "Reindexing…" : "Reindex everything") { reindex() }
                        .disabled(reindexing || !model.daemonConnected)
                } label: {
                    Text("Session index")
                    Text("Rereads from the start the transcripts still on disk. Sessions whose file has disappeared keep their archive.")
                }
                LabeledContent {
                    Button("Export a diagnostic…") { exportDiagnostic() }.disabled(!model.daemonConnected)
                } label: {
                    Text("Diagnostic")
                    Text("To report a problem: versions, profiles, settings and the end of the logs, with no transcript, token or email.")
                }
            }
            Section {
                if errors.isEmpty { Text("None.").foregroundStyle(.secondary) }
                ForEach(errors, id: \.0) { e in LabeledContent(e.0, value: "\(e.1)") }
            } header: {
                Text("Unread transcript lines")
            } footer: {
                SettingsNote {
                    Text("Transcript lines the indexer could not read, grouped by reason.")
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
            message = .ok(L(format: "Reindex finished: %lld files reread, %lld errors, in %@ s.",
                            r["files"]?.intValue ?? 0, r["errors"]?.intValue ?? 0, seconds.formatted(.number.precision(.fractionLength(1)))))
            loadErrors()
        }
    }

    func exportDiagnostic() {
        Task {
            guard let text = try? await model.client.call("daemon.diagnostic")["text"]?.stringValue else {
                message = .failure(L("The daemon returned no diagnostic."))
                return
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "agent-companion-diagnostic-\(Date().formatted(.iso8601.year().month().day())).txt"
            panel.allowedContentTypes = [.plainText]
            guard panel.runModal() == .OK, let url = panel.url else { return }
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                message = .ok(L(format: "Diagnostic written: %@. Read it before sending it.", url.lastPathComponent))
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { message = .failure(L(format: "Failed: %@", error.localizedDescription)) }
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

/// The other sleep: the Mac's. The daemon can keep it from idle-sleeping while a session works (`AwakeKeeper`).
struct KeepAwakeSection: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.theme) private var theme
    @State private var enabled = false
    @State private var held = false
    @State private var working = 0

    var body: some View {
        Section {
            Toggle("Keep the Mac awake while a session works", isOn: Binding(get: { enabled }, set: { v in
                enabled = v
                Task {
                    await model.act("settings.set", ["key": "awake.while_working", "value": .bool(v)])
                    refresh()
                }
            }))
            if enabled {
                HStack(spacing: 8) {
                    Image(systemName: held ? "cup.and.saucer.fill" : "moon.zzz").foregroundStyle(held ? theme.warn : theme.muted)
                        .accessibilityHidden(true)
                    Text(held ? (working == 1 ? L("Kept awake: 1 session is working") : L(format: "Kept awake: %lld sessions are working", Int64(working)))
                              : L("No session is working: the Mac sleeps as usual"))
                        .font(Typo.secondary).foregroundStyle(.secondary)
                }
            }
        } header: {
            SectionHeading("This Mac", "Claude Code already keeps the Mac awake during its turns, so this is rarely needed. Idle sleep only: closing the lid or choosing Sleep still puts the Mac to sleep, and the display still turns off. Released 2 minutes after the last session stops working.")
        }
        .onAppear { refresh() }
    }

    private func refresh() {
        Task {
            guard let r = try? await model.client.call("awake.status") else { return }
            enabled = r["enabled"]?.boolValue ?? false
            held = r["held"]?.boolValue ?? false
            working = Int(r["working"]?.intValue ?? 0)
        }
    }
}
