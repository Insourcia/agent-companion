import AgtCore
import AgtLLM
import AppKit
import SwiftUI

@main
enum Launcher {
    static func main() {
        // `--reregister-daemon` : réenregistre le démon sans ouvrir de fenêtre (après une recompilation
        // signée ad hoc, la contrainte de lancement de launchd vise l'ancien cdhash).
        if CommandLine.arguments.contains("--reregister-daemon") {
            let r = DaemonManager.reregister()
            print(r)
            exit(r.hasPrefix("ok") ? 0 : 1)
        }
        AgentCompanionApp.main()
    }
}

struct AgentCompanionApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel()
    @AppStorage("theme") private var themeChoice: String = ThemeChoice.graphite.rawValue
    @AppStorage("darkTheme") private var darkTheme: String = ThemeChoice.graphite.rawValue

    @AppStorage("menuBarExtra") private var menuBar = true

    var body: some Scene {
        WindowGroup("Agent Companion", id: "main") {
            ThemedRoot { RootView() }
                .environmentObject(model)
                .frame(minWidth: 960, minHeight: 560)
                .onAppear { delegate.attach(model) }
        }
        .defaultSize(width: 1440, height: 860)
        .commands {
            // Présentation › Masquer la barre latérale (⌃⌘S), au-dessus des commandes de la fiche et des infos session.
            SidebarCommands()
            AppCommands(model: model)
        }
        Settings {
            ThemedRoot { SettingsView() }
                .environmentObject(model)
        }
        MenuBarExtra(isInserted: $menuBar) {
            ThemedRoot { MenuBarPopover() }.environmentObject(model)
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Résout le thème choisi selon l'apparence du système et le contraste, puis l'injecte.
struct ThemedRoot<Content: View>: View {
    @AppStorage("theme") private var themeChoice: String = ThemeChoice.graphite.rawValue
    @AppStorage("darkTheme") private var darkTheme: String = ThemeChoice.graphite.rawValue
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewBuilder var content: () -> Content

    var theme: Theme {
        (ThemeChoice(rawValue: themeChoice) ?? .graphite)
            .resolve(colorScheme: colorScheme, darkPreference: ThemeChoice(rawValue: darkTheme) ?? .graphite)
            .increasedContrast(contrast == .increased)
    }

    var body: some View {
        content()
            .environment(\.theme, theme)
            .preferredColorScheme(themeChoice == ThemeChoice.systeme.rawValue ? nil : (theme.isDark ? .dark : .light))
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var attached = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if let dir = ProcessInfo.processInfo.environment["AGT_SNAPSHOT_DIR"] {
            if let scenes = ProcessInfo.processInfo.environment["AGT_SNAPSHOT_SCENES"] {
                SceneSnapshots.run(scenes.split(separator: ",").map(String.init), into: URL(fileURLWithPath: dir))
            } else {
                ThemeSnapshots.run(into: URL(fileURLWithPath: dir))
            }
        } else if ProcessInfo.processInfo.environment["AGT_SUPPORT_DIR"] == nil {
            // Une instance d'essai (dossier de données isolé) ne prend pas le premier plan.
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Branche le raccourci global et les notifications sur le modèle de l'app (une fois).
    func attach(_ model: AppModel) {
        guard !attached else { return }
        attached = true
        Notifier.shared.model = model
        Notifier.shared.configure()
        Notifier.shared.simulateFromEnvironment()
        HotKey.shared.action = { [weak model] in
            AppActivation.bringToFront()
            model?.pane = .sessions
            model?.focusFilterToken += 1
        }
        if UserDefaults.standard.object(forKey: "globalHotKey") as? Bool ?? true { HotKey.shared.setEnabled(true) }
    }

    /// Lien d'invitation cliqué (`agentcompanion://rejoindre?…`) : Réglages › Équipe s'ouvre, lien déjà collé.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: { InvitationLink(text: $0.absoluteString) != nil }), let model = Notifier.shared.model else { return }
        AppActivation.bringToFront()
        model.pendingInvitationLink = url.absoluteString
        model.settingsRequest = SettingsPane.equipe.rawValue
    }

    /// L'icône de barre des menus garde l'app vivante quand la fenêtre se ferme.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(UserDefaults.standard.object(forKey: "menuBarExtra") as? Bool ?? true)
    }
}

/// Recette des thèmes : `AGT_SNAPSHOT_DIR=… AgentCompanion` rend la fenêtre principale dans chaque thème en PNG,
/// par `cacheDisplay` (pas besoin de l'autorisation d'enregistrement d'écran), remet le thème d'origine et quitte.
@MainActor
enum ThemeSnapshots {
    static func run(into dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let defaults = UserDefaults.standard
        let original = defaults.string(forKey: "theme")
        let themes = [ThemeChoice.graphite, .braise, .clair]
        func shoot(_ i: Int) {
            guard i < themes.count else {
                if let original { defaults.set(original, forKey: "theme") } else { defaults.removeObject(forKey: "theme") }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
                return
            }
            defaults.set(themes[i].rawValue, forKey: "theme")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                for (n, w) in NSApp.windows.enumerated() where w.isVisible {
                    guard let v = w.contentView?.superview ?? w.contentView,
                          let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                    v.cacheDisplay(in: v.bounds, to: rep)
                    let url = dir.appendingPathComponent("theme-\(themes[i].rawValue)-\(n).png")
                    try? rep.representation(using: .png, properties: [:])?.write(to: url)
                    AgtLog.shared.info("capture \(url.lastPathComponent)")
                }
                shoot(i + 1)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { shoot(0) }
    }
}

/// Captures des vues avec les vraies données du démon, rendues par l'app elle-même (aucune autorisation
/// d'enregistrement de l'écran). `AGT_SNAPSHOT_SCENES` : `quotas`, `outils`, `fils` ou `fils:<bus>:<fil>`, `recherche:<requête>` et `extraits:<requête>` (liste des sessions pendant une recherche, en tableau ou en extraits ; `recherche:<requête>:<id>` choisit cette session et ouvre ses correspondances),
/// `sessions` ou `sessions:<id>` (fiche de cette session), `vue:fiche:<id>` (fiche entière), `vue:fiche-etroite:<id>` (400 pt, barre d'actions compacte), `vue:liste:<largeur>[:<requête>]` (liste des sessions seule à cette largeur, avec ou sans recherche), `vue:destinations`, `vue:hibernation`, `vue:equipe`, `vue:espace` (équipes dépliées), `vue:pont-mcp`, `vue:llm`, `vue:profils`, `vue:demon`, `vue:assistant:<étape 0-4>`, `vue:separer`, `vue:salle-ouvrir`, `vue:salle-collegues` (collègues à inviter, exemple), `vue:salles-invitations` et `vue:salle-accepter` (invitations reçues, exemple), `vue:demander:<id>`, `vue:envoyer:<id>` (envoi d'une session à un collègue), `vue:recevoir:<bus>:<envoi>`, `vue:barre` (libellé de la barre de menus), `vue:popover` (sa fenêtre), `salles`, `vue:quotas[:<profil>]` (fenêtre hors écran), `vue:performance[:hour|sixHours|day|week]`.
/// Fenêtre de capture : macOS ne ramène pas son cadre dans les limites de l'écran.
final class OffscreenWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor
enum SceneSnapshots {
    /// Lancement pour des captures (`AGT_SNAPSHOT_DIR`) : l'app n'envoie alors aucune action au démon.
    static let active = ProcessInfo.processInfo.environment["AGT_SNAPSHOT_DIR"] != nil

    static func capture(_ name: String, into dir: URL, onlySettings: Bool = false) {
        for (n, w) in NSApp.windows.enumerated() where w.isVisible && w.contentView != nil {
            // Fenêtre principale : plus de 900 points de large ; Réglages : plus petite, mais pas une icône de la barre de menus.
            guard w.frame.height > 120 else { continue }
            if onlySettings != (w.frame.width <= 900) { continue }
            guard let v = w.contentView?.superview ?? w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
            v.cacheDisplay(in: v.bounds, to: rep)
            let url = dir.appendingPathComponent("\(name)-\(n).png")
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
            AgtLog.shared.info("capture \(url.lastPathComponent) (\(w.title))")
        }
    }

    static func run(_ scenes: [String], into dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let defaults = UserDefaults.standard
        let originalTab = defaults.string(forKey: "settingsTab")
        let originalProfile = defaults.object(forKey: "quotas.profile")
        let originalRange = defaults.string(forKey: "perf.range")
        func shoot(_ i: Int) {
            guard i < scenes.count, let model = Notifier.shared.model else {
                if let originalTab { defaults.set(originalTab, forKey: "settingsTab") }
                if let originalProfile { defaults.set(originalProfile, forKey: "quotas.profile") } else { defaults.removeObject(forKey: "quotas.profile") }
                if let originalRange { defaults.set(originalRange, forKey: "perf.range") } else { defaults.removeObject(forKey: "perf.range") }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
                return
            }
            let parts = scenes[i].split(separator: ":", maxSplits: 1).map(String.init)
            let name = scenes[i].replacingOccurrences(of: ":", with: "-")
            if parts[0] == "vue" {
                // Vue seule dans une fenêtre hors écran, à la taille voulue (fiche entière, onglet de Réglages).
                let what = parts.count > 1 ? parts[1] : ""
                let sub = what.split(separator: ":", maxSplits: 1).map(String.init)
                if sub.count > 1, sub[0].hasPrefix("fiche") || sub[0].hasPrefix("transcript") { model.selection = [sub[1]] }
                // `vue:transcript-etroite:<id>` : l'onglet Transcript de la fiche, à la largeur de la fiche étroite.
                model.detailTab = sub[0].hasPrefix("transcript") ? .transcript : .fiche
                // `vue:liste:<largeur>[:<requête>]` : la liste d'une fenêtre moins large que ses quatre zones.
                let listArgs = sub[0] == "liste" && sub.count > 1 ? sub[1].split(separator: ":", maxSplits: 1).map(String.init) : []
                let size: NSSize = sub[0] == "fiche" ? NSSize(width: 520, height: 2600)
                    : sub[0] == "liste" ? NSSize(width: CGFloat(Int(listArgs.first ?? "") ?? 400), height: 640)
                    : sub[0] == "fiche-etroite" || sub[0] == "transcript-etroite" ? NSSize(width: 400, height: 900)
                    : sub[0] == "quotas" ? NSSize(width: 1180, height: 2900) : sub[0] == "performance" ? NSSize(width: 1180, height: 1900) : sub[0] == "profils" ? NSSize(width: 720, height: 1500)
                    : sub[0] == "assistant" ? NSSize(width: 640, height: 620)
                    : sub[0] == "separer" || sub[0] == "salle-ouvrir" ? NSSize(width: 560, height: 520)
                    : sub[0] == "salle-collegues" ? NSSize(width: 560, height: 640)
                    : sub[0] == "salles-invitations" ? NSSize(width: 760, height: 300) : sub[0] == "salle-accepter" ? NSSize(width: 520, height: 420)
                    : sub[0] == "demander" ? NSSize(width: 600, height: 620)
                    : sub[0] == "recherche-modele" ? NSSize(width: 980, height: 900)
                    : sub[0] == "envoyer" ? NSSize(width: 600, height: 760) : sub[0] == "recevoir" ? NSSize(width: 560, height: 560)
                    : sub[0] == "barre" ? NSSize(width: 360, height: 220)
                    : sub[0] == "popover" ? NSSize(width: MenuBarPopover.width, height: 860) : NSSize(width: 720, height: 1100)
                // `vue:quotas:<id de profil>` : l'onglet de ce profil.
                if sub[0] == "quotas", sub.count > 1, let pid = Int(sub[1]) { UserDefaults.standard.set(pid, forKey: "quotas.profile") }
                if sub[0] == "performance", sub.count > 1 { UserDefaults.standard.set(sub[1], forKey: "perf.range") }
                let root: AnyView
                switch sub[0] {
                case "fiche", "fiche-etroite", "transcript-etroite": root = AnyView(DetailPane())
                case "integrations", "destinations": root = AnyView(DestinationsSettings())
                case "hibernation": root = AnyView(HibernationSettings())
                case "equipe", "espace": root = AnyView(EquipeView())
                // `vue:equipe-demo:<état>` : volet Équipe sur un exemple fictif (EquipeDemo).
                case "equipe-demo": root = AnyView(EquipeView(demo: EquipeDemo.state(sub.count > 1 ? sub[1] : "admin")))
                case "llm": root = AnyView(LLMSettings())
                case "profils": root = AnyView(ProfilesSettings())
                case "demon": root = AnyView(DaemonSettings())
                case "terminal": root = AnyView(TerminalSettings())
                case "apparence": root = AnyView(AppearanceSettings())
                case "projets": root = AnyView(ProjectsSettings())
                // Feuille de séparation sur un exemple fictif (aucun dossier de la machine n'en a besoin).
                case "separer": root = AnyView(AccountSplitSheet(sw: AccountSwitch(
                    profileID: model.profiles.first?.id ?? 1, configDir: NSHomeDirectory() + "/.claude", label: "claude",
                    currentUUID: "b", currentEmail: "perso@exemple.fr", otherUUID: "a", otherEmail: "pro@entreprise.fr", otherLastSeen: 0)))
                case "assistant": root = AnyView(OnboardingSheet(step: OnboardingSheet.Step(rawValue: Int(sub.count > 1 ? sub[1] : "0") ?? 0) ?? .bienvenue))
                case "quotas": root = AnyView(PaneBackground { QuotasView() })
                case "performance": root = AnyView(PaneBackground { PerformanceView() })
                case "pont-mcp": root = AnyView(PaneBackground { MCPBridgeSection().padding(18) })
                // Recherche par le modèle, sur un résultat enregistré par `agco search --nl … --json` (`AGT_SNAPSHOT_NL`) :
                // une capture n'envoie aucune action au démon.
                case "recherche-modele":
                    if let f = ProcessInfo.processInfo.environment["AGT_SNAPSHOT_NL"], let data = FileManager.default.contents(atPath: f),
                       let r = try? JSONDecoder().decode(NLSearchResult.self, from: data) {
                        model.filterText = r.question
                        model.modelResult = r
                    }
                    model.searchLayout = .modele
                    root = AnyView(PaneBackground { SessionsList() })
                case "liste":
                    model.searchLayout = .sessions
                    model.filterText = listArgs.count > 1 ? listArgs[1] : ""
                    model.runSearch()
                    root = AnyView(PaneBackground { SessionsList() })
                // Feuille « Ouvrir une salle » avec les deux premières sessions ouvertes.
                case "demander":
                    let s = model.sessions.first { sub.count > 1 && $0.id.hasPrefix(sub[1]) } ?? model.sessions.first
                    root = s.map { session in AnyView(PaneBackground { AskSheet(target: AskTarget(session: session)) }) } ?? AnyView(Text("aucune session"))
                case "envoyer": root = AnyView(PaneBackground { SendSessionSheet(sessionID: sub.count > 1 ? sub[1] : "") })
                case "recevoir":
                    let ref = sub.count > 1 ? sub[1].split(separator: ":", maxSplits: 1).map(String.init) : []
                    root = ref.count == 2 ? AnyView(PaneBackground { ReceiveSheet(ref: EnvoiRef(bus: ref[0], id: ref[1], session: true)) }) : AnyView(Text(verbatim: "envoi attendu"))
                case "salle-ouvrir": root = AnyView(PaneBackground { RoomSheet(candidates: RoomCandidates(sessions: Array(model.sessions.filter { $0.state.isLive }.prefix(2)))) })
                // Salles entre collègues, avec des équipes et invitations d'exemple (aucune donnée réelle).
                case "salle-collegues":
                    let teams = [ColleagueTeam(bus: "espace-a", name: "Acme", members: ["victor", "camille"])]
                    root = AnyView(PaneBackground { RoomSheet(candidates: RoomCandidates(sessions: Array(model.sessions.filter { $0.state.isLive }.prefix(1))), initialTeams: teams) })
                case "salles-invitations", "salle-accepter":
                    let now = nowMs()
                    let guests = [
                        RoomGuestInfo(id: "a", owner: "nina", subject: "Schéma des cartes d'équipe", team: "Acme", status: .attente, sessionTitle: nil,
                                      spentUSD: 0, maxUSD: nil, questions: 0, createdAt: now - 60_000, answeredAt: nil),
                        RoomGuestInfo(id: "b", owner: "camille", subject: "Revue de la migration v19", team: "Acme", status: .acceptee, sessionTitle: "API · migrations",
                                      spentUSD: 0.42, maxUSD: 2, questions: 3, createdAt: now - 3_600_000, answeredAt: now - 600_000),
                    ]
                    root = sub[0] == "salle-accepter" ? AnyView(PaneBackground { RoomGuestAcceptSheet(guest: guests[0]) })
                        : AnyView(PaneBackground { RoomGuestsPanel(guests: guests) })
                // Libellé de la barre de menus, sur fond clair et sombre, agrandi pour la relecture.
                case "barre": root = AnyView(VStack(spacing: 0) {
                    ForEach([ColorScheme.light, .dark], id: \.self) { scheme in
                        MenuBarLabel(model: model).environment(\.colorScheme, scheme).scaleEffect(3)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(scheme == .dark ? Color(white: 0.16) : Color(white: 0.93))
                    }
                })
                // Fenêtre de l'icône de barre des menus, sur le fond de la fenêtre (le flou de la barre n'existe pas hors écran).
                case "popover": root = AnyView(PaneBackground { VStack { MenuBarPopover(); Spacer(minLength: 0) } })
                default: root = AnyView(Text("vue inconnue : \(what)"))
                }
                let w = OffscreenWindow(contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
                w.contentView = NSHostingView(rootView: ThemedRoot { root }.environmentObject(model).frame(width: size.width, height: size.height))
                w.orderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    if let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                        v.cacheDisplay(in: v.bounds, to: rep)
                        let url = dir.appendingPathComponent("\(name.replacingOccurrences(of: ":", with: "-")).png")
                        try? rep.representation(using: .png, properties: [:])?.write(to: url)
                        AgtLog.shared.info("capture \(url.lastPathComponent)")
                    }
                    w.orderOut(nil)
                    shoot(i + 1)
                }
                return
            }
            // `reglages:<volet>` : la vraie fenêtre des Réglages (scène Settings, avec sa barre de titre), sur ce volet.
            if parts[0] == "reglages" {
                model.settingsRequest = parts.count > 1 ? parts[1] : SettingsPane.apparence.rawValue
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    capture(name, into: dir, onlySettings: true)
                    shoot(i + 1)
                }
                return
            }
            if parts[0] == "recherche" || parts[0] == "extraits" {
                let q = parts.count > 1 ? parts[1].split(separator: ":", maxSplits: 1).map(String.init) : []
                model.pane = .sessions
                model.searchLayout = parts[0] == "extraits" ? .extraits : .sessions
                model.filterText = q.first ?? ""
                if q.count > 1 { model.selection = [q[1]]; model.detailTab = .correspondances }
                model.runSearch()
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    capture(name, into: dir)
                    shoot(i + 1)
                }
                return
            }
            if let pane = Pane(rawValue: parts[0]) { model.pane = pane }
            if parts[0] == "fils", parts.count > 1, let colon = parts[1].firstIndex(of: ":") {
                // Sans `showBusThread` : il ramène l'app au premier plan, devant la fenêtre de capture.
                model.busSelected = String(parts[1][..<colon])
                model.busThreadSelection = "\(parts[1][..<colon])|\(parts[1][parts[1].index(after: colon)...])"
            }
            else if parts.count > 1 { model.selection = [parts[1]] }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                capture(name, into: dir)
                shoot(i + 1)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { shoot(0) }
    }
}

/// Fond du thème pour une vue capturée seule (la fenêtre principale le pose elle-même).
struct PaneBackground<Content: View>: View {
    @Environment(\.theme) private var theme
    @ViewBuilder let content: () -> Content
    var body: some View { content().background(theme.bg) }
}
