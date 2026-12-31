import AgtCore
import AgtQuota
import GRDB
import SwiftUI

/// Center panel: sheet (default) or transcript of a session; grouped bar for a multiple selection.
struct DetailPane: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel

    var body: some View {
        let sel = model.selectedSessions
        // Matches: only during a search that found messages in this session;
        // otherwise the tab falls back to the sheet, without losing the choice for the next session.
        let single = sel.count == 1 ? sel.first : nil
        let match = single.flatMap { model.contentMatch($0.id) }
        let tab = model.detailTab == .matches && match == nil ? .card : model.detailTab
        VStack(spacing: 0) {
            // Pane header, whatever its content: tabs in the center, pane buttons on the right, in the on-screen
            // order of the panes (sheet, then session info when hidden) as at the end of the list.
            ZStack {
                if single != nil {
                    Picker("View", selection: Binding(get: { tab }, set: { model.detailTab = $0 })) {
                        Text("Overview").tag(DetailTab.card)
                        Text("Transcript").tag(DetailTab.transcript)
                        // No count: the list row and the tab give it, and the sheet stays narrow.
                        if match != nil { Text("Matches").tag(DetailTab.matches) }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                HStack(spacing: 10) {
                    Spacer()
                    PaneButton.detail(model)
                    if !model.showInspector { PaneButton.inspector(model) }
                }
                .padding(.horizontal, 12)
            }
            // Height of the list's search row (10 + 28 + 10): the buttons of both panes on one line.
            .frame(height: 48)
            Rectangle().fill(theme.line).frame(height: 1)
            Group {
                if sel.count > 1 {
                    MultiSelectionView(sessions: sel)
                } else if let s = single {
                    switch tab {
                    case .card: SessionCard(sessionID: s.id).id(s.id)
                    case .transcript: TranscriptView(sessionID: s.id).id(s.id)
                    case .matches:
                        if let match { MatchesView(sessionID: s.id, match: match).id(s.id) }
                    }
                } else {
                    EmptyState(symbol: "sidebar.squares.right", title: "No session selected",
                               message: "Choose a session in the list: ↑↓ then Return to go to its tab.") { EmptyView() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.bg)
    }
}

/// Sheet loading: reads only the database, so it is instant, even for an archived session.
@MainActor
final class DetailLoader: ObservableObject {
    @Published var detail: SessionDetail?
    @Published var missing = false
    /// Its watch runs, or nothing is known of its process: something can be handed to it without a prompt.
    @Published var listening = true
    func load(_ model: AppModel, _ id: String) {
        guard let db = model.openDB() else { return }
        Task {
            let d = try? await db.read { try Queries.detail($0, id: id) }
            self.detail = d
            self.missing = d == nil
            self.listening = (d?.summary.pid).map { WatchFiles.isListening(session: id, pid: $0) } ?? true
        }
    }
}

struct SessionCard: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @StateObject private var loader = DetailLoader()
    @StateObject private var analysis = AnalysisLoader()
    @StateObject private var dest = DestLoader()
    /// `LimitBanner`'s state, loaded with the rest of the card: an empty banner never appears, so it cannot load itself.
    @StateObject private var limit = LimitLoader()
    @StateObject private var recap = TurnRecapLoader()
    let sessionID: String

    var body: some View {
        ScrollView {
            if let d = loader.detail {
                let s = model.session(sessionID) ?? d.summary
                VStack(alignment: .leading, spacing: 18) {
                    header(s, d)
                    SessionActionBar(session: s, destStates: dest.states, detail: d)
                    LimitBanner(loader: limit, session: s)
                    if let at = s.wakeAt { ScheduledWakeRow(session: s, at: at) }
                    if s.state.isLive, let c = model.sharedCheckout(s.id) { SharedCheckoutBanner(checkout: c, session: s.id) }
                    if s.state.isLive && s.isWaiting, let r = recap.recap { TurnRecapSection(recap: r) }
                    if let t = d.tasks { tasksSection(t) }
                    JournalSection(sessionID: sessionID, detail: d, runs: analysis.runs, failure: analysis.failures["journal"])
                    if !d.openPoints.isEmpty || !d.texts.isEmpty { PointsSection(session: s, points: d.openPoints, request: d.openItemsRequest, listening: loader.listening) }
                    AnalysesSection(sessionID: sessionID, analyses: analysis.analyses, runs: analysis.runs, failures: analysis.failures)
                    DestinationsSection(loader: dest, sessionID: sessionID)
                    copiesSection(d)
                    if s.pid != nil { processSection(s) }
                    if let note = d.sleepNote, s.state == .asleep {
                        VStack(alignment: .leading, spacing: 6) {
                            SectionHeader(text: "Asleep")
                            Text("\(Format.date(s.sleptAt)) · \(note)").font(Typo.secondary).foregroundStyle(theme.muted)
                        }
                    }
                    if !d.files.isEmpty { filesSection(d) }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if loader.missing {
                EmptyState(symbol: "questionmark.folder", title: "Session not found", message: "It may have been deleted.") { EmptyView() }
            } else {
                ProgressView().padding(40)
            }
        }
        .onAppear {
            loader.load(model, sessionID); analysis.load(model, sessionID); dest.load(model, sessionID); limit.load(model, sessionID)
            recap.load(model, sessionID, lastMessageAt: model.session(sessionID)?.lastMessageAt)
        }
        .onChange(of: model.session(sessionID)?.lastMessageAt) { _, v in recap.load(model, sessionID, lastMessageAt: v) }
        .onChange(of: model.lastDataAt) { _, _ in loader.load(model, sessionID); analysis.load(model, sessionID); dest.load(model, sessionID); limit.load(model, sessionID) }
    }

    func header(_ s: SessionSummary, _ d: SessionDetail) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                SessionStateIcon(s)
                SessionNameField(session: s, proposal: d.texts.first { $0.field == "title" })
            }
            HStack(spacing: 8) {
                // The Claude Code name is the normal case: only fallbacks are flagged.
                if s.titleOrigin != .claude { Chip(text: originLabel(s.titleOrigin)).help(originHelp(s.titleOrigin)) }
                // A waiting session says so instead of "Vivante": that is what calls for an action.
                if s.state.isLive, let w = s.waitingFor {
                    Text(Waiting.label(w, since: s.statusSince)).font(Typo.secondary.weight(.semibold)).foregroundStyle(theme.warn)
                } else if s.isStalled, let since = s.noOutputSince {
                    Text(StallDetector.label(since: since)).font(Typo.secondary.weight(.semibold)).foregroundStyle(theme.warn)
                        .help("Working, but nothing has come out and its processes are idle: it may be stuck.")
                } else {
                    Text(SessionStateIcon.label(s) + (s.endedAt.map { " · " + L(format: "closed %@", Format.date($0)) } ?? ""))
                        .font(Typo.secondary).foregroundStyle(theme.muted)
                }
                if s.pinned { Label("pinned", systemImage: "pin.fill").font(Typo.secondary).foregroundStyle(theme.muted) }
            }
            HStack(spacing: 10) {
                Text(Format.path(s.project)).font(Typo.mono).foregroundStyle(theme.muted).lineLimit(1).truncationMode(.head)
                    .help(s.project ?? "").textSelection(.enabled)
                if let b = s.gitBranch { Label(b, systemImage: "arrow.triangle.branch").font(Typo.mono).foregroundStyle(theme.muted) }
            }
            Text("\(s.messageCount) messages · \(d.toolCallCount) tool calls · \(Format.date(s.startedAt)) → \(Format.date(s.lastMessageAt))")
                .font(Typo.secondary).foregroundStyle(theme.muted)
        }
    }

    func originLabel(_ o: TextOrigin) -> String {
        switch o {
        case .user: return L("not yet in Claude Code")
        case .generated: return L("title suggested by the app")
        case .claude: return L("Claude Code name")
        case .firstPrompt: return L("first prompt")
        case .missing: return L("untitled")
        }
    }

    func originHelp(_ o: TextOrigin) -> String {
        switch o {
        case .user: return L("Renamed in the app while it was running: the name will be written into Claude Code when it stops.")
        case .generated: return L("Claude Code has not named this session yet: the app shows the title written by the LLM engine.")
        case .claude: return L("Name given by Claude Code (/rename, -n, a hook or its automatic title).")
        case .firstPrompt: return L("Neither Claude Code nor the LLM engine has named this session: the app shows the start of the first prompt.")
        case .missing: return L("No name or prompt for this session.")
        }
    }

    func copiesSection(_ d: SessionDetail) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(text: "Copies")
            ForEach(d.copies.filter { !$0.isSubagent }, id: \.path) { c in
                HStack(spacing: 8) {
                    Chip(text: c.profile)
                    CopyStateBadge(state: c.state)
                    Text(Format.bytes(c.size)).font(Typo.mono).foregroundStyle(theme.muted)
                    Text(c.path).font(Typo.monoSmall).foregroundStyle(theme.muted).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
            }
            if !d.subagents.isEmpty {
                Text("\(d.subagents.count) subagent\(d.subagents.count > 1 ? "s" : "") · \(d.subagents.map(\.messageCount).reduce(0, +)) messages")
                    .font(Typo.secondary).foregroundStyle(theme.muted)
            }
        }
    }

    func processSection(_ s: SessionSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(text: "Processes")
            FlowLayout(spacing: 14, lineSpacing: 4) {
                Text("pid \(s.pid.map(String.init) ?? "—")").font(Typo.mono)
                Text(s.tty ?? L("no terminal")).font(Typo.mono)
                Text(s.itermTab.map { L(format: "window %lld · tab %lld", s.itermWindow ?? 0, $0) } ?? L("unknown tab")).font(Typo.mono)
                Text("memory \(Format.bytes(s.rssBytes))").font(Typo.mono)
                    .help("Memory footprint of the session and its child processes (MCP servers…), as in Activity Monitor")
                if let w = s.waitingFor {
                    Text(Waiting.label(w, since: s.statusSince)).font(Typo.secondary).foregroundStyle(theme.warn)
                } else {
                    Text(s.liveStatus == "busy" ? "busy" : "idle").font(Typo.secondary)
                }
                if s.hook?.backgroundWork == true {
                    Text("Background tasks running").font(Typo.secondary)
                }
                if s.isUnread { Text("Turn finished, not seen yet").font(Typo.secondary) }
            }
            .foregroundStyle(theme.muted)
        }
    }

    /// The session's native task list: "3/7 faites, en cours : X", then each task.
    func tasksSection(_ t: TaskListSummary) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(t.items) { i in
                    HStack(spacing: 8) {
                        Image(systemName: i.status == .completed ? "checkmark.circle.fill" : i.status == .inProgress ? "circle.dotted.circle" : "circle")
                            .font(.system(size: 11))
                            .foregroundStyle(i.status == .completed ? theme.ok : i.status == .inProgress ? theme.accent : theme.muted)
                            .accessibilityLabel(i.status == .completed ? L("done") : i.status == .inProgress ? L("in progress") : L("to do"))
                        Text(i.subject).font(Typo.secondary).foregroundStyle(i.status == .completed ? theme.muted : theme.text)
                            .lineLimit(2).textSelection(.enabled)
                    }
                }
            }
            .padding(.top, 4)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                SectionHeader(text: "Tasks")
                Text(TaskSummaryText.line(t)).font(Typo.secondary).foregroundStyle(theme.text)
            }
        }
    }

    /// Stored operation (`files_touched.op`), in words.
    static func fileOpLabel(_ op: String) -> String {
        switch op {
        case "read": L("read")
        case "edit": L("edited")
        case "write": L("written")
        default: op
        }
    }

    func filesSection(_ d: SessionDetail) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(d.files.prefix(200), id: \.path) { f in
                    HStack(spacing: 8) {
                        Text(Self.fileOpLabel(f.op)).font(Typo.monoSmall).foregroundStyle(theme.muted).frame(width: 90, alignment: .leading)
                        Text("×\(f.count)").font(Typo.monoSmall).foregroundStyle(theme.muted).frame(width: 36, alignment: .trailing)
                        Text(f.path).font(Typo.monoSmall).foregroundStyle(theme.text).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    }
                }
            }
            .padding(.top, 4)
        } label: {
            SectionHeader(text: "Files touched (\(d.files.count))")
        }
    }
}

