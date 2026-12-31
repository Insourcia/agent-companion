import AgtCore
import SwiftUI

/// Sessions › list (UX document §4.1): dense, sortable table, subagents collapsed under their parent.
struct SessionsList: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @AppStorage("density") private var density = "compacte"
    @SceneStorage("sessionColumns") private var columns = TableColumnCustomization<ListRow>()
    @State private var sortOrder = [KeyPathComparator(\ListRow.lastActivity, order: .reverse)]
    /// Sort chosen during the search: it also applies to sessions found by content, which otherwise
    /// stay in relevance order.
    @State private var searchSorted = false
    @FocusState private var filterFocused: Bool
    /// Text of the search field. It reaches `model.filterText`, which filters the list and moves the selection,
    /// once typing pauses (`searchDelay`): applying it on every keystroke redrew the list and the detail pane
    /// several times per letter.
    @State private var query = ""
    @State private var queryTask: Task<Void, Never>?
    static let searchDelay = Duration.milliseconds(120)

    var rowHeight: CGFloat { density == "confortable" ? 44 : 28 }

    /// Search: those found by name first, sorted like the list; those found by content
    /// next, by relevance as long as no sort has been chosen during the search.
    var sortedRows: [ListRow] {
        let rows = model.rows
        guard model.isSearching else { return rows.sorted(using: sortOrder) }
        let names = rows.filter(\.byName).sorted(using: sortOrder)
        let content = rows.filter { !$0.byName }
        return names + (searchSorted ? content.sorted(using: sortOrder) : content)
    }

    var body: some View { list(sortedRows) }

    /// The rows are computed once per update and handed down, instead of being recomputed by each user.
    func list(_ rows: [ListRow]) -> some View {
        VStack(spacing: 0) {
            filterBar(rows)
            if model.sessions.isEmpty {
                emptyList
            } else if model.isSearching && model.searchLayout == .model && model.searchKind.includesContent {
                ModelSearchList()
            } else if model.isSearching && model.searchLayout == .excerpts && model.searchKind.includesContent {
                ExcerptsList(rows: rows)
            } else if model.isSearching && rows.isEmpty {
                SearchEmptyState()
            } else {
                table(rows)
            }
        }
        .background(theme.bg)
        .onChange(of: model.focusFilterToken) { _, _ in filterFocused = true }
        .onChange(of: query) { _, q in scheduleQuery(q) }
        .onChange(of: model.filterText) { old, t in
            // Set from elsewhere (menu bar, deep link, another view clearing it): the field shows it.
            if t != query { queryTask?.cancel(); query = t }
            if t.trimmingCharacters(in: .whitespaces).isEmpty { searchSorted = false }
            if old.trimmingCharacters(in: .whitespaces) != t.trimmingCharacters(in: .whitespaces) {
                model.searchTextEdited()
                model.runSearch()
            }
            if !t.isEmpty { followFilter(rows) }
        }
        .onChange(of: model.searchKind) { _, _ in model.runSearch() }
        .onChange(of: model.searchPeriod) { _, _ in model.runSearch() }
        .onChange(of: model.searchProject) { _, _ in model.runSearch() }
        .onChange(of: model.searchIncludeArchived) { _, _ in model.runSearch() }
        .onChange(of: model.searchLayout) { _, _ in model.runSearch() }
        .onChange(of: model.scopedProfile) { _, _ in if model.isSearching { model.runSearch() } }
        // Sessions found by content arrive after typing: with no session selected, the first one.
        .onChange(of: model.contentMatches?.query) { _, _ in if model.isSearching { followFilter(rows) } }
        // State filter changed, or session moved to another state: the detail pane does not show a missing row.
        .onChange(of: Set(rows.map(\.id))) { _, visible in dropHidden(visible, rows) }
        .onChange(of: sortOrder) { _, _ in if model.isSearching { searchSorted = true } }
        .task { try? await Task.sleep(for: .milliseconds(120)); filterFocused = true }
        .onAppear { query = model.filterText; model.refreshIdleCandidates() }
    }

    func filterBar(_ rows: [ListRow]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(theme.muted).accessibilityHidden(true)
                    TextField("Search names, projects and content…", text: $query)
                        .textFieldStyle(.plain)
                        .font(Typo.body)
                        .foregroundStyle(theme.text)
                        .focused($filterFocused)
                        .accessibilityLabel("Search sessions")
                        // Escape first stops a running model search, then clears the field.
                        .onExitCommand { if model.modelRunning { model.stopModelSearch() } else { setQuery("") } }
                        .onKeyPress(.downArrow) { moveSelection(1); return .handled }
                        .onKeyPress(.upArrow) { moveSelection(-1); return .handled }
                        .onSubmit {
                            // Return acts on what is typed, even before the pause that applies it.
                            applyQuery()
                            // Model presentation: Return asks the question, instead of opening the selected session.
                            if model.searchLayout == .model && model.searchKind.includesContent { model.runModelSearch(); return }
                            followFilter()
                            model.primaryAction(model.selection)
                        }
                    if !query.isEmpty {
                        Button { setQuery("") } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(theme.muted).accessibilityLabel("Clear search")
                            .help("Clear search (Esc)")
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(theme.panel))
                // Per-profile scope: next to the field, because it applies to the list as well as to the search.
                if model.multiProfile { ProfileScopePicker() }
            }
            // Collapsed panes: the button that reopens them sits at the edge of the list, which never collapses.
            .modifier(ReopenPaneButtons())
            if model.isSearching {
                SearchFilterBar(rows: rows)
            } else {
                stateBar
            }
        }
        .padding(10)
    }

    /// State, pin and list actions. Narrow list (see `SearchFilterBar`): the actions move below the state,
    /// then the state becomes a menu, instead of overflowing the list on both sides.
    var stateBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { scopePicker.pickerStyle(.segmented); pinnedToggle; Spacer(minLength: 8); listActions }
            VStack(alignment: .leading, spacing: 8) {
                scopePicker.pickerStyle(.segmented)
                HStack(spacing: 8) { pinnedToggle; Spacer(minLength: 8); listActions }
            }
            HStack(spacing: 8) { scopePicker.pickerStyle(.menu); pinnedToggle; Spacer(minLength: 8); listActions }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) { scopePicker.pickerStyle(.menu); pinnedToggle }
                HStack(spacing: 8) { Spacer(minLength: 0); listActions }
            }
        }
    }

    var scopePicker: some View {
        Picker("State", selection: $model.scope) {
            Text("Live \(model.count(.live))").tag(SessionFilter.Scope.live)
            Text("Asleep \(model.count(.asleep))").tag(SessionFilter.Scope.asleep)
            Text("Stopped \(model.count(.stopped))").tag(SessionFilter.Scope.stopped)
            Text("Archived \(model.count(.archived))").tag(SessionFilter.Scope.archived)
            Text("All \(model.count(.all))").tag(SessionFilter.Scope.all)
        }
        .labelsHidden()
        .fixedSize()
        .help("State of the sessions shown. Typed text searches every state.")
    }

    var pinnedToggle: some View {
        Toggle(isOn: $model.pinnedOnly) { Label("Pinned", systemImage: "pin") }
            .toggleStyle(.button)
            .accessibilityLabel("Pinned only")
    }

    /// List actions: here rather than in the toolbar, among the pane buttons.
    @ViewBuilder var listActions: some View {
        Button { model.duplicatesScope = []; model.showDuplicates = true } label: {
            Label("Duplicates", systemImage: "square.on.square")
        }
        .themedButton()
        .help(model.llmConfigured ? "Find topics split across several sessions" : "Find duplicates: no LLM provider set up")
        .disabled(!model.daemonConnected)
        let idle = model.liveIdleCandidates.count
        if idle > 0 {
            Button("Sleep idle ones (\(idle))") { model.sleepIdle() }
                .themedButton()
                .help("Live sessions idle for longer than the hibernation threshold, except pinned ones")
        }
    }

    @ViewBuilder var emptyList: some View {
        if let i = model.status?.ingest, i.running {
            EmptyState(symbol: "tray.and.arrow.down", title: "Indexing",
                       message: "\(i.files_done) of \(i.files_total) transcripts read. The list fills in as it goes.") {
                ProgressView(value: Double(i.files_done), total: Double(max(i.files_total, 1))).frame(width: 240)
            }
        } else if !model.daemonConnected && model.openDB() == nil {
            EmptyState(symbol: "bolt.horizontal.circle", title: "The daemon is not responding",
                       message: "No indexed data yet. The daemon reads Claude Code transcripts as soon as it runs.") {
                Button("Restart the daemon") { model.restartDaemon() }.themedButton(primary: true)
            }
        } else {
            EmptyState(symbol: "rectangle.stack", title: "No sessions",
                       message: "No Claude Code transcript found in the enabled profiles. Settings › Profiles to enable others.") {
                SettingsLink { Text("Open settings") }.themedButton()
            }
        }
    }

    func table(_ rows: [ListRow]) -> some View {
        Table(of: ListRow.self, selection: $model.selection, sortOrder: $sortOrder, columnCustomization: $columns) {
            TableColumn("State") { (r: ListRow) in
                if r.isSubagent {
                    Image(systemName: "arrow.turn.down.right").cellForeground().accessibilityLabel("Subagent")
                } else if let b = model.sessionBusy[r.session.id] {
                    ProgressView().controlSize(.small).help(b.label).accessibilityLabel(b.label)
                } else {
                    SessionStateIcon(r.session)
                }
            }
            .width(34)
            .customizationID("etat")
            .disabledCustomizationBehavior(.visibility)

            TableColumn("Title", value: \ListRow.title) { (r: ListRow) in
                titleCell(r)
            }
            .width(min: 200, ideal: 280)
            .customizationID("titre")
            .disabledCustomizationBehavior(.visibility)

            TableColumn("Model", value: \ListRow.model) { (r: ListRow) in ModelChip(model: r.model) }
                .width(min: 50, ideal: 70)
                .customizationID("modele")

            TableColumn("Last activity", value: \ListRow.lastActivity) { (r: ListRow) in
                // A waiting session says since when: that is the time that matters, not that of the last message.
                if !r.isSubagent, r.session.state.isLive, r.session.isWaiting {
                    Text(Waiting.short(since: r.session.statusSince)).font(Typo.numbers.weight(.medium)).cellForeground(tone: .warn).lineLimit(1)
                        .help(Waiting.label(r.session.waitingFor ?? "", since: r.session.statusSince))
                } else if !r.isSubagent, r.session.isStalled, let since = r.session.noOutputSince {
                    // Says it is working while nothing comes out: maybe stuck.
                    Text(StallDetector.short(since: since)).font(Typo.numbers.weight(.medium)).cellForeground(tone: .warn).lineLimit(1)
                        .help(L("Working, but nothing has come out and its processes are idle: it may be stuck.") + " " + StallDetector.label(since: since))
                } else if !r.isSubagent, PromptCacheWatch.watched(r.session), let c = model.promptCaches[r.session.id], c.isWarm(at: Date()) {
                    // Every open session a message would read the cache of shows its countdown, not only those waiting
                    // for a reply: a message before it runs out costs far less. The same rule as the menu bar, so the
                    // list never shows a session closer to its end than the one the bar counts down.
                    HStack(spacing: 6) {
                        Text(Format.ago(r.lastActivity)).font(Typo.numbers).cellForeground().lineLimit(1)
                        CacheTimer(cache: c)
                    }
                } else {
                    Text(Format.ago(r.lastActivity)).font(Typo.numbers).cellForeground().lineLimit(1)
                }
            }
            .width(min: 90, ideal: 140)
            .customizationID("activite")

            TableColumn("Closed", value: \ListRow.closed) { (r: ListRow) in
                if !r.isSubagent, !r.session.state.isLive {
                    Text(Format.ago(r.closed)).font(Typo.numbers).cellForeground().lineLimit(1)
                        .help(r.closed > 0 ? Format.date(r.closed) : L("Closed before Agent Companion could note when."))
                }
            }
            .width(min: 80, ideal: 110)
            .customizationID("fermeture")
            // Nothing to show while the list only has open sessions; a search goes through every state.
            .defaultVisibility(model.scope == .live && !model.isSearching ? .hidden : .visible)

            TableColumn("Project", value: \ListRow.project) { (r: ListRow) in
                Text(r.project).font(Typo.secondary).cellForeground().lineLimit(1)
                    .help(r.session.project ?? "")
            }
            .width(min: 80, ideal: 150)
            .customizationID("projet")

            TableColumn("Messages", value: \ListRow.messages) { (r: ListRow) in
                Text("\(r.messages)").font(Typo.mono).cellForeground().frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 50, ideal: 70)
            .customizationID("messages")

            TableColumn("Memory", value: \ListRow.ram) { (r: ListRow) in
                Text(r.ram > 0 ? Format.bytes(r.ram) : "").font(Typo.mono).cellForeground()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 60, ideal: 80)
            .customizationID("ram")

            TableColumn("Profiles") { (r: ListRow) in
                if !r.isSubagent { ProfileBadges(profiles: r.session.profiles) }
            }
            .width(min: 60, ideal: 120)
            .customizationID("profils")
            .defaultVisibility(model.multiProfile ? .visible : .hidden)
        } rows: {
            ForEach(rows) { r in
                if let kids = r.children {
                    DisclosureTableRow(r) { ForEach(kids) { TableRow($0) } }
                } else {
                    TableRow(r)
                }
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .scrollContentBackground(.hidden)
        .background(theme.bg)
        .contextMenu(forSelectionType: String.self) { ids in
            SessionMenu(ids: ids)
        } primaryAction: { ids in
            model.primaryAction(ids)
        }
        .onKeyPress(.return) { model.primaryAction(model.selection); return .handled }
        // ⌘C on the list: resume command (in text fields, ⌘C stays the usual copy).
        .onCopyCommand {
            if let s = model.selectedSessions.first, model.selectedSessions.count == 1, s.state.isResumable { model.copyResumeCommand(s) }
            return []
        }
        .accessibilityLabel("Sessions")
    }

    /// The selection follows the filter: a session hidden by the typed text does not stay shown in the detail pane
    /// (nor targeted by Return); the first visible row replaces it.
    func followFilter(_ rows: [ListRow]? = nil) {
        let rows = rows ?? sortedRows
        let visible = Set(rows.map(\.id))
        let kept = model.selection.filter { visible.contains(String($0.split(separator: "/").first ?? "")) }
        if kept.isEmpty {
            let first: Set<String> = rows.first.map { [$0.id] } ?? []
            if first != model.selection { model.selection = first }
        } else if kept.count != model.selection.count { model.selection = kept }
    }

    /// Typing: the list follows after a pause. Clearing the field applies at once.
    func scheduleQuery(_ q: String) {
        queryTask?.cancel()
        guard q != model.filterText else { return }
        if q.trimmingCharacters(in: .whitespaces).isEmpty { model.filterText = q; return }
        queryTask = Task { @MainActor in
            try? await Task.sleep(for: Self.searchDelay)
            guard !Task.isCancelled, query == q else { return }
            model.filterText = q
        }
    }

    /// Applies the field's text now (Return).
    func applyQuery() {
        queryTask?.cancel()
        if model.filterText != query { model.filterText = query }
    }

    func setQuery(_ q: String) {
        queryTask?.cancel()
        query = q
        model.filterText = q
    }

    /// Outside a search, a session that leaves the list leaves the selection without another one replacing it: the
    /// detail pane of a session no row highlights suggested it was selected (25/11 screenshot,
    /// "Live" filter and detail pane of a stopped session). List still empty while loading: nothing is removed.
    func dropHidden(_ visible: Set<String>, _ rows: [ListRow]) {
        guard !model.sessions.isEmpty, !model.selection.isEmpty else { return }
        if model.isSearching { followFilter(rows); return }
        let kept = model.selection.filter { visible.contains(String($0.split(separator: "/").first ?? "")) }
        if kept.count != model.selection.count { model.selection = kept }
    }

    func titleCell(_ r: ListRow) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            titleLine(r)
            // Search: the best message found, terms in bold, and how many others.
            if !r.isSubagent, let m = r.match {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    SearchText.bolded(m.snippet).font(Typo.secondary).cellForeground().lineLimit(1)
                    Spacer(minLength: 0)
                    Text(m.count == 1 ? "1 message" : "\(m.count) messages").font(Typo.monoSmall).cellForeground().fixedSize()
                }
            }
        }
        .frame(minHeight: rowHeight - 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(rowLabel(r))
    }

    func titleLine(_ r: ListRow) -> some View {
        HStack(spacing: 6) {
            if r.isSubagent {
                Chip(text: r.subagent?.type ?? "agent")
                // Description given at launch when known, otherwise the agent identifier.
                if let d = r.subagent?.description {
                    Text(d).font(Typo.body).cellForeground(primary: true).lineLimit(1)
                } else {
                    Text(r.subagent?.id ?? "").font(Typo.monoSmall).cellForeground().lineLimit(1)
                }
            } else {
                if let p = OwnerPrefix.split(r.title) {
                    // The owner prefix stays in the name, dimmed: names read by their subject.
                    HStack(spacing: 0) {
                        Text(p.prefix).font(Typo.body).cellForeground(faint: true).fixedSize()
                        Text(p.rest).font(Typo.body).cellForeground(primary: true)
                    }
                    .lineLimit(1)
                } else {
                    Text(r.title).font(Typo.body).cellForeground(primary: true).lineLimit(1)
                }
                if let n = r.children?.count, n > 0 {
                    Text("(\(n))").font(Typo.mono).cellForeground(faint: true).help(n > 1 ? "\(n) subagents" : "1 subagent")
                }
                // Next to the title rather than under "Last activity", where two times side by side would be confused.
                if let at = r.session.wakeAt { ScheduledWakeLabel(at: at) }
                if r.session.pinned { Image(systemName: "pin.fill").font(.system(size: 9)).cellForeground().accessibilityLabel("pinned") }
                // Claude Code hooks: finished turn not yet seen.
                if r.session.isUnread {
                    Circle().fill(Color.accentColor).frame(width: 7, height: 7)
                        .help("Turn finished, tab not seen yet").accessibilityLabel("unread")
                }
                if r.session.state.isLive, let c = model.sharedCheckout(r.session.id) {
                    SharedCheckoutBadge(checkout: c, session: r.session.id)
                }
            }
        }
    }

    /// VoiceOver reading of a row: title, state, project, last activity, RAM.
    func rowLabel(_ r: ListRow) -> String {
        if let a = r.subagent {
            return L(format: "Subagent %@%@, %lld messages, model %@", a.type ?? "", a.description.map { ", \($0)" } ?? "", a.messageCount, a.model ?? L("unknown"))
        }
        let s = r.session
        var parts = [s.title, SessionStateIcon.label(s)]
        if let p = s.project { parts.append(L(format: "project %@", (p as NSString).lastPathComponent)) }
        parts.append(L(format: "last activity %@", Format.ago(s.lastMessageAt)))
        if let ram = s.rssBytes, ram > 0 { parts.append(L(format: "memory %@", Format.bytes(ram))) }
        if let at = s.wakeAt { parts.append(L(format: "wakes at %@", ScheduledWake.time(at))) }
        if s.pinned { parts.append(L("pinned")) }
        if s.isUnread { parts.append(L("unread")) }
        if let c = model.sharedCheckout(s.id) { parts.append(L(format: "same checkout as %@", c.otherNames(than: s.id, in: model))) }
        if let n = r.children?.count, n > 0 { parts.append(n > 1 ? L(format: "%lld subagents", n) : L("1 subagent")) }
        if let m = r.match {
            parts.append(m.count == 1 ? L("1 message found") : L(format: "%lld messages found", m.count))
            parts.append(SearchText.plain(m.snippet))
        }
        return parts.joined(separator: ", ")
    }

    /// ↑↓ from the filter field: moves the selection without leaving the field (P1).
    func moveSelection(_ delta: Int) {
        let ids = sortedRows.map(\.id)
        guard !ids.isEmpty else { return }
        let current = model.selection.first.flatMap { ids.firstIndex(of: $0) }
        let next = current.map { min(max($0 + delta, 0), ids.count - 1) } ?? (delta > 0 ? 0 : ids.count - 1)
        model.selection = [ids[next]]
    }
}

