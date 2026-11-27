import AgtCore
import AppKit
import SwiftUI
import UserNotifications

/// Assistant de premier lancement (feuille de route B1) : profils suivis, terminal et notifications,
/// hibernation, commande `agco`, plusieurs comptes. Les quotas partent sur le jeton de Claude Code, sans étape :
/// le relais de statusline reste dans Réglages › Profils. L'hibernation, elle, se choisit ici : une installation
/// neuve observe et n'endort rien avant ce choix. Montré une fois sur une installation neuve, rouvrable par le
/// menu Aide. Chaque étape agit par les mêmes méthodes du démon que les Réglages.
struct OnboardingSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State var step: Step = .bienvenue

    enum Step: Int, CaseIterable {
        case bienvenue, profils, terminal, hibernation, commande
        var title: String {
            switch self {
            case .bienvenue: return L("Bienvenue")
            case .profils: return L("Profils Claude Code")
            case .terminal: return L("Terminal et notifications")
            case .hibernation: return L("Sessions inactives")
            case .commande: return L("Commande et comptes")
            }
        }
    }

    /// À montrer : installation neuve, assistant jamais terminé, profils jamais choisis.
    static var needed: Bool {
        !UserDefaults.standard.bool(forKey: "onboardingDone") && !UserDefaults.standard.bool(forKey: "profilesChosen")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(step.title).font(.title2.weight(.semibold))
                Spacer()
                Text("\(step.rawValue + 1) / \(Step.allCases.count)").font(Typo.secondary).foregroundStyle(.secondary)
            }
            .padding([.horizontal, .top], 24)
            .padding(.bottom, 8)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch step {
                    case .bienvenue: WelcomeStep()
                    case .profils: ProfilesStep()
                    case .terminal: TerminalStep()
                    case .hibernation: HibernationStep()
                    case .commande: CommandStep()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            Divider()
            HStack {
                Button("Plus tard") { finish() }
                Spacer()
                if step != .bienvenue {
                    Button("Précédent") { step = Step(rawValue: step.rawValue - 1) ?? .bienvenue }
                }
                if step == .commande {
                    Button("Terminer") { finish() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Continuer") { advance() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
        }
        .frame(width: 640, height: 620)
        .background(theme.bg)
    }

    private func advance() {
        // Passer l'étape des profils vaut choix : les profils cochés restent suivis.
        if step == .profils { UserDefaults.standard.set(true, forKey: "profilesChosen") }
        step = Step(rawValue: step.rawValue + 1) ?? .commande
    }

    private func finish() {
        UserDefaults.standard.set(true, forKey: "onboardingDone")
        dismiss()
    }
}

private struct Paragraph: View {
    let text: Text
    init(_ text: LocalizedStringKey) { self.text = Text(text) }
    /// Texte déjà traduit (composé par `L(format:)`).
    init(verbatim text: String) { self.text = Text(verbatim: text) }
    var body: some View {
        text.font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

private struct WelcomeStep: View {
    var body: some View {
        Text("Agent Companion suit tes sessions Claude Code : il les retrouve, les endort pour libérer la mémoire, les réveille au même point et montre ce qui reste de tes quotas.")
            .fixedSize(horizontal: false, vertical: true)
        VStack(alignment: .leading, spacing: 8) {
            Label("Il lit les transcripts et les fichiers de compte des dossiers ~/.claude* que tu choisis de suivre.", systemImage: "doc.text.magnifyingglass")
            Label("Tout reste sur ce Mac, dans ~/Library/Application Support/AgentCompanion. Aucun transcript n'est modifié.", systemImage: "lock")
            Label("Le relevé des quotas interroge Anthropic avec le jeton de Claude Code. Le reste ne part que vers les fournisseurs LLM que tu configures pour les résumés.", systemImage: "network")
        }
        .font(Typo.secondary)
        Paragraph("Les étapes suivantes règlent le minimum : quels profils suivre, quel terminal piloter, s'il faut endormir les sessions inactives, et la commande agco. Les quotas sont relevés par le jeton de Claude Code. Un second canal, le relais de statusline, est dans Réglages › Profils.")
    }
}

private struct ProfilesStep: View {
    @EnvironmentObject var model: AppModel
    @State private var several: Bool?
    var profiles: [ProfileRow] { model.profiles.filter { $0.agent == "claude-code" } }
    /// Comptes distincts déjà connectés dans les dossiers suivis.
    var distinctAccounts: Int { Set(profiles.filter(\.enabled).compactMap(\.accountUUID)).count }

    var body: some View {
        Picker("Utilises-tu plusieurs comptes Claude ?", selection: $several) {
            Text("Oui").tag(Bool?.some(true))
            Text("Non").tag(Bool?.some(false))
        }
        .pickerStyle(.segmented)
        .fixedSize()
        if several == true { multiAccount }
        Divider()
        Paragraph("Un profil est un dossier de configuration de Claude Code (~/.claude, ou un CLAUDE_CONFIG_DIR). Chaque compte Claude a le sien. Un profil non suivi n'est pas lu.")
        if profiles.isEmpty {
            Text(model.daemonConnected
                 ? "Aucun profil trouvé. Lance Claude Code une première fois dans un terminal, puis reviens ici."
                 : "Le démon ne répond pas encore. S'il reste injoignable, regarde Réglages › Démon.")
        }
        profileToggles
    }

    /// Plusieurs comptes : séparer un dossier qui change de compte, sinon dire que c'est fait, sinon en ajouter un.
    @ViewBuilder private var multiAccount: some View {
        if let w = model.accountSwitches.first {
            Paragraph("\(AccountSwitch.shorten(w.configDir)) a vu \(w.otherName) puis \(w.currentName) : tu te reconnectes à chaque changement. Claude Code garde une connexion par dossier ; avec un dossier par compte, les deux restent connectés. Les sessions déjà là ne bougent pas.")
            AccountSplitForm(sw: w, source: profiles.first { $0.id == w.profileID })
        } else if distinctAccounts > 1 {
            Paragraph("Tes comptes ont déjà chacun leur dossier : rien à créer. La fonction claude du shell, à la dernière étape, choisit le compte à chaque lancement.")
        } else {
            Paragraph("Chaque compte a son dossier ~/.claude-<nom>. On en crée un pour l'autre compte, avec ta configuration partagée, et Claude Code y demande la connexion une seule fois. Le compte déjà connecté reste dans son dossier.")
            AccountSplitForm(sw: nil, source: profiles.first { $0.enabled && $0.accountUUID != nil } ?? profiles.first)
        }
    }

    @ViewBuilder private var profileToggles: some View {
        ForEach(profiles, id: \.id) { p in
            Toggle(isOn: Binding(get: { p.enabled }, set: { on in
                UserDefaults.standard.set(true, forKey: "profilesChosen")
                Task { await model.act("profiles.set", ["id": .int(p.id), "enabled": .bool(on)]) }
            })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(p.displayLabel)
                    Text("\(p.configDir) · \(p.accountEmail ?? (p.accountUUID == nil ? "aucun compte connecté" : "compte connecté"))")
                        .font(Typo.secondary).foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct TerminalStep: View {
    @EnvironmentObject var model: AppModel
    @State private var setting = "auto"
    @State private var itermInstalled = true
    @State private var permission: [String: String] = [:]
    @State private var running: [String: Bool] = [:]
    @State private var notifications = "?"
    @State private var notifStatus: UNAuthorizationStatus = .notDetermined

    var chosen: String { setting == "auto" ? (itermInstalled ? "iterm" : "terminal") : setting }
    var appName: String { chosen == "iterm" ? "iTerm2" : "Terminal" }

    var body: some View {
        Paragraph("Pour aller à l'onglet d'une session, la reprendre ou ouvrir la connexion d'un nouveau compte, l'app pilote ton terminal par AppleScript.")
        Picker("Terminal", selection: $setting) {
            Text(itermInstalled ? "Automatique (iTerm2)" : "Automatique (Terminal)").tag("auto")
            if itermInstalled { Text("iTerm2").tag("iterm") }
            Text("Terminal").tag("terminal")
        }
        .onChange(of: setting) { _, new in
            Task { await model.act("settings.set", ["key": "terminal.app", "value": .string(new)]); await refresh(ask: false) }
        }
        HStack {
            Text("Autorisation de piloter \(appName) : \(TerminalSettings.label(permission[chosen] ?? "?", app: appName))")
            Spacer()
            if running[chosen] == false {
                Button("Ouvrir \(appName)") {
                    let id = chosen == "iterm" ? "com.googlecode.iterm2" : "com.apple.Terminal"
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                        NSWorkspace.shared.openApplication(at: url, configuration: .init()) { _, _ in
                            Task { @MainActor in try? await Task.sleep(for: .seconds(1)); await refresh(ask: false) }
                        }
                    }
                }
            } else if permission[chosen] != "granted" {
                Button("Autoriser…") { Task { await refresh(ask: true) } }
            }
        }
        if chosen == "terminal" {
            Paragraph("Avec Terminal, une session reprise s'ouvre dans une nouvelle fenêtre, et la commande de reprise d'une session endormie s'affiche dans son onglet. La recréation des onglets après un redémarrage demande iTerm2.")
        }
        Divider()
        HStack {
            Text("Notifications : \(notifications)")
            Spacer()
            if notifStatus == .denied {
                Button("Ouvrir Réglages Système…") { Notifier.openSystemSettings() }
            } else if notifStatus == .notDetermined {
                Button("Autoriser…") { Task { notifStatus = await Notifier.shared.requestOrOpenSettings(); describe() } }
            }
        }
        if notifStatus == .denied {
            Paragraph("macOS ne repose pas la question une fois les notifications refusées : active « Autoriser les notifications » pour Agent Companion dans la page qui s'ouvre, puis reviens ici.")
        }
        Paragraph("Elles annoncent une session endormie (avec un bouton Réveiller), un quota qui s'épuise et les messages du bus.")
            .task { await refresh(ask: false); await refreshNotifications() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                Task { await refreshNotifications() }
            }
    }

    private func refresh(ask: Bool) async {
        for app in ["iterm", "terminal"] {
            let a = ask && app == chosen
            guard let r = try? await model.client.call("iterm.status", ["app": .string(app), "ask": .bool(a)]) else { continue }
            permission[app] = r["permission"]?.stringValue
            running[app] = r["running"]?.boolValue
            if app == "iterm" {
                itermInstalled = r["installed"]?.boolValue ?? true
                if let s = r["setting"]?.stringValue, s != setting { setting = s }
            }
        }
    }

    private func refreshNotifications() async {
        guard Bundle.main.bundleIdentifier != nil else { notifications = L("indisponibles hors de l'app"); return }
        notifStatus = await Notifier.shared.status()
        describe()
    }

    private func describe() {
        switch notifStatus {
        case .authorized, .provisional, .ephemeral: notifications = L("autorisées")
        case .denied: notifications = L("refusées")
        default: notifications = L("pas encore demandées")
        }
    }
}

/// Hibernation automatique, proposée plutôt qu'imposée : une installation neuve observe, et le choix fait ici est
/// celui de Réglages › Hibernation (mêmes réglages `hibernation.enabled` et `hibernation.mode`).
private struct HibernationStep: View {
    @EnvironmentObject var model: AppModel
    @State private var choice: HibernationSettings.Auto?

    var body: some View {
        Paragraph("Une session Claude Code ouverte garde en mémoire son processus, ses serveurs MCP et ses shells, même quand elle ne fait rien. L'app peut endormir les sessions inactives quand la mémoire manque : la session s'arrête, puis reprend au même point quand tu la réveilles.")
        Picker("Sessions inactives", selection: Binding(get: { choice ?? .observe }, set: { set($0) })) {
            Text("Endormir quand la mémoire manque").tag(HibernationSettings.Auto.on)
            Text("Observer d'abord").tag(HibernationSettings.Auto.observe)
            Text("Ne rien endormir").tag(HibernationSettings.Auto.off)
        }
        .pickerStyle(.radioGroup)
        .labelsHidden()
        .disabled(choice == nil)
        Paragraph(verbatim: caption)
        Divider()
        Paragraph("Ne sont jamais endormies : les sessions les plus récentes, celles qui travaillent ou attendent ta réponse, les épinglées, celles qui exécutent une commande et celles qui ont un réveil programmé. Chaque session endormie est annoncée par une notification, avec un bouton Réveiller. Ce choix se change dans Réglages › Hibernation.")
            .task { await load() }
    }

    private var caption: String {
        switch choice ?? .observe {
        case .on:
            let level = HibernationLevel.equilibre
            return L(format: "Quand les sessions occupent plus de %lld %% de la mémoire du Mac, celles qui sont inactives depuis au moins %@ sont endormies, les plus inactives d'abord. Sur un Mac bien pourvu en mémoire, cela n'arrive presque jamais.",
                     Int64(level.percent), PressureTable.delay(level.minIdleHours))
        case .observe:
            return L("Rien n'est endormi. L'app note ce qu'elle aurait endormi, et Réglages › Hibernation en montre le bilan : de quoi décider plus tard. C'est le réglage d'une installation neuve.")
        case .off:
            return L("Aucune session n'est endormie automatiquement. Tu peux toujours en endormir une à la main.")
        }
    }

    private func load() async {
        guard let v = try? await model.client.call("settings.get") else { return }
        let enabled = v["hibernation.enabled"]?.boolValue ?? true
        choice = !enabled ? .off : v["hibernation.mode"]?.stringValue == "observe" ? .observe : .on
    }

    private func set(_ a: HibernationSettings.Auto) {
        guard choice != nil, a != choice else { return }
        choice = a
        Task {
            await model.act("settings.set", ["key": "hibernation.enabled", "value": .bool(a != .off)])
            if a != .off {
                await model.act("settings.set", ["key": "hibernation.mode", "value": .string(a == .observe ? "observe" : "act")])
            }
        }
    }
}

/// Lien `agco` dans un dossier du PATH : `~/.local/bin` par défaut, comme le README.
enum AgcoLink {
    static var helper: String { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/agco").path }
    static var home: String { NSHomeDirectory() }
    static var target: String { "\(home)/.local/bin/agco" }

    /// Premier `agco` exécutable trouvé dans les dossiers usuels.
    static func installed() -> String? {
        ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"].map { "\($0)/agco" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Le fichier du shell mentionne-t-il `~/.local/bin` ? Sinon la commande ne sera pas trouvée.
    static func pathMentioned() -> Bool {
        let rc = ShellHook.rcFile(home: home)
        let text = (try? String(contentsOfFile: rc, encoding: .utf8)) ?? ""
        return text.contains(".local/bin") || (ProcessInfo.processInfo.environment["PATH"] ?? "").contains("\(home)/.local/bin")
    }

    /// Crée le lien ; refuse d'écraser un fichier qui n'est pas un lien.
    static func install() throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: "\(home)/.local/bin", withIntermediateDirectories: true)
        if let attrs = try? fm.attributesOfItem(atPath: target) {
            guard attrs[.type] as? FileAttributeType == .typeSymbolicLink else {
                throw AgtError.refused(L(format: "%@ existe déjà et n'est pas un lien : rien n'est écrasé", target))
            }
            try fm.removeItem(atPath: target)
        }
        try fm.createSymbolicLink(atPath: target, withDestinationPath: helper)
    }
}

private struct CommandStep: View {
    @EnvironmentObject var model: AppModel
    @State private var linked: String? = AgcoLink.installed()
    @State private var pathOK = AgcoLink.pathMentioned()
    @State private var shellInstalled = ShellHook.installed(rc: ShellHook.rcFile(home: NSHomeDirectory()))
    @State private var conflict = ShellHook.conflict(rc: ShellHook.rcFile(home: NSHomeDirectory()))
    @State private var message: String?

    var enabledProfiles: Int { model.profiles.filter { $0.agent == "claude-code" && $0.enabled }.count }

    var rc: String { ShellHook.rcFile(home: NSHomeDirectory()) }
    var rcName: String { "~/" + (rc as NSString).lastPathComponent }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("La commande agco dans le terminal")
                Paragraph(linked != nil ? "Installée. Tape agco sessions dans un terminal pour voir tes sessions ; agco --help liste le reste."
                          : "Facultatif. Pour faire depuis le terminal ce que fait l'app : agco sessions, agco sleep --self, agco wake <id>.")
            }
            Spacer()
            if linked == nil {
                Button("Installer") {
                    do { try AgcoLink.install(); linked = AgcoLink.installed(); pathOK = AgcoLink.pathMentioned() }
                    catch { message = "\(error)" }
                }
            }
        }
        if linked != nil && !pathOK {
            Paragraph("Ton terminal ne la trouvera pas encore : ajoute cette ligne à \(rcName) :")
            Text("export PATH=\"$HOME/.local/bin:$PATH\"").font(Typo.mono).textSelection(.enabled)
        }
        Divider()
        Text("Tu as plusieurs comptes Claude ?")
        Paragraph("Par exemple un compte perso et un compte de travail. Plutôt que de te déconnecter et reconnecter, donne à chaque compte son dossier : tu t'y connectes une fois, et les deux restent connectés. Le bouton « Ajouter un compte Claude », dans Réglages › Profils, prépare le dossier et ouvre la connexion.")
        if enabledProfiles > 1 {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Choisir le compte quand tu tapes claude")
                    Paragraph(shellInstalled
                        ? "Installé. Dans un nouveau terminal, claude part sur le compte qui a le plus de quota restant (ou celui que tu épingles), et claude --resume <id> rouvre la session dans le compte qui la garde. Pour l'enlever : Réglages › Profils › Retirer."
                        : "Sans ça, claude part toujours sur le même compte. Avec, il part sur celui qui a le plus de quota restant, ou celui que tu épingles. Ajoute quelques lignes à \(rcName), qu'on retire d'un clic.")
                    if !shellInstalled, let line = conflict {
                        Paragraph("Attention : \(rcName) définit déjà sa propre commande claude (« \(line) »). L'installer la remplacerait, donc le bouton est désactivé.")
                    }
                }
                Spacer()
                if !shellInstalled {
                    Button("Installer") {
                        do {
                            try ShellHook.install(rc: rc, agco: AgcoLink.helper)
                            shellInstalled = true
                        } catch { message = "\(error)" }
                    }
                    .disabled(conflict != nil)
                }
            }
        }
        SettingsLink { Text("Ouvrir les Réglages…") }
        if let message { Text(message).font(Typo.secondary) }
    }
}

/// Fonctions propres à une installation qui vient des anciens scripts du mainteneur (imports de `cc-tabs`, miroirs du
/// logger Notion, comparaison avec Agent Burn, bus d'équipe `~/.agent-bus`). Cachées par défaut, sauf si l'un de
/// ces outils est présent sur la machine ; Réglages › Démon › « Fonctions avancées » les montre ou les cache.
enum AdvancedFeatures {
    static let key = "advancedFeatures"

    static var enabled: Bool {
        if let v = UserDefaults.standard.object(forKey: key) as? Bool { return v }
        let v = detected
        UserDefaults.standard.set(v, forKey: key)
        return v
    }

    /// Traces des anciens outils dans le dossier personnel.
    static var detected: Bool {
        let home = NSHomeDirectory()
        return ["/.local/state/cc-tabs", "/.claude/hooks/notion-session-logger/logger.env", "/.agent-bus",
                "/Library/Application Support/AgentBurn"].contains { FileManager.default.fileExists(atPath: home + $0) }
    }
}
