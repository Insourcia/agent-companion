import AgtCore
import AgtLLM
import AppKit
import SwiftUI

@main
enum Launcher {
    static func main() {
        // `--reregister-daemon`: re-registers the daemon without opening a window (after an ad hoc signed rebuild,
        // launchd's launch constraint targets the old cdhash).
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
            // View › Hide Sidebar (⌃⌘S), above the session sheet and session info commands.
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

/// Resolves the chosen theme from the system appearance and contrast, then injects it.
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
            .preferredColorScheme(themeChoice == ThemeChoice.system.rawValue ? nil : (theme.isDark ? .dark : .light))
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var attached = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        allowQuitWithOpenSheet()
        if let dir = ProcessInfo.processInfo.environment["AGT_SNAPSHOT_DIR"] {
            if let scenes = ProcessInfo.processInfo.environment["AGT_SNAPSHOT_SCENES"] {
                SceneSnapshots.run(scenes.split(separator: ",").map(String.init), into: URL(fileURLWithPath: dir))
            } else {
                ThemeSnapshots.run(into: URL(fileURLWithPath: dir))
            }
        } else if ProcessInfo.processInfo.environment["AGT_SUPPORT_DIR"] == nil {
            // A trial instance (isolated data folder) does not come to the foreground.
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Wires the global shortcut and notifications to the app model (once).
    func attach(_ model: AppModel) {
        guard !attached else { return }
        attached = true
        Notifier.shared.model = model
        if let link = launchLink { launchLink = nil; show(link, in: model) }
        Notifier.shared.configure()
        if ProcessInfo.processInfo.environment["AGT_SNAPSHOT_DIR"] == nil { PresenceFile.shared.start() }
        Notifier.shared.simulateFromEnvironment()
        HotKey.shared.action = { [weak model] in
            AppActivation.bringToFront()
            model?.pane = .sessions
            model?.focusFilterToken += 1
        }
        if UserDefaults.standard.object(forKey: "globalHotKey") as? Bool ?? true { HotKey.shared.setEnabled(true) }
    }

    /// Link clicked before the model exists (the click launched the app): handed over by `attach`.
    private var launchLink: String?

    /// Invitation link clicked (`agentcompanion://join?…`), team server or peer to peer: Settings › Team opens with
    /// the link already pasted.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: {
            InvitationLink(text: $0.absoluteString) != nil || PeerInvitationLink(text: $0.absoluteString) != nil
        }) else { return }
        guard let model = Notifier.shared.model else { launchLink = url.absoluteString; return }
        show(url.absoluteString, in: model)
    }

    private func show(_ link: String, in model: AppModel) {
        AppActivation.bringToFront()
        model.pendingInvitationLink = link
        model.settingsRequest = SettingsPane.team.rawValue
    }

    /// AppKit refuses to quit while a sheet is open ("User canceled", -128). `brew upgrade` then replaces the app under
    /// the old process, which keeps running without its daemon (seen on 2026-12-24 with 0.5.71). The sheet is not
    /// attached yet when the notification is posted.
    private func allowQuitWithOpenSheet() {
        NotificationCenter.default.addObserver(forName: NSWindow.willBeginSheetNotification, object: nil, queue: .main) { note in
            let parent = note.object as? NSWindow
            DispatchQueue.main.async { parent?.attachedSheet?.preventsApplicationTerminationWhenModal = false }
        }
    }

    /// The menu bar icon keeps the app alive when the window closes.
    func applicationWillTerminate(_ notification: Notification) { PresenceFile.shared.stop() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(UserDefaults.standard.object(forKey: "menuBarExtra") as? Bool ?? true)
    }
}