/// Sessions blocked on you (permission, question), above the filter: the action that unblocks a session comes
/// before the list. One row per session, longest wait first; a click shows its detail pane, the button
/// brings up its tab.
struct WaitingStrip: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let sessions: [SessionSummary]
    static let shown = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill").foregroundStyle(theme.warn).accessibilityHidden(true)
                Text(sessions.count == 1 ? "1 session is waiting for your reply" : "\(sessions.count) sessions are waiting for your reply")
                    .font(Typo.body.weight(.semibold)).foregroundStyle(theme.text)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Text("⇧⌘J: next one").font(Typo.secondary).foregroundStyle(theme.muted)
                    .help("Session › Next waiting session")
            }
            ForEach(sessions.prefix(Self.shown)) { s in
                let ask = model.permissionAsks[s.id]
                HStack(spacing: 10) {
                    Button { model.selection = [s.id]; model.detailTab = .card } label: {
                        HStack(spacing: 8) {
                            Text(s.title).font(Typo.body).foregroundStyle(theme.text).lineLimit(1)
                            Text(Waiting.label(s.waitingFor ?? "", since: s.statusSince)).font(Typo.secondary)
                                .foregroundStyle(theme.warn).lineLimit(1).layoutPriority(-1)
                            if let c = model.promptCaches[s.id] { CacheTimer(cache: c, size: 12) }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Show its overview")
                    if let ask { PermissionButtons(ask: ask) }
                    if Waiting.isBusReply(s.waitingFor ?? "") {
                        Button { model.dismissReply(s) } label: { ActionLabel(title: "No reply needed", symbol: "checkmark", compact: false) }
                            .themedButton(primary: false)
                            .help("The message needs no answer: remove this session from the list")
                            .disabled(!model.daemonConnected)
                    }
                    Button { model.open(s) } label: { ActionLabel(title: "Go to tab", symbol: "arrow.up.forward.app", compact: ask != nil) }
                        .themedButton(primary: ask == nil && s.id == sessions.first?.id)
                        .disabled(!model.daemonConnected)
                }
                .accessibilityElement(children: .contain)
                if let ask { PermissionAskLine(ask: ask).padding(.leading, 2).padding(.bottom, 2) }
            }
            if sessions.count > Self.shown {
                Text("and \(sessions.count - Self.shown) more, marked with a hand in the list")
                    .font(Typo.secondary).foregroundStyle(theme.muted)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.warn.opacity(theme.isDark ? 0.10 : 0.08))
        .overlay(alignment: .leading) { Rectangle().fill(theme.warn).frame(width: 3) }
        .accessibilityElement(children: .contain)
    }
}

