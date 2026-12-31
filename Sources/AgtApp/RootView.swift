import AgtCore
import SwiftUI

/// Main window (UX document §3): sidebar, list, detail, inspector, banners.
struct RootView: View {
    @Environment(\.theme) private var theme
    @Environment(\.openSettings) private var openSettings
    @EnvironmentObject var model: AppModel
    @State private var showRestoreList = false

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 170, ideal: 200, max: 260)
        } detail: {
            VStack(spacing: 0) {
                banners
                switch model.pane {
                case .sessions:
                    // Waiting sessions: across the list and the detail pane, like the other banners, so
                    // that the headers of both panes (and their buttons) start at the same height.
                    let waiting = model.waitingSessions
                    if !waiting.isEmpty {
                        WaitingStrip(sessions: waiting)
                        Rectangle().fill(theme.paneLine).frame(height: 1)
                    }
                    HSplitView {
                        // The list takes the space; the detail pane keeps a reading width.
                        SessionsList().frame(minWidth: 560, idealWidth: 760).layoutPriority(1)
                        if model.showDetail { DetailPane().frame(minWidth: 420, idealWidth: 460, maxWidth: 620) }
                    }
                case .threads:
                    BusView()
                case .rooms:
                    RoomsView()
                case .quotas:
                    QuotasView()
                case .performance:
                    PerformanceView()
                case .tools:
                    ToolsView()
                }
            }
            .background(theme.bg.ignoresSafeArea())
            // The inspector describes the session selected in the list: only in the Sessions view.
            .inspector(isPresented: Binding(get: { model.showInspector && model.pane == .sessions },
                                            set: { if model.pane == .sessions { model.showInspector = $0 } })) {
                SessionInspector().inspectorColumnWidth(min: 220, ideal: 260, max: 340)
            }
            // After the inspector, so it covers it too: the toolbar has no background of its own, and without this fill
            // the column separators (list and detail, inspector) would run up to the title. This way it keeps the
            // content tint up to the window's right edge.
            .overlay(alignment: .top) {
                GeometryReader { g in
                    theme.bg.frame(height: g.safeAreaInsets.top).offset(y: -g.safeAreaInsets.top)
                }
                .allowsHitTesting(false)
            }
            // Line under the toolbar, from the sidebar to the right edge: the column separators hang from it
            // instead of starting from nowhere.
            .overlay(alignment: .top) { Rectangle().fill(theme.paneLine).frame(height: 1).allowsHitTesting(false) }
        }
        // No background of its own for the toolbar: the sidebar runs up to the top of the window with its tint, and
        // the rest of the bar, inspector included, takes the content tint (fill above). The page title thus
        // stands out from the darker sidebar, and the top of the window stays in one piece.
        .toolbarBackground(.hidden, for: .windowToolbar)
        .sheet(isPresented: $model.showDuplicates) { DuplicatesSheet() }
        .sheet(isPresented: $model.showOnboarding) { OnboardingSheet() }
        .sheet(item: $model.splitTarget) { w in AccountSplitSheet(sw: w) }
        .sheet(item: $model.roomCandidates) { c in RoomSheet(candidates: c) }
        .sheet(item: $model.askTarget) { t in AskSheet(target: t) }
        .sheet(item: $model.sendTarget) { t in SendSessionSheet(sessionID: t.id) }
        .sheet(item: $model.receiveTarget) { r in ReceiveSheet(ref: r) }
        // First launch: once the daemon is reached and the profiles read.
        .onChange(of: model.profiles.count) { _, n in
            if n > 0 && OnboardingSheet.needed && !model.showOnboarding { model.showOnboarding = true }
        }
        .sheet(item: $model.shownAnalysis) { a in AnalysisSheet(analysis: a) }
        .sheet(item: $model.exportTarget) { t in ExportSheet(target: t) }
        .sheet(item: $model.switchRequest) { ProfileSwitchSheet(from: $0.card, mode: $0.mode) }
        .sheet(isPresented: $model.showRestart) { RestartSessionsSheet() }
        .navigationTitle(model.pane.label)
        .onChange(of: model.settingsRequest) { _, pane in
            guard let pane else { return }
            UserDefaults.standard.set(pane, forKey: "settingsTab")
            openSettings()
            model.settingsRequest = nil
        }
        .alert("Action not possible", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .alert(openFailureTitle, isPresented: Binding(get: { model.openFailure != nil }, set: { if !$0 { model.openFailure = nil } }),
               presenting: model.openFailure) { f in
            // From a bus thread: a new session takes the thread over, the offer that matters when the session holding it
            // runs elsewhere (Remote Control, another terminal) or does not exist.
            if let t = f.thread {
                Button("New session for this thread…") {
                    DispatchQueue.main.async { model.busStart(bus: t.bus, thread: t.thread, near: f.session?.id) }
                }
            }
            if let s = f.session {
                if !s.state.isLive {
                    Button("Resume in a new tab") { Task { await model.act("sessions.open", ["id": .string(s.id), "ask": true]) } }
                }
                Button("Copy resume command") { model.copyResumeCommand(s) }
            }
            Button("Close", role: .cancel) { model.openFailure = nil }
        } message: { f in
            Text(openFailureMessage(f))
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { model.confirmDelete != nil }, set: { if !$0 { model.confirmDelete = nil } }),
                            titleVisibility: .visible) {
            Button("Move to Trash", role: .destructive) {
                if let ids = model.confirmDelete { model.delete(ids) }
                model.confirmDelete = nil
            }
            Button("Cancel", role: .cancel) { model.confirmDelete = nil }
        } message: {
            Text("The transcripts of all copies go to the Trash. Put back in their folder, they bring the session back to the list. To clear the list without deleting anything, archive instead.")
        }
        .confirmationDialog("Direct replies for “\(model.confirmDirectReply?.title ?? "")”?",
                            isPresented: Binding(get: { model.confirmDirectReply != nil }, set: { if !$0 { model.confirmDirectReply = nil } }),
                            titleVisibility: .visible) {
            Button("Turn on direct replies") {
                if let s = model.confirmDirectReply { model.setAutoReply(s, .direct, confirmed: true) }
                model.confirmDirectReply = nil
            }
            Button("Cancel", role: .cancel) { model.confirmDirectReply = nil }
        } message: {
            Text("When a bus message arrives on a thread of this session, it drafts the reply without tools, from what it knows, and the reply is sent in your name without you reviewing it. It starts with “[réponse automatique … non relue]”. Cap per sender and per day at API prices, paid by your account: $\(Int(BusAutoReply.defaultDailyUSD)) by default (agco bus auto --cap).")
        }
    }

    var openFailureTitle: String {
        guard let f = model.openFailure else { return "" }
        if let s = f.session { return L(format: "Can't go to the tab of “%@”", s.title) }
        return L(format: "No session follows thread #%@", f.thread?.thread ?? "")
    }

    func openFailureMessage(_ f: AppModel.OpenFailure) -> String {
        var text = f.message
        if let s = f.session {
            text += s.state.isLive ? L(". The session runs outside iTerm: its resume command can reopen it elsewhere once it stops.") : "."
        }
        if f.thread != nil { text += " " + L("A new session can take the thread over: it starts with its messages.") }
        return text
    }

    var deleteTitle: String {
        let n = model.confirmDelete?.count ?? 0
        if n == 1, let id = model.confirmDelete?.first, let s = model.session(id) { return L(format: "Delete “%@”?", s.title) }
        return L(format: "Delete %lld sessions?", n)
    }

    // MARK: Sidebar

    /// Sessions: those waiting for an answer (the only count that calls for action). Threads: likewise, those where a
    /// message waits for a reply (`AppModel.busAwaiting`).
    /// Performance: memory of live sessions, subprocesses included (the figure that tells when to sleep them; the
    /// CPU varies too much from one minute to the next for a badge).
    /// Quotas: what is left of the week on the profile with the least left (the one that runs out first).
    func badge(_ p: Pane) -> Text? {
        switch p {
        case .sessions: model.waitingSessions.isEmpty ? nil : Text("\(model.waitingSessions.count)")
        case .threads: model.busAwaiting.isEmpty ? nil : Text("\(model.busAwaiting.count)")
        case .performance: model.liveMemory > 0 ? Text(Format.compactBytes(model.liveMemory)) : nil
        case .quotas: model.lowestWeekLeft.map { Text("\(Int($0.left.rounded())) %").foregroundColor($0.card.tone(theme)) }
        default: nil
        }
    }

    func sidebarLabel(_ p: Pane) -> String {
        switch p {
        case .sessions:
            let n = model.waitingSessions.count
            return n == 0 ? p.label : n == 1 ? L("Sessions, 1 waiting for your reply") : L(format: "Sessions, %lld waiting for your reply", n)
        case .threads:
            let n = model.busAwaiting.count
            return n == 0 ? p.label : n == 1 ? L(format: "%@, 1 waiting for your reply", p.label) : L(format: "%@, %lld waiting for your reply", p.label, n)
        case .performance: return model.liveMemory > 0 ? L(format: "%@, %@ of memory for sessions", p.label, Format.bytes(model.liveMemory)) : p.label
        case .quotas:
            guard let w = model.lowestWeekLeft else { return p.label }
            return L(format: "%@, %lld %% of the week left on %@", p.label, Int64(w.left.rounded()), w.label)
        default: return p.label
        }
    }

    var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // A single list, without a "Vues" header: the header said nothing the list did not already show.
            List(selection: Binding(get: { model.pane }, set: { if let p = $0 { model.pane = p } })) {
                ForEach(Pane.allCases, id: \.self) { p in
                    Label {
                        Text(p.label).foregroundStyle(theme.text)
                    } icon: {
                        Image(systemName: p.symbol).foregroundStyle(p == .sessions && !model.waitingSessions.isEmpty ? theme.warn : theme.muted)
                    }
                    .badge(badge(p))
                    .accessibilityLabel(sidebarLabel(p))
                    .help(p.shortcutHelp)
                    .tag(p)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            daemonFooter
        }
        .background(theme.side.ignoresSafeArea())
    }

    var daemonFooter: some View {
        VStack(alignment: .leading, spacing: 3) {
            Rectangle().fill(theme.line).frame(height: 1)
            HStack(spacing: 6) {
                Image(systemName: "circle.fill").font(.system(size: 7))
                    .foregroundStyle(model.daemonConnected ? theme.ok : theme.bad)
                    .accessibilityHidden(true)
                Text(model.daemonConnected ? L("Daemon running") : L("Daemon unreachable")).font(Typo.secondary).foregroundStyle(theme.text)
            }
            if let st = model.status {
                Text("\(st.sessions) sessions indexed").font(Typo.monoSmall).foregroundStyle(theme.muted)
                    .help("Database schema: version \(st.schema_version)")
                // Indexing is a daemon state: it lives here, not in a banner that would make the list jump.
                // List still empty (first launch): the large bar of its empty state takes over.
                if let i = st.ingest, i.running {
                    ProgressView(value: Double(i.files_done), total: Double(max(i.files_total, 1)))
                        .progressViewStyle(.linear).controlSize(.small).padding(.top, 2)
                    Text("Indexing \(i.files_done)/\(i.files_total)").font(Typo.monoSmall).foregroundStyle(theme.muted)
                        .help("Indexing: \(i.files_done) transcripts of \(i.files_total)")
                }
            }
        }
        .padding(10)
        .accessibilityElement(children: .combine)
    }

    // MARK: Bandeaux

    @ViewBuilder var banners: some View {
        if !model.daemonConnected {
            Banner(level: .error,
                   text: model.lastDataAt.map { d -> LocalizedStringKey in "The daemon is not responding. The data shown is from \(d.formatted(Format.time))." }
                       ?? "The daemon is not responding. No data loaded.") {
                Button("Retry") { model.restartDaemon() }.themedButton(primary: true)
            }
        }
        ForEach(model.accountSwitches) { w in
            Banner(level: .info,
                   text: "You switch accounts in \(AccountSwitch.shorten(w.configDir)) (\(w.otherName) then \(w.currentName)). Keep both signed in?") {
                Button("Split…") { model.splitTarget = w }.themedButton(primary: true)
                Button("Ignore") { Task { await model.act("profiles.ignore_switch", ["profile": .int(w.profileID)]) } }.themedButton()
            }
        }
        if let plan = model.restorePlan {
            let ids = plan["opened"]?.stringArray ?? []
            VStack(alignment: .leading, spacing: 0) {
                Banner(level: .info,
                       text: ids.count > 1 ? "\(ids.count) sessions were open before the restart. Reopen them in iTerm?"
                           : "1 session was open before the restart. Reopen it in iTerm?") {
                    Button(showRestoreList ? "Hide list" : "Choose…") { showRestoreList.toggle() }.themedButton()
                    Button("Restore") { model.restore(typeOnly: false) }.themedButton(primary: true).disabled(model.restoreChecked.isEmpty)
                    Button("Type only") { model.restore(typeOnly: true) }.themedButton().disabled(model.restoreChecked.isEmpty)
                        .help("Types the resume command without running it")
                    Button("Ignore") { model.dismissRestore() }.themedButton()
                }
                if showRestoreList {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(ids, id: \.self) { id in
                            Toggle(isOn: Binding(get: { model.restoreChecked.contains(id) },
                                                 set: { if $0 { model.restoreChecked.insert(id) } else { model.restoreChecked.remove(id) } })) {
                                Text(model.session(id)?.title ?? String(id.prefix(8))).font(Typo.body).foregroundStyle(theme.text)
                            }
                        }
                    }
                    .padding(.horizontal, 40).padding(.bottom, 10)
                    .background(theme.panel)
                }
            }
        }
        if let u = model.undo {
            Banner(level: .info, text: LocalizedStringKey(u.text)) {
                if !u.sessions.isEmpty { Button("Cancel") { model.applyUndo() }.themedButton(primary: true) }
                Button("Close") { model.undo = nil }.themedButton()
            }
            .task(id: u.text) {
                try? await Task.sleep(for: .seconds(12))
                if model.undo?.text == u.text { model.undo = nil }
            }
        }
    }
}