/// Actions by state (UX document §4.2); the same commands as the CLI. Labels with a symbol; if the
/// panel is too narrow, symbols alone (label in the tooltip and for VoiceOver).
struct SessionActionBar: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let session: SessionSummary
    var destStates: [DestState] = []
    /// Copies and default resume profile, for the profile menu next to the main action.
    var detail: SessionDetail? = nil

    var body: some View {
        // All labels, then the primary button alone with its label, then all icons.
        ViewThatFits(in: .horizontal) {
            bar(primaryCompact: false, compact: false)
            bar(primaryCompact: false, compact: true)
            bar(primaryCompact: true, compact: true)
        }
        .disabled(!model.daemonConnected)
    }

    func bar(primaryCompact: Bool, compact: Bool) -> some View {
        let s = session
        return HStack(spacing: 8) {
            if let b = model.sessionBusy[s.id] {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(b.label).font(Typo.secondary).foregroundStyle(theme.muted).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            } else {
            switch s.state {
            case .live, .inactive:
                Button { model.open(s) } label: { ActionLabel(title: "Go to tab", symbol: "arrow.up.forward.app", compact: primaryCompact) }
                    .themedButton(primary: true).keyboardShortcut(.defaultAction)
                profileMenu(s, compact: compact)
                if s.canSleep {
                    Button { model.sleep([s]) } label: { ActionLabel(title: "Sleep", symbol: "moon.zzz", compact: compact) }
                        .themedButton().disabled(s.pinned)
                }
                pinButton(s, compact: compact)
            case .asleep:
                Button { model.wake([s]) } label: { ActionLabel(title: "Wake", symbol: "sunrise", compact: primaryCompact) }
                    .themedButton(primary: true).keyboardShortcut(.defaultAction)
                profileMenu(s, compact: compact)
                Button { model.copyResumeCommand(s) } label: { ActionLabel(title: "Copy command", symbol: "doc.on.doc", compact: compact) }
                    .themedButton()
                pinButton(s, compact: compact)
            case .stopped:
                Button { model.open(s) } label: { ActionLabel(title: "Use", symbol: "play", compact: primaryCompact) }
                    .themedButton(primary: true).keyboardShortcut(.defaultAction)
                profileMenu(s, compact: compact)
                Button { model.copyResumeCommand(s) } label: { ActionLabel(title: "Copy command", symbol: "doc.on.doc", compact: compact) }
                    .themedButton()
                pinButton(s, compact: compact)
            case .readOnly:
                Label("Transcript gone: can no longer be resumed", systemImage: "eye").font(Typo.secondary).lineLimit(1)
            }
            }
            if !s.state.isLive, model.sessionBusy[s.id] == nil {
                Button { model.setArchived([s], !s.isArchived) } label: {
                    ActionLabel(title: s.isArchived ? "Unarchive" : "Archive", symbol: s.isArchived ? "tray.and.arrow.up" : "archivebox", compact: compact)
                }
                .themedButton()
            }
            RetrospectiveButton(sessionID: s.id, compact: compact)
            Menu {
                // A running session moves from the profile menu ("Move and resume in"); this one copies without resuming.
                if model.multiProfile && !s.state.isLive && s.state != .readOnly && model.sessionBusy[s.id] == nil {
                    Menu("Move to…") {
                        ForEach(model.enabledProfiles.filter { !s.profiles.contains($0.displayLabel) }, id: \.id) { p in
                            Button(p.displayLabel) { model.move([s], to: p) }
                        }
                    }
                }
                SendToMenu(states: destStates, sessionID: s.id)
                if model.busInfos.contains(where: { $0.bus.hasPrefix("espace-") }), s.state != .readOnly {
                    Button("Send to a colleague…") { model.sendTarget = SendTarget(id: s.id) }
                }
                if s.state.isLive { Button("Copy command") { model.copyResumeCommand(s) } }
                Button("Copy ID") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s.id, forType: .string) }
                Divider()
                if s.canSleep { Button("Sleep and archive") { model.setArchived([s], true) } }
                Button(s.state == .readOnly ? "Remove from database…" : "Delete…", role: .destructive) { model.confirmDelete = [s.id] }
                    .disabled(s.state.isLive)
            } label: { ActionLabel(title: "More", symbol: "ellipsis.circle", compact: compact) }
            .menuStyle(.borderlessButton).fixedSize()
            .accessibilityLabel("More actions")
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    func profileMenu(_ s: SessionSummary, compact: Bool) -> some View {
        if model.multiProfile, !s.isOpenCode, let d = detail, d.summary.id == s.id {
            ResumeProfileMenu(session: s, detail: d, compact: compact)
        }
    }

    func pinButton(_ s: SessionSummary, compact: Bool) -> some View {
        Button { model.setPinned([s], !s.pinned) } label: {
            ActionLabel(title: s.pinned ? "Unpin" : "Pin", symbol: s.pinned ? "pin.slash" : "pin", compact: compact)
        }
        .themedButton()
    }
}