/// Context menu for one or more rows: the detail pane actions (§4.2), plus Copy ID and Finder.
struct SessionMenu: View {
    @EnvironmentObject var model: AppModel
    let ids: Set<String>

    var list: [SessionSummary] {
        let set = Set(ids.map { String($0.split(separator: "/").first ?? "") })
        return model.sessions.filter { set.contains($0.id) }
    }

    var body: some View {
        let l = list
        if l.count == 1, let s = l.first {
            if s.state.isLive { Button("Go to tab") { model.open(s) } }
            if Waiting.isBusReply(s.waitingFor ?? "") { Button("No reply needed") { model.dismissReply(s) } }
            if s.state == .asleep { Button("Wake") { model.wake([s]) } }
            if s.wakeAt != nil { Button("Cancel wake-up") { model.cancelScheduledWake(s.id) } }
            if s.state == .stopped { Button("Resume in a new tab") { model.open(s) } }
            if s.canSleep { Button("Sleep") { model.sleep([s]) } }
            Button(s.pinned ? "Unpin" : "Pin") { model.setPinned([s], !s.pinned) }
            if s.state.isResumable { Button("Copy resume command") { model.copyResumeCommand(s) } }
            if model.currentSetup.resumes, !OpenCode.isSessionID(s.id) { OwnSetupToggle(session: s) }
            Button("Ask this session…") { model.askSession(s) }.disabled(s.state == .readOnly)
            autoReplyMenu(s)
            if model.teamEnabled {
                let discreet = model.teamDiscreet.contains(s.id)
                Button { model.setDiscreet(s, !discreet) } label: {
                    if discreet { Label("Hidden from the team", systemImage: "checkmark") } else { Text("Hidden from the team") }
                }
                .disabled(s.state == .readOnly)
            }
            Divider()
            moveMenu(l)
            Button("Copy ID") {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s.id, forType: .string)
            }
            if s.state != .readOnly { Button("Show transcript in Finder") { model.revealTranscript(s) } }
            Divider()
            archiveMenu(l)
            Button("Delete…", role: .destructive) { model.confirmDelete = [s.id] }.disabled(s.state.isLive)
        } else if !l.isEmpty {
            Button("Sleep (\(l.filter(\.canSleep).count))") { model.sleep(l.filter(\.canSleep)) }
            Button("Wake (\(l.filter { $0.state == .asleep }.count))") { model.wake(l) }
            Button("Pin") { model.setPinned(l, true) }
            Button("Unpin") { model.setPinned(l, false) }
            Divider()
            Button("Open a room…") { model.proposeRoom(l) }
                .disabled(l.filter { $0.state.isLive || $0.state.isResumable }.count < 2)
            Divider()
            moveMenu(l)
            Divider()
            archiveMenu(l)
            // An open session is not deleted: the count says how many will be.
            let closed = l.filter { !$0.state.isLive }
            Button("Delete (\(closed.count))…", role: .destructive) { model.confirmDelete = closed.map(\.id) }.disabled(closed.isEmpty)
        }
    }

    @ViewBuilder func archiveMenu(_ l: [SessionSummary]) -> some View {
        let inLists = l.filter { !$0.isArchived }, archived = l.filter(\.isArchived)
        if l.count == 1, let s = l.first {
            if s.isArchived { Button("Unarchive") { model.setArchived([s], false) } } else if !s.state.isLive || s.canSleep {
                Button(s.state.isLive ? "Sleep and archive" : "Archive") { model.setArchived([s], true) }
            }
        } else {
            if !inLists.isEmpty { Button("Archive (\(inLists.count))") { model.setArchived(inLists, true) } }
            if !archived.isEmpty { Button("Unarchive (\(archived.count))") { model.setArchived(archived, false) } }
        }
    }

    /// Automatic replies to bus messages received on this session's threads.
    @ViewBuilder func autoReplyMenu(_ s: SessionSummary) -> some View {
        let current = model.busAutoModes[s.id] ?? .off
        Menu("Bus replies") {
            ForEach(BusAutoReply.Mode.allCases, id: \.self) { m in
                Button { model.setAutoReply(s, m) } label: {
                    if m == current { Label(Self.autoReplyLabel(m), systemImage: "checkmark") } else { Text(Self.autoReplyLabel(m)) }
                }
            }
        }
        .disabled(s.state == .readOnly)
    }

    static func autoReplyLabel(_ m: BusAutoReply.Mode) -> String {
        switch m {
        case .off: return L("Auto replies off")
        case .draft: return L("As drafts, to review")
        case .direct: return L("Direct (guard session)…")
        }
    }

    @ViewBuilder func moveMenu(_ l: [SessionSummary]) -> some View {
        if model.multiProfile {
            Menu("Move to…") {
                ForEach(model.enabledProfiles, id: \.id) { p in
                    Button(p.displayLabel) { model.move(l, to: p) }
                }
            }
            .disabled(l.contains { model.sessionBusy[$0.id] != nil })
        }
    }
}

