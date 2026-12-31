import AgtCore
import AppKit
import SwiftUI
import UserNotifications

/// First-launch setup assistant (roadmap B1): tracked profiles, terminal and notifications,
/// hibernation, `agco` command, multiple accounts. Quotas start on Claude Code's token, with no step:
/// the statusline relay stays in Settings › Profiles. Hibernation, however, is chosen here: a fresh install
/// observes and puts nothing to sleep before this choice. Shown once on a fresh install, can be reopened from the
/// Help menu. Each step acts through the same daemon methods as Settings.
struct OnboardingSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State var step: Step = .welcome

    enum Step: Int, CaseIterable {
        case welcome, profiles, terminal, hibernation, command
        var title: String {
            switch self {
            case .welcome: return L("Welcome")
            case .profiles: return L("Claude Code profiles")
            case .terminal: return L("Terminal and notifications")
            case .hibernation: return L("Idle sessions")
            case .command: return L("Command and accounts")
            }
        }
    }

    /// To show: fresh install, assistant never finished, profiles never chosen.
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
                    case .welcome: WelcomeStep()
                    case .profiles: ProfilesStep()
                    case .terminal: TerminalStep()
                    case .hibernation: HibernationStep()
                    case .command: CommandStep()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            Divider()
            HStack {
                Button("Later") { finish() }
                Spacer()
                if step != .welcome {
                    Button("Previous") { step = Step(rawValue: step.rawValue - 1) ?? .welcome }
                }
                if step == .command {
                    Button("Finish") { finish() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Continue") { advance() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
        }
        .frame(width: 640, height: 620)
        .background(theme.bg)
    }

    private func advance() {
        // Skipping the profiles step counts as a choice: the checked profiles stay tracked.
        if step == .profiles { UserDefaults.standard.set(true, forKey: "profilesChosen") }
        step = Step(rawValue: step.rawValue + 1) ?? .command
    }

    private func finish() {
        UserDefaults.standard.set(true, forKey: "onboardingDone")
        dismiss()
    }
}