/// Profile the session resumes in, next to the main action, and the choice of another one. A resume elsewhere first
/// brings that profile's copy up to date; a running session is moved there (put to sleep, copied, resumed).
struct ResumeProfileMenu: View {
    @EnvironmentObject var model: AppModel
    let session: SessionSummary
    let detail: SessionDetail
    var compact = false

    var body: some View {
        let s = session
        let plan = detail.resumeSetup
        let current = plan?.account ?? detail.resumeProfile
        Menu {
            if let c = current { Section(Self.reason(c)) {} }
            if let plan, plan.model != nil || plan.effort != nil {
                Section(L(format: "Starts with %@", model.setupText(account: nil, model: plan.model, effort: plan.effort))) {}
            }
            Section(s.state.isLive ? L("Move and resume in") : L("Resume in")) {
                ForEach(model.enabledProfiles.filter { !(s.state.isLive && $0.id == current?.profileID) }, id: \.id) { p in
                    Button { model.resume(s, in: p) } label: {
                        let title = itemTitle(p)
                        if !s.state.isLive && p.id == current?.profileID { Label(title, systemImage: "checkmark") } else { Text(title) }
                    }
                }
            }
            if model.currentSetup.resumes, let plan {
                Section {
                    if plan.reason != .own { Button("Resume as it was") { model.resumeAsItWas(s) } }
                    OwnSetupToggle(session: s)
                }
            }
        } label: {
            if let c = current {
                ActionLabel(title: "in \(c.label)", symbol: "person.crop.circle", compact: compact)
            } else {
                ActionLabel(title: "Profile", symbol: "person.crop.circle", compact: compact)
            }
        }
        .menuStyle(.borderedButton).fixedSize()
        .help(current.map(Self.reason) ?? L("Choose the profile to resume in"))
        .accessibilityLabel(current.map(Self.reason) ?? L("Choose the profile to resume in"))
    }