/// Per-profile scope of the session list: all, or a single one. A single choice rather than a toggle per profile:
/// you click the profile you want to see, and the state reads at a glance. Beyond three profiles, a menu.
struct ProfileScopePicker: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let labels = model.enabledProfiles.map(\.displayLabel)
        let compact = labels.count <= 3
        let picker = Picker("Profile", selection: Binding(get: { model.scopedProfile }, set: { model.profileScope = $0 })) {
            Text(compact ? "All" : "All profiles").tag(String?.none)
            ForEach(labels, id: \.self) { Text(verbatim: $0).tag(String?.some($0)) }
        }
        .labelsHidden()
        .fixedSize()
        .help("Profile whose sessions are shown, search included")
        if compact { picker.pickerStyle(.segmented) } else { picker.pickerStyle(.menu) }
    }
}

/// Right of the search field: reopens the collapsed detail pane, and the session info when the detail pane, which
/// would otherwise hold their button, is collapsed too.
struct ReopenPaneButtons: ViewModifier {
    @EnvironmentObject var model: AppModel

    func body(content: Content) -> some View {
        HStack(spacing: 8) {
            content
            if !model.showDetail { PaneButton.detail(model) }
            if !model.showDetail && !model.showInspector { PaneButton.inspector(model) }
        }
    }
}