private struct Paragraph: View {
    let text: Text
    init(_ text: LocalizedStringKey) { self.text = Text(text) }
    /// Already translated text (built by `L(format:)`).
    init(verbatim text: String) { self.text = Text(verbatim: text) }
    var body: some View {
        text.font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

private struct WelcomeStep: View {
    var body: some View {
        Text("Agent Companion follows your Claude Code sessions: it finds them, puts them to sleep to free memory, wakes them at the same point and shows what is left of your quotas.")
            .fixedSize(horizontal: false, vertical: true)
        VStack(alignment: .leading, spacing: 8) {
            Label("It reads the transcripts and account files of the ~/.claude* folders you choose to follow.", systemImage: "doc.text.magnifyingglass")
            Label("Everything stays on this Mac, in ~/Library/Application Support/AgentCompanion. No transcript is modified.", systemImage: "lock")
            Label("Reading the quotas queries Anthropic with Claude Code's token. Summaries only go to the LLM providers you set up.", systemImage: "network")
            Label("Once a day, an anonymous count of use: version, macOS, a random identifier, no content. Off in Settings › Daemon.", systemImage: "chart.bar")
        }
        .font(Typo.secondary)
        Paragraph("The next steps set the minimum: which profiles to follow, which terminal to drive, whether to put idle sessions to sleep, and the agco command. Quotas are read with Claude Code's token. A second channel, the statusline relay, is in Settings › Profiles.")
    }
}

private struct ProfilesStep: View {
    @EnvironmentObject var model: AppModel
    @State private var several: Bool?
    var profiles: [ProfileRow] { model.profiles.filter { $0.agent == "claude-code" } }
    /// Distinct accounts already signed in within the tracked folders.
    var distinctAccounts: Int { Set(profiles.filter(\.enabled).compactMap(\.accountUUID)).count }

    var body: some View {
        Picker("Do you use several Claude accounts?", selection: $several) {
            Text("Yes").tag(Bool?.some(true))
            Text("No").tag(Bool?.some(false))
        }
        .pickerStyle(.segmented)
        .fixedSize()
        if several == true { multiAccount }
        Divider()
        Paragraph("A profile is a Claude Code configuration folder (~/.claude, or a CLAUDE_CONFIG_DIR). Each Claude account has its own. A profile that isn't followed is not read.")
        if profiles.isEmpty {
            Text(model.daemonConnected
                 ? "No profile found. Run Claude Code once in a terminal, then come back here."
                 : "The daemon is not responding yet. If it stays unreachable, see Settings › Daemon.")
        }
        profileToggles
    }

    /// Multiple accounts: split a folder that switches account, otherwise say it is done, otherwise add one.
    @ViewBuilder private var multiAccount: some View {
        if let w = model.accountSwitches.first {
            Paragraph("\(AccountSwitch.shorten(w.configDir)) has seen \(w.otherName) then \(w.currentName): you sign in again at each switch. Claude Code keeps one sign-in per folder; with one folder per account, both stay signed in. Existing sessions don't move.")
            AccountSplitForm(sw: w, source: profiles.first { $0.id == w.profileID })
        } else if distinctAccounts > 1 {
            Paragraph("Your accounts already have their own folders: nothing to create. The claude shell function, in the last step, picks the account at each launch.")
        } else {
            Paragraph("Each account has its own ~/.claude-<name> folder. One is created for the other account, with your shared configuration, and Claude Code asks you to sign in there only once. The account already signed in stays in its folder.")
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
                    Text("\(p.configDir) · \(p.accountEmail ?? (p.accountUUID == nil ? L("no account signed in") : L("account signed in")))")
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
        Paragraph("To go to a session's tab, resume it, or open the sign-in of a new account, the app drives your terminal through AppleScript.")
        Picker("Terminal", selection: $setting) {
            Text(itermInstalled ? "Automatic (iTerm2)" : "Automatic (Terminal)").tag("auto")
            if itermInstalled { Text("iTerm2").tag("iterm") }
            Text("Terminal").tag("terminal")
        }
        .onChange(of: setting) { _, new in
            Task { await model.act("settings.set", ["key": "terminal.app", "value": .string(new)]); await refresh(ask: false) }
        }
        HStack {
            Text("Permission to control \(appName): \(TerminalSettings.label(permission[chosen] ?? "?", app: appName))")
            Spacer()
            if running[chosen] == false {
                Button("Open \(appName)") {
                    let id = chosen == "iterm" ? TerminalApps.iterm : TerminalApps.terminal
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                        NSWorkspace.shared.openApplication(at: url, configuration: .init()) { _, _ in
                            Task { @MainActor in try? await Task.sleep(for: .seconds(1)); await refresh(ask: false) }
                        }
                    }
                }
            } else if permission[chosen] != "granted" {
                Button("Allow…") { Task { await refresh(ask: true) } }
            }
        }
        if chosen == "terminal" {
            Paragraph("With Terminal, a resumed session opens in a new window, and the resume command of a sleeping session shows in its tab. Recreating tabs after a restart requires iTerm2.")
        }
        Divider()
        HStack {
            Text("Notifications: \(notifications)")
            Spacer()
            if notifStatus == .denied {
                Button("Open System Settings…") { Notifier.openSystemSettings() }
            } else if notifStatus == .notDetermined {
                Button("Allow…") { Task { notifStatus = await Notifier.shared.requestOrOpenSettings(); describe() } }
            }
        }
        if notifStatus == .denied {
            Paragraph("macOS doesn't ask again once notifications are denied: turn on “Allow notifications” for Agent Companion in the page that opens, then come back here.")
        }
        Paragraph("They announce a session put to sleep (with a Wake button), a quota running out, and bus messages.")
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
        guard Bundle.main.bundleIdentifier != nil else { notifications = L("unavailable outside the app"); return }
        notifStatus = await Notifier.shared.status()
        describe()
    }

    private func describe() {
        switch notifStatus {
        case .authorized, .provisional, .ephemeral: notifications = L("allowed")
        case .denied: notifications = L("not allowed")
        default: notifications = L("not asked yet")
        }
    }
}

/// Automatic hibernation, offered rather than imposed: a fresh install observes, and the choice made here is
/// the one in Settings › Hibernation (same `hibernation.enabled` and `hibernation.mode` settings).
private struct HibernationStep: View {
    @EnvironmentObject var model: AppModel
    @State private var choice: HibernationSettings.Auto?

    var body: some View {
        Paragraph("An open Claude Code session keeps its process, its MCP servers and its shells in memory, even when it does nothing. The app can put idle sessions to sleep when memory runs short: the session stops, then resumes at the same point when you wake it.")
        Picker("Idle sessions", selection: Binding(get: { choice ?? .observe }, set: { set($0) })) {
            Text("Put to sleep when memory runs short").tag(HibernationSettings.Auto.on)
            Text("Observe first").tag(HibernationSettings.Auto.observe)
            Text("Never put to sleep").tag(HibernationSettings.Auto.off)
        }
        .pickerStyle(.radioGroup)
        .labelsHidden()
        .disabled(choice == nil)
        Paragraph(verbatim: caption)
        Divider()
        Paragraph("Never put to sleep: the most recent sessions, those working or waiting for your answer, pinned ones, those running a command and those with a wake-up due within the hour or that sleep would cancel. Each session put to sleep is announced by a notification, with a Wake button. This choice can be changed in Settings › Hibernation.")
            .task { await load() }
    }

    private var caption: String {
        switch choice ?? .observe {
        case .on:
            let level = HibernationLevel.balanced
            return L(format: "When sessions take more than %lld%% of the Mac's memory, those idle for at least %@ are put to sleep, the most idle first. On a Mac with plenty of memory, this almost never happens.",
                     Int64(level.percent), PressureTable.delay(level.minIdleHours))
        case .observe:
            return L("Nothing is put to sleep. The app records what it would have put to sleep, and Settings › Hibernation shows the report: enough to decide later. This is the setting of a fresh install.")
        case .off:
            return L("No session is put to sleep automatically. You can still put one to sleep by hand.")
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

/// `agco` link in a PATH folder: `~/.local/bin` by default, as in the README.
enum AgcoLink {
    static var helper: String { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/agco").path }
    static var home: String { NSHomeDirectory() }
    static var target: String { "\(home)/.local/bin/agco" }

    /// First executable `agco` found in the usual folders.
    static func installed() -> String? {
        ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"].map { "\($0)/agco" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Does the shell file mention `~/.local/bin`? Otherwise the command will not be found.
    static func pathMentioned() -> Bool {
        let rc = ShellHook.rcFile(home: home)
        let text = (try? String(contentsOfFile: rc, encoding: .utf8)) ?? ""
        return text.contains(".local/bin") || (ProcessInfo.processInfo.environment["PATH"] ?? "").contains("\(home)/.local/bin")
    }

    /// Creates the link; refuses to overwrite a file that is not a link.
    static func install() throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: "\(home)/.local/bin", withIntermediateDirectories: true)
        if let attrs = try? fm.attributesOfItem(atPath: target) {
            guard attrs[.type] as? FileAttributeType == .typeSymbolicLink else {
                throw AgtError.refused(L(format: "%@ already exists and is not a link: nothing is overwritten", target))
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
                Text("The agco command in the terminal")
                Paragraph(linked != nil ? "Installed. Type agco sessions in a terminal to see your sessions; agco --help lists the rest."
                          : "Optional. To do from the terminal what the app does: agco sessions, agco sleep --self, agco wake <id>.")
            }
            Spacer()
            if linked == nil {
                Button("Install") {
                    do { try AgcoLink.install(); linked = AgcoLink.installed(); pathOK = AgcoLink.pathMentioned() }
                    catch { message = "\(error)" }
                }
            }
        }
        if linked != nil && !pathOK {
            Paragraph("Your terminal won't find it yet: add this line to \(rcName):")
            Text("export PATH=\"$HOME/.local/bin:$PATH\"").font(Typo.mono).textSelection(.enabled)
        }
        Divider()
        Text("Do you have several Claude accounts?")
        Paragraph("For example a personal account and a work account. Instead of signing out and in again, give each account its own folder: you sign in once, and both stay signed in. The “Add a Claude account” button, in Settings › Profiles, prepares the folder and opens the sign-in.")
        if enabledProfiles > 1 {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Choose the account when you type claude")
                    Paragraph(shellInstalled
                        ? "Installed. In a new terminal, claude starts on the account you pin, the one a folder rule gives, or the one with the most quota left. claude --resume <id> reopens the session in the account that holds it, and claude --account <name> starts on the account you name. Rules and removal: Settings › Profiles."
                        : "Without it, claude always starts on the same account. With it, it starts on the one you pin, the one set for the folder, or the one with the most quota left. Adds a few lines to \(rcName), removable in one click.")
                    if !shellInstalled, let line = conflict {
                        Paragraph("Warning: \(rcName) already defines its own claude command (“\(line)”). Installing would replace it, so the button is disabled.")
                    }
                }
                Spacer()
                if !shellInstalled {
                    Button("Install") {
                        do {
                            try ShellHook.install(rc: rc, agco: AgcoLink.helper)
                            shellInstalled = true
                        } catch { message = "\(error)" }
                    }
                    .disabled(conflict != nil)
                }
            }
        }
        SettingsLink { Text("Open Settings…") }
        if let message { Text(message).font(Typo.secondary) }
    }
}