    static func reason(_ c: ResumeProfile) -> String {
        switch c.reason {
        case .running: L(format: "Running in %@", c.label)
        case .asleep: L(format: "Put to sleep in %@: resumes there", c.label)
        case .mostComplete: L(format: "Resumes in %@: most complete copy", c.label)
        case .current: L(format: "Resumes in %@: the account you use right now", c.label)
        }
    }

    /// "claude-1 — copy up to date · 5 h 40 % · week 12 %"
    func itemTitle(_ p: ProfileRow) -> String {
        let copy = detail.copies.first { !$0.isSubagent && $0.state != "gone" && $0.configDir == p.configDir }
        let state: String
        switch copy?.state {
        case "identical": state = L("copy up to date")
        case "behind": state = L("copy behind: updated first")
        case "diverged": state = L("copies differ: merged first")
        default: state = L("no copy: copied first")
        }
        return ([p.displayLabel + " — " + state] + quota(p)).joined(separator: " · ")
    }

    func quota(_ p: ProfileRow) -> [String] {
        guard let q = model.quotaCards.first(where: { $0.profileID == p.id }) else { return [] }
        let now = Date()
        var out: [String] = []
        // Left, like the menu bar and the Quotas pane: "86 %" read as what remains when it was what was used.
        if let f = q.session(now: now) { out.append(L(format: "5 h %lld %% left", Int((100 - f.used).rounded()))) }
        if let w = q.forecast("seven_day"), w.reset > now { out.append(L(format: "week %lld %% left", Int((100 - w.used).rounded()))) }
        return out
    }
}