/// Theme review: `AGT_SNAPSHOT_DIR=… AgentCompanion` renders the main window in each theme as PNG,
/// through `cacheDisplay` (no screen recording permission needed), restores the original theme and quits.
@MainActor
enum ThemeSnapshots {
    static func run(into dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let defaults = UserDefaults.standard
        let original = defaults.string(forKey: "theme")
        let themes = [ThemeChoice.graphite, .ember, .light]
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

/// Snapshots of views with real daemon data, rendered by the app itself (no screen recording permission).
/// `AGT_SNAPSHOT_SCENES`: `quotas`, `outils`, `fils` or `fils:<bus>:<fil>`, `recherche:<requête>` and `extraits:<requête>` (session list during a search, as a table or as excerpts; `recherche:<requête>:<id>` selects that session and opens its matches),
/// `sessions` or `sessions:<id>` (that session's sheet), `vue:fiche:<id>` (full sheet), `vue:fiche-etroite:<id>` (400 pt, compact action bar), `vue:liste:<largeur>[:<requête>]` (session list alone at that width, with or without a search; `AGT_SNAPSHOT_SCOPE=all|live|asleep|archived` picks the state), `vue:destinations`, `vue:hibernation`, `vue:equipe`, `vue:espace` (teams expanded), `vue:pont-mcp`, `vue:llm`, `vue:profils`, `vue:demon`, `vue:assistant:<étape 0-4>`, `vue:separer`, `vue:salle-ouvrir`, `vue:preter` (account loan sheet), `vue:salle-collegues` (colleagues to invite, sample), `vue:salles-invitations` and `vue:salle-accepter` (received invitations, sample), `vue:demander:<id>`, `vue:envoyer:<id>` (sending a session to a colleague), `vue:recevoir:<bus>:<envoi>`, `vue:barre` (menu bar label), `vue:popover` (its window), `salles`, `vue:quotas[:<profil>]` (offscreen window), `vue:performance[:hour|sixHours|day|week]`.
/// Snapshot window: macOS does not pull its frame back within the screen bounds.
final class OffscreenWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor
enum SceneSnapshots {
    /// Launched for snapshots (`AGT_SNAPSHOT_DIR`): the app then sends no action to the daemon.
    static let active = ProcessInfo.processInfo.environment["AGT_SNAPSHOT_DIR"] != nil

    static func capture(_ name: String, into dir: URL, onlySettings: Bool = false) {
        for (n, w) in NSApp.windows.enumerated() where w.isVisible && w.contentView != nil {
            // Main window: wider than 900 points; Settings: smaller, but not a menu bar icon.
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
            // `AGT_SNAPSHOT_ASK=<session>|<tool>|<summary>`: a permission request waiting on that session (the daemon
            // only holds real ones in memory).
            if let v = ProcessInfo.processInfo.environment["AGT_SNAPSHOT_ASK"] {
                let f = v.split(separator: "|", maxSplits: 2).map(String.init)
                if f.count == 3 {
                    model.permissionAsks[f[0]] = PermissionAsk(id: "demo", sessionID: f[0], tool: f[1], summary: f[2], createdAt: nowMs())
                }
            }
            // `AGT_SNAPSHOT_SHARED=<root>|<branch>|<session>=<file>,<file>;<session>=`: a checkout shared by those
            // sessions (the daemon computes real ones from live processes, which a demo does not have).
            if let v = ProcessInfo.processInfo.environment["AGT_SNAPSHOT_SHARED"] {
                let f = v.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
                if f.count == 3 {
                    let members = f[2].split(separator: ";").enumerated().map { n, m in
                        let kv = m.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                        let files = kv.count > 1 ? kv[1].split(separator: ",").map(String.init) : []
                        return SharedCheckout.Member(session: String(kv[0]), lastEditAt: nowMs() - Int64(n + 1) * 240_000,
                                                     pending: files, pendingCount: files.count)
                    }
                    model.sharedCheckouts = [SharedCheckout(root: f[0], branch: f[1].isEmpty ? nil : f[1], members: members)]
                }
            }
            let parts = scenes[i].split(separator: ":", maxSplits: 1).map(String.init)
            let name = scenes[i].replacingOccurrences(of: ":", with: "-")
            if parts[0] == "vue" {
                // View alone in an offscreen window, at the requested size (full sheet, Settings tab).
                let what = parts.count > 1 ? parts[1] : ""
                let sub = what.split(separator: ":", maxSplits: 1).map(String.init)
                if sub.count > 1, sub[0].hasPrefix("fiche") || sub[0].hasPrefix("transcript") { model.selection = [sub[1]] }
                // `vue:transcript-etroite:<id>`: the sheet's Transcript tab, at the width of the narrow sheet.
                model.detailTab = sub[0].hasPrefix("transcript") ? .transcript : .card
                // `vue:liste:<largeur>[:<requête>]`: the list of a window narrower than its four panes.
                let listArgs = sub[0] == "liste" && sub.count > 1 ? sub[1].split(separator: ":", maxSplits: 1).map(String.init) : []
                let size: NSSize = sub[0] == "fiche" ? NSSize(width: 520, height: 2600)
                    : sub[0] == "liste" ? NSSize(width: CGFloat(Int(listArgs.first ?? "") ?? 400), height: 640)
                    : sub[0] == "fiche-etroite" || sub[0] == "transcript-etroite" ? NSSize(width: 400, height: 900)
                    : sub[0] == "quotas" ? NSSize(width: 1180, height: 2900) : sub[0] == "performance" ? NSSize(width: 1180, height: 1900) : sub[0] == "profils" ? NSSize(width: 720, height: 1500)
                    : sub[0] == "assistant" ? NSSize(width: 640, height: 620) : sub[0] == "hibernation" ? NSSize(width: 720, height: 1500)
                    : sub[0] == "separer" || sub[0] == "salle-ouvrir" ? NSSize(width: 560, height: 520)
                    : sub[0] == "salle-collegues" ? NSSize(width: 560, height: 640) : sub[0] == "preter" ? NSSize(width: 560, height: 560)
                    : sub[0] == "salles-invitations" ? NSSize(width: 760, height: 300) : sub[0] == "salle-accepter" ? NSSize(width: 520, height: 420)
                    : sub[0] == "demander" ? NSSize(width: 600, height: 620)
                    : sub[0] == "effort" || sub[0] == "deplacer" ? NSSize(width: 600, height: 640)
                    : sub[0] == "recherche-modele" ? NSSize(width: 980, height: 900)
                    : sub[0] == "envoyer" ? NSSize(width: 600, height: 760) : sub[0] == "recevoir" ? NSSize(width: 560, height: 560)
                    : sub[0] == "barre" ? NSSize(width: 360, height: 220)
                    : sub[0] == "recap" ? NSSize(width: 1000, height: 250) : sub[0] == "recap-image" ? NSSize(width: 1200, height: 675)
                    : sub[0] == "popover" ? NSSize(width: MenuBarPopover.width, height: 860) : NSSize(width: 720, height: 1100)
                // `vue:quotas:<id de profil>`: that profile's tab.
                if sub[0] == "quotas", sub.count > 1, let pid = Int(sub[1]) { UserDefaults.standard.set(pid, forKey: "quotas.profile") }
                if sub[0] == "performance", sub.count > 1 { UserDefaults.standard.set(sub[1], forKey: "perf.range") }
                let root: AnyView
                switch sub[0] {
                case "fiche", "fiche-etroite", "transcript-etroite": root = AnyView(DetailPane())
                case "integrations", "destinations": root = AnyView(DestinationsSettings())
                case "hibernation": root = AnyView(HibernationSettings())
                case "notifications": root = AnyView(NotificationSettings())
                case "inspecteur": root = AnyView(PaneBackground { SessionInspector() })
                case "equipe", "espace": root = AnyView(TeamView())
                // `vue:equipe-demo:<état>`: Team pane on a fictional sample (EquipeDemo).
                case "equipe-demo": root = AnyView(TeamView(demo: TeamDemo.state(sub.count > 1 ? sub[1] : "admin")))
                case "llm": root = AnyView(LLMSettings())
                case "profils": root = AnyView(ProfilesSettings())
                case "demon": root = AnyView(DaemonSettings())
                case "terminal": root = AnyView(TerminalSettings())
                case "apparence": root = AnyView(AppearanceSettings())
                case "projets": root = AnyView(ProjectsSettings())
                // Split sheet on a fictional sample (no folder on the machine needs one).
                case "separer": root = AnyView(AccountSplitSheet(sw: AccountSwitch(
                    profileID: model.profiles.first?.id ?? 1, configDir: NSHomeDirectory() + "/.claude", label: "claude",
                    currentUUID: "b", currentEmail: "perso@exemple.fr", otherUUID: "a", otherEmail: "pro@entreprise.fr", otherLastSeen: 0)))
                case "assistant": root = AnyView(OnboardingSheet(step: OnboardingSheet.Step(rawValue: Int(sub.count > 1 ? sub[1] : "0") ?? 0) ?? .welcome))
                case "quotas": root = AnyView(PaneBackground { QuotasView() })
                // `vue:effort` and `vue:deplacer`: the window that moves the sessions of the first profile or changes their effort.
                case "effort", "deplacer":
                    root = AnyView(PaneBackground { VStack {
                        if let c = model.quotaCards.first { ProfileSwitchSheet(from: c, mode: sub[0] == "effort" ? .effort : .move) }
                        Spacer(minLength: 0)
                    } })
                case "performance": root = AnyView(PaneBackground { PerformanceView() })
                // "This week" card alone, and the image it shares (also written as the exported PNG).
                case "recap": root = AnyView(PaneBackground { VStack { WeeklyRecapCard(); Spacer(minLength: 0) }.padding(18) })
                case "recap-image": root = AnyView(RecapImageScene(dir: dir))
                case "pont-mcp": root = AnyView(PaneBackground { MCPBridgeSection().padding(18) })
                // Model search, on a result saved by `agco search --nl … --json` (`AGT_SNAPSHOT_NL`):
                // a snapshot sends no action to the daemon.
                case "recherche-modele":
                    if let f = ProcessInfo.processInfo.environment["AGT_SNAPSHOT_NL"], let data = FileManager.default.contents(atPath: f),
                       let r = try? JSONDecoder().decode(NLSearchResult.self, from: data) {
                        model.filterText = r.question
                        model.modelResult = r
                    }
                    model.searchLayout = .model
                    root = AnyView(PaneBackground { SessionsList() })
                case "liste":
                    model.searchLayout = .sessions
                    model.filterText = listArgs.count > 1 ? listArgs[1] : ""
                    model.runSearch()
                    if let s = ProcessInfo.processInfo.environment["AGT_SNAPSHOT_SCOPE"].flatMap(SessionFilter.Scope.init(rawValue:)) { model.scope = s }
                    root = AnyView(PaneBackground { SessionsList() })
                // "Ouvrir une salle" sheet with the first two open sessions.
                case "demander":
                    let s = model.sessions.first { sub.count > 1 && $0.id.hasPrefix(sub[1]) } ?? model.sessions.first
                    root = s.map { session in AnyView(PaneBackground { AskSheet(target: AskTarget(session: session)) }) } ?? AnyView(Text("no session"))
                case "envoyer": root = AnyView(PaneBackground { SendSessionSheet(sessionID: sub.count > 1 ? sub[1] : "") })
                case "recevoir":
                    let ref = sub.count > 1 ? sub[1].split(separator: ":", maxSplits: 1).map(String.init) : []
                    root = ref.count == 2 ? AnyView(PaneBackground { ReceiveSheet(ref: SendRef(bus: ref[0], id: ref[1], session: true)) }) : AnyView(Text(verbatim: "envoi attendu"))
                case "salle-ouvrir": root = AnyView(PaneBackground { RoomSheet(candidates: RoomCandidates(sessions: Array(model.sessions.filter { $0.state.isLive }.prefix(2)))) })
                // Rooms between colleagues, with sample teams and invitations (no real data).
                // `vue:preter`: account loan sheet on a fictional colleague.
                case "preter":
                    root = AnyView(AccountLoanSheet(team: "demo", devices: [], profiles: model.profiles) {})
                case "salle-collegues":
                    let teams = [ColleagueTeam(bus: "espace-a", name: "Acme", members: ["victor", "camille"])]
                    root = AnyView(PaneBackground { RoomSheet(candidates: RoomCandidates(sessions: Array(model.sessions.filter { $0.state.isLive }.prefix(1))), initialTeams: teams) })
                case "salles-invitations", "salle-accepter":
                    let now = nowMs()
                    let guests = [
                        RoomGuestInfo(id: "a", owner: "nina", subject: "Schéma des cartes d'équipe", team: "Acme", status: .pending, sessionTitle: nil,
                                      spentUSD: 0, maxUSD: nil, questions: 0, createdAt: now - 60_000, answeredAt: nil),
                        RoomGuestInfo(id: "b", owner: "camille", subject: "Revue de la migration v19", team: "Acme", status: .accepted, sessionTitle: "API · migrations",
                                      spentUSD: 0.42, maxUSD: 2, questions: 3, createdAt: now - 3_600_000, answeredAt: now - 600_000),
                    ]
                    root = sub[0] == "salle-accepter" ? AnyView(PaneBackground { RoomGuestAcceptSheet(guest: guests[0]) })
                        : AnyView(PaneBackground { RoomGuestsPanel(guests: guests) })
                // Menu bar label, on light and dark backgrounds, enlarged for review.
                case "barre": root = AnyView(VStack(spacing: 0) {
                    ForEach([ColorScheme.light, .dark], id: \.self) { scheme in
                        MenuBarLabel(model: model).environment(\.colorScheme, scheme).scaleEffect(3)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(scheme == .dark ? Color(white: 0.16) : Color(white: 0.93))
                    }
                })
                // Menu bar icon window, on the window background (the menu bar blur does not exist offscreen).
                case "popover": root = AnyView(PaneBackground { VStack { MenuBarPopover(); Spacer(minLength: 0) } })
                default: root = AnyView(Text("unknown view: \(what)"))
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
            // `reglages:<volet>`: the real Settings window (Settings scene, with its title bar), on that pane.
            if parts[0] == "reglages" {
                model.settingsRequest = parts.count > 1 ? parts[1] : SettingsPane.appearance.rawValue
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    capture(name, into: dir, onlySettings: true)
                    shoot(i + 1)
                }
                return
            }
            if parts[0] == "recherche" || parts[0] == "extraits" {
                let q = parts.count > 1 ? parts[1].split(separator: ":", maxSplits: 1).map(String.init) : []
                model.pane = .sessions
                model.searchLayout = parts[0] == "extraits" ? .excerpts : .sessions
                model.filterText = q.first ?? ""
                if q.count > 1 { model.selection = [q[1]]; model.detailTab = .matches }
                model.runSearch()
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    capture(name, into: dir)
                    shoot(i + 1)
                }
                return
            }
            if let pane = Pane(rawValue: parts[0]) { model.pane = pane }
            if parts[0] == "fils", parts.count > 1, let colon = parts[1].firstIndex(of: ":") {
                // No `showBusThread`: it brings the app to the foreground, in front of the snapshot window.
                model.busSelected = String(parts[1][..<colon])
                model.busThreadSelection = "\(parts[1][..<colon])|\(parts[1][parts[1].index(after: colon)...])"
            }
            // Several sessions: "sessions:<id>+<id>".
            else if parts.count > 1 { model.selection = Set(parts[1].split(separator: "+").map(String.init)) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                capture(name, into: dir)
                shoot(i + 1)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { shoot(0) }
    }
}

/// Theme background for a view captured alone (the main window sets it itself).
struct PaneBackground<Content: View>: View {
    @Environment(\.theme) private var theme
    @ViewBuilder let content: () -> Content
    var body: some View { content().background(theme.bg) }
}