/// Menu commands and shortcuts (UX document §6).
struct AppCommands: Commands {
    @ObservedObject var model: AppModel

    var body: some Commands {
        CommandGroup(after: .appInfo) { CheckForUpdatesCommand() }
        CommandGroup(after: .sidebar) {
            // ⌘1 to ⌘6 in sidebar order: the shortcut can be guessed by looking at the list.
            ForEach(Pane.allCases, id: \.self) { p in
                Button(p.label) { model.pane = p }
                    .keyboardShortcut(p.shortcutKey)
            }
            Divider()
            Button(model.showDetail ? "Collapse overview" : "Show overview") { model.showDetail.toggle() }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .disabled(model.pane != .sessions)
            Button(model.showInspector ? "Hide session info" : "Show session info") { model.showInspector.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(model.pane != .sessions)
        }
        CommandGroup(after: .textEditing) {
            // A single field: ⇧⌘F also searches the content there, ⌘K keeps the current choice.
            Button("Search sessions") {
                model.pane = .sessions
                if model.searchKind == .names { model.searchKind = .everywhere }
                model.focusFilterToken += 1
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            Button("Filter list") { model.pane = .sessions; model.focusFilterToken += 1 }
                .keyboardShortcut("k", modifiers: [.command])
        }
        CommandGroup(replacing: .help) {
            Button("Setup Assistant…") { model.showOnboarding = true }
        }
        CommandMenu("Session") {
            let sel = model.selectedSessions
            Button("Next waiting session") { model.selectNextWaiting() }
                .keyboardShortcut("j", modifiers: [.command, .shift])
                .disabled(model.waitingSessions.isEmpty)
            Divider()
            // Always reachable, whatever the quotas: one entry per profile that has another account to move to.
            let movable = model.quotaCards.filter { c in model.quotaCards.contains { ProfileSwitchSheet.isTarget($0, for: c) } }
            Menu("Move recent sessions from") {
                ForEach(movable) { c in Button(c.label) { model.switchRequest = .init(card: c, mode: .move) } }
            }
            .disabled(movable.isEmpty)
            Menu("Change the effort of open sessions of") {
                ForEach(model.quotaCards) { c in Button(c.label) { model.switchRequest = .init(card: c, mode: .effort) } }
            }
            .disabled(model.quotaCards.isEmpty)
            Button("Restart open sessions…") { model.showRestart = true }
            Divider()
            Button("Go to tab / Wake") { model.primaryAction(model.selection) }
                .keyboardShortcut("o", modifiers: [.command])
                .disabled(sel.isEmpty)
            Button("Sleep") { model.sleep(sel) }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .disabled(!sel.contains { $0.state.isLive })
            Button("Wake") { model.wake(sel) }
                // ⌥⌘W (UX document) is taken by the File menu's "Tout fermer": ⌥⌘R (deviation noted).
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(!sel.contains { $0.state == .asleep })
            Button("Copy resume command") { if let s = sel.first { model.copyResumeCommand(s) } }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(sel.count != 1 || !(sel.first?.state.isResumable ?? false))
            Divider()
            Button("Pin / unpin") {
                model.setPinned(sel, !(sel.allSatisfy(\.pinned)))
            }
            .keyboardShortcut("p", modifiers: [.command, .option])
            .disabled(sel.isEmpty)
            Button("Find Duplicates…") { model.duplicatesScope = sel.count > 1 ? sel.map(\.id) : []; model.showDuplicates = true }
                .disabled(!model.daemonConnected)
            Divider()
            Button("Overview") { model.detailTab = .card }.keyboardShortcut("[", modifiers: [.command])
            Button("Transcript") { model.detailTab = .transcript }.keyboardShortcut("]", modifiers: [.command])
            Divider()
            let archived = !sel.isEmpty && sel.allSatisfy(\.isArchived)
            Button(archived ? "Unarchive" : "Archive") { model.setArchived(archived ? sel : sel.filter { !$0.isArchived }, !archived) }
                .keyboardShortcut("a", modifiers: [.command, .control])
                .disabled(sel.isEmpty)
            Button("Delete…") { model.confirmDelete = sel.map(\.id) }
                .keyboardShortcut(.delete, modifiers: [.command])
                .disabled(sel.isEmpty || sel.contains { $0.state.isLive })
        }
    }
}