/// The session keeps its own account, model and effort when it resumes, whatever the current setup.
struct OwnSetupToggle: View {
    @EnvironmentObject var model: AppModel
    let session: SessionSummary
    var body: some View {
        Toggle("Always keep its own account and model", isOn: Binding(get: { model.ownSetupSessions.contains(session.id) },
                                                                     set: { model.setOwnSetup(session, $0) }))
    }
}

/// Multiple selection: "N sessions sélectionnées" with the grouped actions.
struct MultiSelectionView: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let sessions: [SessionSummary]

    var body: some View {
        let live = sessions.filter { $0.state.isLive }
        let asleep = sessions.filter { $0.state == .asleep }
        let ram = live.compactMap(\.rssBytes).reduce(0, +)
        VStack(alignment: .leading, spacing: 14) {
            Text("\(sessions.count) sessions selected").font(Typo.viewTitle).foregroundStyle(theme.text)
            Text("\(live.count) live (\(Format.bytes(ram))) · \(asleep.count) asleep · \(sessions.filter(\.pinned).count) pinned")
                .font(Typo.secondary).foregroundStyle(theme.muted)
            FlowLayout(spacing: 8) {
                Button("Sleep (\(live.filter { !$0.pinned }.count))") { model.sleep(sessions) }.themedButton(primary: true)
                    .disabled(live.isEmpty)
                Button("Wake (\(asleep.count))") { model.wake(sessions) }.themedButton().disabled(asleep.isEmpty)
                Button("Pin") { model.setPinned(sessions, true) }.themedButton()
                Button(model.isBusy("report", sessions.map(\.id)) ? "Report in progress…" : "Report on selection") { model.report(sessions) }
                    .themedButton()
                    .disabled(!model.llmConfigured || model.isBusy("report", sessions.map(\.id)))
                    .help(model.llmConfigured ? "Summary of the chosen sessions (multi-session report)" : "No provider set up")
                // Also in the list's context menu, where it went unnoticed (2026-12-18).
                Button("Open a room…") { model.proposeRoom(sessions) }
                    .themedButton()
                    .disabled(sessions.filter { $0.state.isLive || $0.state.isResumable }.count < 2)
                Button("Find duplicates") { model.duplicatesScope = sessions.map(\.id); model.showDuplicates = true }
                    .themedButton().disabled(!model.llmConfigured)
                if model.multiProfile {
                    Menu("Move to…") {
                        ForEach(model.enabledProfiles, id: \.id) { p in Button(p.displayLabel) { model.move(sessions, to: p) } }
                    }
                    .fixedSize()
                    .disabled(sessions.contains { model.sessionBusy[$0.id] != nil })
                }
                let inLists = sessions.filter { !$0.isArchived }, closed = sessions.filter { !$0.state.isLive }
                if inLists.isEmpty {
                    Button("Unarchive (\(sessions.count))") { model.setArchived(sessions, false) }.themedButton()
                } else {
                    Button("Archive (\(inLists.count))") { model.setArchived(inLists, true) }.themedButton()
                }
                Button("Delete (\(closed.count))…") { model.confirmDelete = closed.map(\.id) }.themedButton().disabled(closed.isEmpty)
            }
            .disabled(!model.daemonConnected)
            Rectangle().fill(theme.line).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(sessions) { s in
                        HStack(spacing: 8) {
                            SessionStateIcon(s)
                            Text(s.title).font(Typo.body).foregroundStyle(theme.text).lineLimit(1)
                            Spacer()
                            Text(Format.bytes(s.rssBytes)).font(Typo.mono).foregroundStyle(theme.muted)
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
