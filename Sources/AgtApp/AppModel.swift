import AgtCore
import AgtLLM
import AppKit
import Foundation
import GRDB
import SwiftUI

/// Sidebar order, which also gives the ⌘1 to ⌘7 shortcuts (`AppCommands`): ⌘1 to ⌘4 follow the
/// spec (Sessions, Search, Bus threads, Quotas), the views added later come after.
enum Pane: String, Hashable, CaseIterable {
    case sessions, threads = "fils", quotas, performance, rooms = "salles", tools = "outils"
    var label: String {
        switch self {
        case .sessions: L("Sessions"); case .threads: L("Bus threads"); case .rooms: L("Rooms")
        case .quotas: L("Quotas"); case .performance: L("Performance"); case .tools: L("Tools")
        }
    }
    var symbol: String {
        switch self {
        case .sessions: "rectangle.stack"; case .threads: "bubble.left.and.bubble.right"
        case .rooms: "person.3"
        case .quotas: "gauge.with.dots.needle.33percent"
        case .performance: "cpu"
        case .tools: "wrench.and.screwdriver"
        }
    }
    /// Rank in the sidebar, starting at 1: the digit of the ⌘ shortcut.
    var number: Int { (Pane.allCases.firstIndex(of: self) ?? 0) + 1 }
    var shortcutKey: KeyEquivalent { KeyEquivalent(Character("\(number)")) }
    /// "Quotas (⌘4)": the sidebar tooltip makes the shortcut known.
    var shortcutHelp: String { L(format: "%@ (⌘%lld)", label, number) }
}

/// Matches: session messages found by the current search (only during a search).
enum DetailTab: String, Hashable { case card = "fiche", transcript, matches = "correspondances" }

/// List row: a session, or one of its subagents (collapsed under the parent).
struct ListRow: Identifiable, Hashable {
    let id: String
    let session: SessionSummary
    let subagent: SubagentInfo?
    var children: [ListRow]?
    /// Current search: session messages found by their content.
    var match: SessionMatch? = nil
    /// Current search: found by its name, its project or its identifier (these rows go first).
    var byName = true

    var isSubagent: Bool { subagent != nil }
    var title: String { subagent.map { $0.description ?? $0.type ?? L("Subagent") } ?? session.title }
    var lastActivity: Int64 { subagent?.lastAt ?? session.lastMessageAt ?? session.startedAt ?? 0 }
    /// When the session was closed, 0 while it runs or when nobody knows.
    var closed: Int64 { subagent == nil ? (session.endedAt ?? 0) : 0 }
    var messages: Int { subagent?.messageCount ?? session.messageCount }
    var ram: Int64 { subagent == nil ? (session.rssBytes ?? 0) : 0 }
    var model: String { subagent?.model ?? session.model ?? "" }
    var project: String { subagent == nil ? session.projectName : "" }
}

/// An action on a session sent to the daemon and not answered yet: shown on its row and in its detail, and the
/// same action is not sent twice.
enum SessionBusy: Equatable {
    case sleeping, waking, moving(String), resuming(String), archiving, deleting

    var label: String {
        switch self {
        case .sleeping: L("Putting to sleep…")
        case .waking: L("Waking up…")
        case .moving(let to): L(format: "Moving to %@…", to)
        case .resuming(let to): L(format: "Resuming in %@…", to)
        case .archiving: L("Archiving…")
        case .deleting: L("Deleting…")
        }
    }
}

/// Non-blocking confirmation banner, with undo (P3).
struct UndoBanner: Equatable {
    enum Action { case wake, unarchive, archive }
    var text: String
    var sessions: [String]
    /// What "Cancel" does to `sessions`.
    var action = Action.wake
}

/// App state: direct reads from the database (read-only), actions through the daemon socket.
@MainActor
final class AppModel: ObservableObject {
    @Published var daemonConnected = false
    @Published var lastDataAt: Date?
    @Published var status: DaemonStatus?
    @Published var registration = ""
    @Published var sessions: [SessionSummary] = []
    /// Permission requests answerable from the app, by session (`AppModel+Permission`).
    @Published var permissionAsks: [String: PermissionAsk] = [:]
    /// Checkouts that several live sessions are editing (`checkouts.shared`).
    @Published var sharedCheckouts: [SharedCheckout] = []
    /// Prompt cache of each live session, read with the list.
    @Published var promptCaches: [String: PromptCache] = [:]
    /// What the menu bar counts down. A separate object: it changes every second for a couple of minutes, and
    /// only the menu bar label observes it, so the window is not redrawn each time.
    let cacheCountdown = CacheCountdownStore()
    private var cacheTimer: Timer?
    @Published var subagents: [String: [SubagentInfo]] = [:]
    @Published var profiles: [ProfileRow] = []
    @Published var pane: Pane = .sessions
    // Bus (milestone 5)
    @Published var busInfos: [BusInfo] = []
    /// Bus auto-replies, session → mode (`BusAutoReply`).
    @Published var busAutoModes: [String: BusAutoReply.Mode] = [:]
    /// Session for which the "direct" mode is being confirmed (replies sent without review).
    @Published var confirmDirectReply: SessionSummary?
    @Published var busTeamHome = "~/.agent-bus"
    @Published var busSelected: String?
    @Published var busThreadSelection: String?
    /// Threads where a message waits for this Mac's reply, every bus the index knows, least recently active first
    /// (`reloadBusAwaiting`, `BusStore.awaitingSQL`).
    @Published var busAwaitingAll: [BusAwaitingThread] = []
    /// Threads waiting for a reply on the buses being read: the menu bar bubble, the sidebar badge. Reading a thread does
    /// not take it out: a session picking the message up does, a reply, or "Close without replying" on that thread.
    var busAwaiting: [BusAwaitingThread] {
        let read = Set(busInfos.filter(\.enabled).map(\.bus))
        return busAwaitingAll.filter { busInfos.isEmpty || read.contains($0.bus) }
    }

    /// Opens the thread waiting for a reply that has been quiet the longest, then the next one on each call, in a loop.
    func openNextAwaitingThread() {
        let w = busAwaiting
        guard !w.isEmpty else { pane = .threads; return }
        let current = busThreadSelection.flatMap { sel in w.firstIndex { $0.id == sel } }
        let next = current.map { w[($0 + 1) % w.count] } ?? w[0]
        pane = .threads
        busSelected = next.bus
        busThreadSelection = next.id
    }
    // Team, "observe" step (TeamViews)
    @Published var teamEnabled = false
    @Published var teamDiscreet = Set<String>()
    // Quotas (milestone 6)
    @Published var quotaCards: [QuotaCardData] = []
    /// Account, model and effort in use at the moment, and the sessions that keep their own.
    @Published var currentSetup = CurrentSetup()
    @Published var ownSetupSessions = Set<String>()
    /// Quotas colleagues share with this Mac's peer-to-peer teams (`peer.quotas`).
    @Published var teamQuotas: [TeamQuotaTeam] = []
    @Published var selection = Set<String>()
    @Published var detailTab: DetailTab = .card
    @Published var showInspector = true
    /// Sheet to the right of the list, collapsible to give the list the full width; kept across launches.
    @Published var showDetail = UserDefaults.standard.object(forKey: "sessions.showDetail") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showDetail, forKey: "sessions.showDetail") }
    }
    @Published var scope: SessionFilter.Scope = .live
    @Published var pinnedOnly = false
    @Published var filterText = ""
    /// Profile whose sessions alone the list shows (search included); nil: all. Read through `scopedProfile`.
    @Published var profileScope: String?
    @Published var errorMessage: String?
    @Published var undo: UndoBanner?
    /// Sessions with an action in progress (session id → action).
    @Published var sessionBusy: [String: SessionBusy] = [:]

    /// Marks the sessions busy for the time of `work`; those already busy are left out.
    func whileBusy(_ ids: [String], _ what: SessionBusy, _ work: @escaping @MainActor ([String]) async -> Void) {
        let free = ids.filter { sessionBusy[$0] == nil }
        guard !free.isEmpty else { return }
        for id in free { sessionBusy[id] = what }
        Task {
            await work(free)
            for id in free { sessionBusy[id] = nil }
        }
    }
    @Published var restorePlan: JSONValue?
    @Published var restoreChecked = Set<String>()
    @Published var focusFilterToken = 0
    // Search in the session list (SessionSearch.swift): the text is `filterText`.
    @Published var searchKind: SearchKind = .everywhere
    @Published var searchPeriod: SearchPeriod = .all
    @Published var searchProject = ""
    @Published var searchIncludeArchived = true
    @Published var searchLayout: SearchLayout = .sessions
    @Published var contentMatches: SessionMatches?
    /// Excerpts view: the messages found, grouped by session (200 at most, like `agco search`).
    @Published var excerpts: SearchResult?
    @Published var searchError: String?
    @Published var searchPending = false
    /// Model presentation: the last question asked to the model and its answer.
    @Published var modelResult: NLSearchResult?
    @Published var modelRunning = false
    /// Model search in progress, to stop it (`search.cancel`) and ignore its answer once stopped.
    var modelSearchID: String?
    /// Question asked to the model (in progress or displayed): any other text in the field is a new search.
    var modelQuestion: String?
    var searchTask: Task<Void, Never>?
    /// Message to reach in the transcript (P2).
    @Published var transcriptTarget: (session: String, uuid: String)?
    @Published var confirmDelete: [String]?
    // Milestone 4: LLM engine, analyses, duplicates.
    @Published var llmStatus: JSONValue?
    /// On-demand tasks started from the app and not yet back (key: type + sessions).
    @Published var busyTasks = Set<String>()
    @Published var showDuplicates = false
    /// First-launch setup assistant (`OnboardingSheet`).
    @Published var showOnboarding = false
    /// Settings pane to open (value of `SettingsPane`), for code that is not a view: the main window
    /// opens it through `openSettings`, the only path that works since macOS 14 (`showSettingsWindow:` is ignored).
    @Published var settingsRequest: String?
    /// Invitation link opened from a message, waiting to be picked up by Settings › Team.
    @Published var pendingInvitationLink: String?
    /// Folders switching account through `/login` (`AccountSwitch`), and the one whose split is open.
    @Published var accountSwitches: [AccountSwitch] = []
    @Published var splitTarget: AccountSwitch?
    /// Rooms: sessions chosen to open one (sheet), room displayed.
    @Published var roomCandidates: RoomCandidates?
    @Published var askTarget: AskTarget?
    /// Session to send to a colleague, and received transfer to resume or save.
    @Published var sendTarget: SendTarget?
    @Published var receiveTarget: SendRef?
    @Published var roomSelection: String?
    /// Sessions to look for duplicates in; empty: recent sessions.
    @Published var duplicatesScope: [String] = []
    @Published var mergeStep: String?
    @Published var shownAnalysis: AnalysisInfo?
    @Published var exportTarget: ExportTarget?
    /// Profile whose sessions are being moved to another account, or set to another effort (`ProfileSwitchSheet`).
    @Published var switchRequest: ProfileSwitchSheet.Request?
    /// Shows the restart of open sessions (`RestartSessionsSheet`).
    @Published var showRestart = false
    /// Open sessions running an older Claude Code than the installed one (`sessions.restart_plan`).
    @Published var outdatedSessions = 0
    private var outdatedCheckedAt: Date?

    /// Asks the daemon at most every 5 minutes: it runs `claude --version` (cached 10 min) and reads the live registry.
    func refreshOutdatedSessions(force: Bool = false) {
        if !force, let t = outdatedCheckedAt, Date().timeIntervalSince(t) < 300 { return }
        outdatedCheckedAt = Date()
        Task {
            guard let r = await act("sessions.restart_plan", [:]) else { return }
            let n = Int(r["outdated"]?.intValue ?? 0)
            if n != outdatedSessions { outdatedSessions = n }
        }
    }

    let paths = AgtPaths()
    let client: AgtEventClient
    var db: DatabaseQueue?
    private var reloadTask: Task<Void, Never>?
    private var pendingReload = false

    init() {
        try? FileManager.default.createDirectory(at: paths.logsDir, withIntermediateDirectories: true)
        AgtLog.shared.open(paths.logsDir.appendingPathComponent("app.log"))
        client = AgtEventClient(paths: paths)
        // A snapshot instance does not touch launchd: launched from build/, it would attach the daemon to itself.
        let (mode, msg) = SceneSnapshots.active ? (DaemonManager.Mode.none, "capture") : DaemonManager.ensureRegistered()
        showRegistration(mode, msg)
        Self.refreshShellFunction()
        client.onConnectionChange = { [weak self] ok in
            Task { @MainActor in
                guard let self else { return }
                self.daemonConnected = ok
                if ok { self.daemonRecovery?.cancel(); self.daemonRecovery = nil }
                if ok { self.refreshStatus(); self.reload(); self.checkRestore(); self.refreshLLMStatus(); self.refreshBus(); self.refreshQuotas(); self.refreshUpdater(); self.refreshPermissionAsks(); self.refreshSharedCheckouts() }
                else { self.startDaemonIfStillDown() }
            }
        }
        startDaemonIfStillDown()
        client.onEvent = { [weak self] e in
            Task { @MainActor in self?.handle(e) }
        }
        client.start()
        reload()
    }

    /// A daemon still unreachable 15 s later is started again if it is stopped: launchd leaves down a daemon that
    /// exited cleanly (a plain `kill`), and the colleague's natural remedy, relaunching the app, must work. The app keeps
    /// trying until the daemon answers, and registers it again when its LaunchAgent is gone (`DaemonRecovery`).
    private func startDaemonIfStillDown() {
        guard !SceneSnapshots.active, daemonRecovery == nil else { return }
        daemonRecovery = Task { @MainActor [weak self] in
            var attempt = 1
            while true {
                try? await Task.sleep(for: .seconds(DaemonRecovery.delay(beforeAttempt: attempt)))
                guard let self, !Task.isCancelled, !self.daemonConnected else { return }
                let step = DaemonRecovery.step(attempt: attempt, launchAgentExists: DaemonManager.launchAgentExists)
                AgtLog.shared.info("daemon unreachable, attempt \(attempt): \(step)")
                let registered: (DaemonManager.Mode, String?)? = await Task.detached {
                    let r = step == .register ? DaemonManager.ensureRegistered() : nil
                    DaemonManager.startIfStopped()
                    return r
                }.value
                if let (mode, msg) = registered { self.showRegistration(mode, msg) }
                attempt += 1
            }
        }
    }

    private var daemonRecovery: Task<Void, Never>?

    private func showRegistration(_ mode: DaemonManager.Mode, _ msg: String?) {
        registration = mode.label + (msg.map { " — \($0)" } ?? "")
    }

    // MARK: Reads

    func openDB() -> DatabaseQueue? {
        if let db { return db }
        guard FileManager.default.fileExists(atPath: paths.database.path) else { return nil }
        db = try? AgtDatabase.openReader(paths: paths)
        return db
    }

    /// Rereads the list; coalesces close requests (events arrive in batches of 250 ms).
    func reload() {
        refreshOutdatedSessions()
        if reloadTask != nil { pendingReload = true; return }
        guard let db = openDB() else { return }
        reloadTask = Task.detached(priority: .userInitiated) { [weak self] in
            let r = try? await db.read { db -> ([SessionSummary], [String: [SubagentInfo]], [ProfileRow], [AccountSwitch], [String: PromptCache]) in
                var f = SessionFilter(); f.scope = .all
                let sessions = try Queries.sessions(db, filter: f)
                // `profile_accounts` is missing until the daemon has migrated the database (schema 9).
                return (sessions, try Queries.subagentsBySession(db), try Queries.profiles(db),
                        (try? AccountSwitch.detect(db)) ?? [],
                        (try? CacheDismissals.loadVisible(db, sessionIDs: sessions.filter { $0.state.isLive }.map(\.id))) ?? [:])
            }
            await MainActor.run {
                guard let self else { return }
                if let r {
                    self.sessions = r.0; self.subagents = r.1; self.profiles = r.2; self.accountSwitches = r.3; self.lastDataAt = Date()
                    if r.4 != self.promptCaches { self.promptCaches = r.4 }
                    self.updateCacheCountdown()
                }
                self.reloadTask = nil
                if self.pendingReload { self.pendingReload = false; self.reload() }
            }
        }
    }

    func handle(_ e: AgtEvent) {
        switch e.event {
        case "db.changed":
            reload()
            if e.tables?.contains("permission_asks") == true { refreshPermissionAsks() }
            if e.tables?.contains("profiles") == true || e.tables?.contains("sessions") == true { refreshStatus() }
            if e.tables?.contains("settings") == true || e.tables?.contains("profiles") == true { refreshLLMStatus(); refreshSetup() }
            if e.tables?.contains("bus_threads") == true || e.tables?.contains("settings") == true { refreshBus() }
            if e.tables?.contains("quota_readings") == true || e.tables?.contains("profiles") == true { refreshQuotas() }
            if e.tables?.contains("shared_checkouts") == true { refreshSharedCheckouts() }
            if e.tables?.contains("team_quotas") == true || e.tables?.contains("settings") == true { refreshTeamQuotas() }
            if e.tables?.contains("sessions") == true || e.tables?.contains("live_processes") == true { refreshIdleCandidates(throttled: true) }
        case "notify":
            Notifier.shared.post(e.data)
        case "toolbelt.handoff":
            // Action from the iTerm2 toolbelt panel that the daemon may not run itself: the app holds the permission.
            for s in e.data?["scripts"]?.stringArray ?? [] { LocalScript.run(s) }
            Self.bringTerminalForward(e.data?["terminal_bundle"]?.stringValue)
        case "task.progress":
            if e.data?["kind"]?.stringValue == "merge" { mergeStep = e.data?["step"]?.stringValue }
            else { reload() }
        default: break
        }
    }

    func refreshStatus() {
        Task {
            if let v = try? await client.call("daemon.status"), let st = try? v.decode(DaemonStatus.self) {
                self.status = st
                refreshDaemonIfOutdated(st)
            }
        }
    }

    /// The update feed comes from the team space server (`AppUpdater`).
    func refreshUpdater() {
        Task {
            guard let raw = try? await client.call("space.status") else { return }
            let spaces = (try? raw["spaces"]?.decode([SpaceStatus].self)) ?? []
            AppUpdater.shared.use(servers: spaces.map(\.server))
        }
    }

    private var daemonRefreshed = false

    /// After an update (Sparkle, or the app replaced by hand), the daemon still runs on the bundle's old binary:
    /// the app re-registers it, like `build-app.sh` after an install. Once per launch, and only if the daemon
    /// comes from this same bundle and has an older build. A copy launched from elsewhere (`build/`) does not take
    /// the daemon over; a daemon older than automatic updates reports neither its bundle nor its build.
    private func refreshDaemonIfOutdated(_ st: DaemonStatus) {
        guard !daemonRefreshed, !SceneSnapshots.active, DaemonManager.bundledDaemon != nil, !DaemonManager.bundleIsStale,
              let appBuild = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap({ Int($0) })
        else { return }
        if let bundle = st.daemon_bundle,
           URL(fileURLWithPath: bundle).normalizedPath != Bundle.main.bundleURL.normalizedPath { return }
        let daemonBuild = st.daemon_build.flatMap { Int($0) } ?? 0
        guard daemonBuild < appBuild else { return }
        daemonRefreshed = true
        AgtLog.shared.info("démon en build \(st.daemon_build ?? "inconnu"), app en build \(appBuild) : réenregistrement")
        Task.detached { _ = DaemonManager.reregister() }
    }

    /// The shell's claude function, installed by an earlier version, is rewritten in place at launch: an update
    /// reaches the terminals of those who installed it, from their next shell. Only from a real bundle, never in a
    /// snapshot or a trial instance; the block keeps the agco it calls while that one is still there
    /// (`ShellHook.refresh`).
    private static func refreshShellFunction() {
        guard !SceneSnapshots.active, ProcessInfo.processInfo.environment["AGT_SUPPORT_DIR"] == nil, !DaemonManager.bundleIsStale,
              FileManager.default.isExecutableFile(atPath: AgcoLink.helper) else { return }
        let rc = ShellHook.rcFile(home: NSHomeDirectory())
        do {
            if try ShellHook.refresh(rc: rc, agco: AgcoLink.helper) { AgtLog.shared.info("claude function updated in \(rc)") }
        } catch {
            AgtLog.shared.info("claude function not updated in \(rc): \(error)")
        }
    }

    var enabledProfiles: [ProfileRow] { profiles.filter(\.enabled) }
    var multiProfile: Bool { enabledProfiles.count > 1 }

    /// List rows according to the state filter, the pin, the profiles and the text.
    var rows: [ListRow] {
        // Typed text: search across all sessions, whatever the state or the pin (P1: Return wakes up
        // a sleeping one, opens the sheet of an archived one).
        if isSearching { return searchRows }
        return sessions.filter { s in
            if !scope.contains(s) { return false }
            if pinnedOnly && !s.pinned { return false }
            return profileVisible(s)
        }.map { listRow($0) }
    }

    /// Scope in effect: the chosen one, as long as its profile is still active and there are several. A profile
    /// disabled while it was chosen must not leave an empty list with no way out.
    var scopedProfile: String? {
        guard multiProfile, let p = profileScope, enabledProfiles.contains(where: { $0.displayLabel == p }) else { return nil }
        return p
    }

    func profileVisible(_ s: SessionSummary) -> Bool {
        guard let p = scopedProfile else { return true }
        return s.profiles.isEmpty || s.profiles.contains(p)
    }

    func listRow(_ s: SessionSummary, match: SessionMatch? = nil, byName: Bool = true) -> ListRow {
        let subs = (subagents[s.id] ?? []).map { ListRow(id: "\(s.id)/\($0.id)", session: s, subagent: $0, children: nil, match: match, byName: byName) }
        return ListRow(id: s.id, session: s, subagent: nil, children: subs.isEmpty ? nil : subs, match: match, byName: byName)
    }

    func count(_ scope: SessionFilter.Scope) -> Int {
        sessions.count(where: scope.contains)
    }

    /// Selected sessions (a subagent row stands for its parent session).
    var selectedSessions: [SessionSummary] {
        let ids = Set(selection.map { String($0.split(separator: "/").first ?? "") })
        return sessions.filter { ids.contains($0.id) }
    }

    func session(_ id: String) -> SessionSummary? { sessions.first { $0.id == id } }

    /// The checkout this session shares with other live sessions, if any.
    func sharedCheckout(_ id: String) -> SharedCheckout? { sharedCheckouts.first { $0.member(id) != nil } }

    func refreshSharedCheckouts() {
        Task {
            guard let v = try? await client.call("checkouts.shared"), let list = try? v.decode([SharedCheckout].self) else { return }
            if list != sharedCheckouts { sharedCheckouts = list }
        }
    }

    /// Memory of live sessions, subprocesses included.
    var liveMemory: Int64 { sessions.filter { $0.state.isLive }.reduce(0) { $0 + ($1.rssBytes ?? 0) } }

    /// Live sessions blocked on the user (permission, question), longest wait first:
    /// what needs an action comes before everything else (list banner, badge, menu bar).
    var waitingSessions: [SessionSummary] {
        sessions.filter { $0.state.isLive && $0.isWaiting }
            .sorted { ($0.statusSince ?? .max) < ($1.statusSince ?? .max) }
    }

    /// Recomputes the menu bar countdown: every open session that is not working counts, not only those waiting
    /// for a reply (`PromptCacheWatch`, the rule the session list follows too). The published value changes only in
    /// the last stretch, so the bar is redrawn once a second for a few minutes and not at all otherwise.
    func updateCacheCountdown(now: Date = Date()) {
        let on = UserDefaults.standard.object(forKey: CacheCountdown.settingKey) as? Bool ?? true
        let caches = promptCaches
        let next = on ? PromptCacheWatch.current(sessions, caches: caches, at: now).map { s, c in
            CacheCountdown(sessionID: s.id, title: s.title, seconds: Int(c.remaining(at: now).rounded(.up)), urgency: CacheUrgency(c, at: now),
                           compaction: c.endsInCompaction)
        } : nil
        if next != cacheCountdown.value { cacheCountdown.value = next }
        scheduleCacheCheck(at: on ? PromptCacheWatch.nextCheck(sessions, caches: caches, at: now) : nil)
    }

    /// Hides a session's countdown until its next request, here and in the iTerm toolbelt (the daemon records it,
    /// `CacheDismissals`); another session's, if one is in its last stretch, takes its place in the menu bar.
    func dismissCacheCountdown(_ sessionID: String) {
        promptCaches[sessionID] = nil
        updateCacheCountdown()
        Task { _ = await act("caches.dismiss", ["ids": .array([.string(sessionID)])]); reload() }
    }

    /// One timer for the countdown: a tick each second while it runs, otherwise a single wake-up when the next
    /// cache enters its last stretch. A list reload in between recomputes everything and keeps the earlier timer.
    private func scheduleCacheCheck(at date: Date?) {
        guard let date else { cacheTimer?.invalidate(); cacheTimer = nil; return }
        if let t = cacheTimer, t.isValid, t.fireDate <= date { return }
        cacheTimer?.invalidate()
        let t = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in
            // Cleared first: the timer is still valid while its block runs, and would stop the next tick being set.
            MainActor.assumeIsolated { self?.cacheTimer = nil; self?.updateCacheCountdown() }
        }
        t.tolerance = 0.05
        // `.common`: keeps counting while a menu is open.
        RunLoop.main.add(t, forMode: .common)
        cacheTimer = t
    }

    /// Session › Next Waiting Session (⇧⌘J): the oldest first, then the next one on each call, in a
    /// loop. Shows its sheet in the Sessions view, on a list that contains it.
    func selectNextWaiting() {
        let w = waitingSessions
        guard !w.isEmpty else { return }
        let current = selection.first.flatMap { id in w.firstIndex { $0.id == id } }
        let next = current.map { w[($0 + 1) % w.count] } ?? w[0]
        pane = .sessions
        if scope != .live && scope != .all { scope = .live }
        selection = [next.id]
        detailTab = .card
    }

    // MARK: Actions (daemon socket)

    /// Action call. The daemon returns the AppleScript when it lacks the terminal permission: the app runs it.
    @discardableResult
    /// `onRefused` receives every failure (daemon unreachable, daemon refusal, transport error) so the caller
    /// shows it next to its action. Without it, the failure goes to the main window's alert: from
    /// Settings, it opened behind, out of sight.
    func act(_ method: String, _ params: [String: JSONValue], onRefused: ((String) -> Void)? = nil) async -> JSONValue? {
        let fail: (String) -> Void = { m in if let onRefused { onRefused(m) } else { self.errorMessage = m } }
        // Snapshot mode: the app runs in front of the real daemon, and a Return key typed elsewhere while it had
        // focus triggered "Aller à l'onglet" (seen on 2026-11-24). No action leaves a snapshot.
        guard !SceneSnapshots.active else { AgtLog.shared.info("capture : action \(method) ignorée"); return nil }
        guard daemonConnected else { fail(L("The daemon is not responding: action not possible.")); return nil }
        var p = params
        p["local_ok"] = true
        do {
            AgtLog.shared.info("action \(method)")
            let r = try await client.call(method, .object(p))
            var scripts: [String] = []
            if let s = r["applescript"]?.stringValue { scripts.append(s) }
            scripts += r["applescripts"]?.stringArray ?? []
            scripts += r["handoffs"]?.stringArray ?? []
            for s in scripts { LocalScript.run(s) }
            switch r["action"]?.stringValue {
            case "reopen_scheduled":
                // No tab shows the session and it is working: the daemon reopens it at the end of its turn and
                // says so in a notification. Nothing to bring forward yet.
                undo = UndoBanner(text: L("Tab not found: the session will be stopped at the end of its turn and resumed in a new tab."), sessions: [])
            case "reopened":
                undo = UndoBanner(text: L("Tab not found: the session was stopped and resumed in a new tab."), sessions: [])
                Self.bringTerminalForward(r["terminal_bundle"]?.stringValue)
            case "ready_in_tab":
                undo = UndoBanner(text: L("The session was closed: press Return in its tab to reopen it, it then takes these items."), sessions: [])
                Self.bringTerminalForward(r["terminal_bundle"]?.stringValue)
            default:
                // Open items: only a session that had to be reopened comes forward, a running one works where it is.
                if ["sessions.open", "sessions.wake", "send.resume", "bus.go", "bus.start"].contains(method) || (method == "open_items.work" && r["action"] != nil),
                   r["ok"]?.boolValue != false {
                    Self.bringTerminalForward(r["terminal_bundle"]?.stringValue)
                }
                if let to = r["moved_to"]?.stringValue { undo = UndoBanner(text: L(format: "Resumed in %@, the account you use right now", to), sessions: []) }
            }
            return r
        } catch AgtClient.Failure.remote(let e) {
            AgtLog.shared.info("refus du démon pour \(method)")
            fail(e.message)
        } catch {
            fail("\(error)")
        }
        return nil
    }

    /// macOS 14 often ignores the `activate` of an AppleScript run by a background process (the daemon):
    /// the app, in the foreground, yields activation to the terminal (iTerm or Terminal).
    static func bringTerminalForward(_ bundleID: String?) {
        guard let term = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID ?? TerminalApps.iterm).first,
              let url = term.bundleURL else { return }
        NSApp.yieldActivation(to: term)
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, err in
            if let err { AgtLog.shared.error("activation du terminal : \(err.localizedDescription)") }
        }
    }

    /// Primary action of a row (P1): go to the tab, wake up, or open the sheet of an archived one.
    func primaryAction(_ ids: Set<String>) {
        guard let first = ids.first.map({ String($0.split(separator: "/").first ?? "") }), let s = session(first) else { return }
        switch s.state {
        case .live, .inactive: open(s)
        case .asleep: wake([s])
        case .stopped: open(s)
        case .readOnly: selection = [s.id]; detailTab = .card
        }
    }

    func open(_ s: SessionSummary) {
        Task { await act("sessions.open", ["id": .string(s.id), "ask": true], onRefused: { self.openFailure = OpenFailure(session: s, message: $0) }) }
    }

    /// P1, error case: the tab is unreachable. The sheet then offers to resume or the command. From a bus thread
    /// (`thread`), also a new session for the thread; `session` is nil when no session follows it.
    struct OpenFailure: Identifiable {
        let id = UUID()
        let session: SessionSummary?
        let message: String
        var thread: BusThreadRef? = nil
    }
    struct BusThreadRef: Equatable { var bus: String; var thread: String }
    struct BusAwaitingThread: Hashable, Identifiable {
        var bus: String
        var thread: String
        /// Date of the thread's last message.
        var updatedAt: Int64
        var id: String { "\(bus)|\(thread)" }
    }
    @Published var openFailure: OpenFailure?

    func wake(_ list: [SessionSummary]) {
        whileBusy(list.filter { $0.state == .asleep }.map(\.id), .waking) { ids in
            for id in ids { await self.act("sessions.wake", ["id": .string(id), "ask": true]) }
        }
    }

    func sleep(_ list: [SessionSummary]) {
        let live = list.filter { $0.state.isLive }
        let pinned = live.filter(\.pinned)
        let targets = live.filter { !$0.pinned }
        guard !targets.isEmpty else {
            errorMessage = pinned.isEmpty ? L("No live session in the selection.") : L("Pinned sessions: never put to sleep.")
            return
        }
        whileBusy(targets.map(\.id), .sleeping) { ids in
            guard let r = await self.act("sessions.sleep", ["ids": .array(ids.map { .string($0) })]) else { return }
            let slept = r["slept"]?.stringArray ?? []
            let freed = r["freed_bytes"]?.intValue ?? 0
            // One sentence per count: French agreement does not translate into a suffix.
            var text = slept.count == 1 ? L(format: "1 session put to sleep, %@ freed", Format.bytes(freed))
                : L(format: "%lld sessions put to sleep, %@ freed", slept.count, Format.bytes(freed))
            let wakes = slept.compactMap { r["wake_at"]?[$0]?.intValue }.sorted()
            if let at = wakes.first {
                text += " · " + (wakes.count == 1 ? L(format: "reopens at %@ for its scheduled wake-up", ScheduledWake.time(at))
                    : L(format: "%lld reopen for a scheduled wake-up, the first at %@", wakes.count, ScheduledWake.time(at)))
            }
            if !pinned.isEmpty {
                text += " · " + (pinned.count == 1 ? L("1 pinned left awake") : L(format: "%lld pinned left awake", pinned.count))
            }
            let skipped = r["skipped"]?.arrayValue ?? []
            if !skipped.isEmpty {
                let reason = skipped.first?["reason"]?.stringValue ?? ""
                text += " · " + (skipped.count == 1 ? L(format: "1 skipped (%@)", reason) : L(format: "%lld skipped (%@)", skipped.count, reason))
            }
            self.undo = UndoBanner(text: text, sessions: slept)
        }
    }

    /// "Endormir les inactives (N)": same computation as `--idle-over` (hibernation threshold, no floor of recent ones).
    @Published var idleCandidates: [String] = []
    /// Candidates still alive: a session put to sleep between two computations no longer counts, without waiting for the next.
    var liveIdleCandidates: [String] {
        let live = Set(sessions.filter { $0.state.isLive }.map(\.id))
        return idleCandidates.filter { live.contains($0) }
    }
    private var idleCandidatesAt: Date?
    /// The computation rereads the transcripts (scheduled wake-ups): a few seconds on the daemon side. On a database
    /// change, at most once a minute; when the Sessions view opens, always.
    func refreshIdleCandidates(throttled: Bool = false) {
        if throttled, let at = idleCandidatesAt, Date().timeIntervalSince(at) < 60 { return }
        idleCandidatesAt = Date()
        Task {
            guard daemonConnected, let r = try? await client.call("hibernation.preview", ["keep_recent": 0]) else { return }
            idleCandidates = (r["candidates"]?.arrayValue ?? []).filter { $0["reason"]?.stringValue == nil }
                .compactMap { $0["session_id"]?.stringValue }
        }
    }

    func sleepIdle() {
        let list = sessions.filter { liveIdleCandidates.contains($0.id) }
        sleep(list)
        idleCandidates = []
    }

    func applyUndo() {
        guard let u = undo else { return }
        undo = nil
        guard u.action == .wake else {
            Task { await act("sessions.archive", ["ids": .array(u.sessions.map { .string($0) }), "on": .bool(u.action == .archive)]) }
            return
        }
        whileBusy(u.sessions, .waking) { ids in
            for id in ids { await self.act("sessions.wake", ["id": .string(id), "ask": true]) }
        }
    }

    /// The team message that woke the session needs no answer: stop waiting for one.
    func dismissReply(_ s: SessionSummary) {
        Task { await act("hooks.dismiss_reply", ["session": .string(s.id)]) }
    }

    func setPinned(_ list: [SessionSummary], _ on: Bool) {
        Task { await act("sessions.keep", ["ids": .array(list.map { .string($0.id) }), "on": .bool(on)]) }
    }

    /// Leaves a session asleep, or closed, at the time of its scheduled wake-up.
    func cancelScheduledWake(_ id: String) {
        Task { await act("sessions.scheduled_wake.cancel", ["id": .string(id)]) }
    }

    func copyResumeCommand(_ s: SessionSummary) {
        Task {
            guard let r = await act("sessions.resume_command", ["id": .string(s.id)]), let c = r["command"]?.stringValue else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(c, forType: .string)
            undo = UndoBanner(text: L("Resume command copied"), sessions: [])
        }
    }

    /// Banner text for a `sessions.move` result: `action` is the daemon's code (`copie`, `fusion`, `rattrapage`, `identique`).
    static func moveLabel(_ action: String, _ dest: String) -> String {
        switch action {
        case "fusion": L(format: "Merged into %@", dest)
        case "rattrapage": L(format: "Caught up to %@", dest)
        case "identique": L(format: "Already up to date in %@", dest)
        default: L(format: "Copied to %@", dest)
        }
    }

    /// A running session is put to sleep, copied and resumed in the target profile in one go (`sessions.relocate`);
    /// the others are copied.
    func move(_ list: [SessionSummary], to profile: ProfileRow) {
        let running = Set(list.filter { $0.state.isLive }.map(\.id))
        whileBusy(list.map(\.id), .moving(profile.displayLabel)) { ids in
            for id in ids {
                if running.contains(id) {
                    if await self.act("sessions.relocate", ["id": .string(id), "to": .string(profile.configDir)]) != nil {
                        self.undo = UndoBanner(text: L(format: "Session moved to %@ and resumed", profile.displayLabel), sessions: [])
                    }
                } else if let r = await self.act("sessions.move", ["id": .string(id), "to": .string(profile.configDir)]) {
                    let done = Self.moveLabel(r["action"]?.stringValue ?? "copie", profile.displayLabel)
                    self.undo = UndoBanner(text: [done, r["note"]?.stringValue].compactMap { $0 }.joined(separator: ". "), sessions: [])
                }
            }
        }
    }

    /// Resumes a session in the chosen profile: the daemon brings that profile's copy up to date first, and moves a
    /// session running elsewhere (`sessions.open` with `profile`).
    func resume(_ s: SessionSummary, in profile: ProfileRow) {
        let busy: SessionBusy = s.state.isLive ? .moving(profile.displayLabel) : .resuming(profile.displayLabel)
        whileBusy([s.id], busy) { ids in
            for id in ids {
                guard let r = await self.act(s.state == .asleep ? "sessions.wake" : "sessions.open",
                                             ["id": .string(id), "ask": true, "profile": .string(profile.configDir)]) else { continue }
                let to = r["to"]?.stringValue ?? profile.displayLabel
                var text = r["action"]?.stringValue == "focus" ? L(format: "Already running in %@", to) : L(format: "Resumed in %@", to)
                if let copy = r["copy_action"]?.stringValue, copy != "identique" { text += " · " + Self.moveLabel(copy, to) }
                self.undo = UndoBanner(text: text, sessions: [])
            }
        }
    }

    /// Puts sessions aside, or back in the lists. An open one is put to sleep first; a busy one is left as it is.
    func setArchived(_ list: [SessionSummary], _ on: Bool) {
        whileBusy(list.map(\.id), .archiving) { ids in
            guard let r = await self.act("sessions.archive", ["ids": .array(ids.map { .string($0) }), "on": .bool(on)]) else { return }
            let done = r[on ? "archived" : "unarchived"]?.stringArray ?? []
            var text: String
            if on { text = done.count == 1 ? L("1 session archived") : L(format: "%lld sessions archived", done.count) }
            else { text = done.count == 1 ? L("1 session back in the lists") : L(format: "%lld sessions back in the lists", done.count) }
            let skipped = r["skipped"]?.arrayValue ?? []
            if !skipped.isEmpty {
                let reason = skipped.first?["reason"]?.stringValue ?? ""
                text += " · " + (skipped.count == 1 ? L(format: "1 skipped (%@)", reason) : L(format: "%lld skipped (%@)", skipped.count, reason))
            }
            self.undo = UndoBanner(text: text, sessions: done, action: on ? .unarchive : .archive)
        }
    }

    func delete(_ ids: [String]) {
        whileBusy(ids, .deleting) { ids in
            var deleted: [String] = [], failures: [String] = []
            // In small lots: the rows go as they are deleted, and one call never outlasts the socket's timeout.
            for i in stride(from: 0, to: ids.count, by: 10) {
                let lot = Array(ids[i ..< min(i + 10, ids.count)])
                guard let r = await self.act("sessions.delete", ["ids": .array(lot.map { .string($0) }), "confirm": true]) else { break }
                let skipped = r["skipped"]?.arrayValue ?? []
                let left = Set(skipped.compactMap { $0["session"]?.stringValue })
                failures += skipped.compactMap { $0["reason"]?.stringValue }
                deleted += lot.filter { !left.contains($0) }
                self.selection.subtract(lot.filter { !left.contains($0) })
            }
            guard !deleted.isEmpty || !failures.isEmpty else { return }
            var text = deleted.count == 1 ? L("1 session deleted") : L(format: "%lld sessions deleted", deleted.count)
            if let reason = failures.first {
                text += " · " + (failures.count == 1 ? L(format: "1 skipped (%@)", reason) : L(format: "%lld skipped (%@)", failures.count, reason))
            }
            self.undo = UndoBanner(text: text, sessions: [])
        }
    }

    func revealTranscript(_ s: SessionSummary) {
        Task {
            guard let db = openDB(), let d = try? await db.read({ try Queries.detail($0, id: s.id) }),
                  let c = d.copies.first(where: { !$0.isSubagent && $0.state != "gone" }) else { return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: c.path)])
        }
    }

    func restartDaemon() {
        guard !SceneSnapshots.active else { return }
        DaemonManager.restart()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            if self?.daemonConnected == false { _ = DaemonManager.reregister() }
        }
    }

    // MARK: Restore (P5)

    var restoreDismissedBoot: Int {
        get { UserDefaults.standard.integer(forKey: "restoreDismissedBoot") }
        set { UserDefaults.standard.set(newValue, forKey: "restoreDismissedBoot") }
    }

    func checkRestore() {
        Task {
            guard let r = try? await client.call("sessions.restore", ["dry_run": true]) else { restorePlan = nil; return }
            let opened = r["opened"]?.stringArray ?? []
            guard !opened.isEmpty, restoreDismissedBoot != currentBoot else { restorePlan = nil; return }
            restorePlan = r
            restoreChecked = Set(opened)
        }
    }

    var currentBoot: Int {
        var tv = timeval(); var size = MemoryLayout<timeval>.size
        sysctlbyname("kern.boottime", &tv, &size, nil, 0)
        return Int(tv.tv_sec) / 60
    }

    func restore(typeOnly: Bool) {
        let only = Array(restoreChecked)
        restorePlan = nil
        restoreDismissedBoot = currentBoot
        Task {
            if let r = await act("sessions.restore", ["type_only": .bool(typeOnly), "only": .array(only.map { .string($0) })]) {
                undo = UndoBanner(text: L(format: "%lld sessions restored", (r["opened"]?.stringArray ?? []).count), sessions: [])
            }
        }
    }

    func dismissRestore() {
        restorePlan = nil
        restoreDismissedBoot = currentBoot
    }
}

/// Local execution of an AppleScript returned by the daemon (the app then asks for its own permission).
enum LocalScript {
    static func run(_ source: String) {
        DispatchQueue.global(qos: .userInitiated).async {
            var err: NSDictionary?
            NSAppleScript(source: source)?.executeAndReturnError(&err)
            if let err { AgtLog.shared.error("AppleScript de l'app : \(err[NSAppleScript.errorMessage] ?? err)") }
        }
    }
}

enum Format {
    static func tokens(_ n: Int64) -> String {
        let one = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(1)).locale(locale)
        if n >= 1_000_000_000 { return (Double(n) / 1e9).formatted(one) + L(" B") }
        if n >= 1_000_000 { return (Double(n) / 1e6).formatted(one) + " M" }
        return n >= 1000 ? String(format: "%.0f k", Double(n) / 1e3) : "\(n)"
    }

    /// "1 234 $", "12,40 $": no cents above $100. `digits` forces the precision (costs of
    /// a few thousandths of a dollar for an LLM task).
    static func dollars(_ v: Double, digits: Int? = nil) -> String {
        let n = v.formatted(.number.precision(.fractionLength(digits ?? (v >= 100 ? 0 : 2))).locale(locale))
        return Lang.rendered == "en" ? "$" + n : n + "\u{202F}$"
    }

    /// Short name of a model: without the provider prefix or the version date
    /// ("deepseek/deepseek-v4-flash-0731" → "deepseek-v4-flash").
    static func modelName(_ id: String) -> String {
        let last = id.split(separator: "/").last.map(String.init) ?? id
        return last.replacingOccurrences(of: #"-\d{4,8}$"#, with: "", options: .regularExpression)
    }

    /// "~/Perso/agent-companion": the home folder abbreviated, as in the terminal. The whole path then fits
    /// in the sheet instead of being cut at the start.
    static func path(_ p: String?) -> String {
        guard let p, !p.isEmpty else { return "—" }
        let home = NSHomeDirectory()
        if p == home { return "~" }
        return p.hasPrefix(home + "/") ? "~" + p.dropFirst(home.count) : p
    }

    /// "14 Go", "850 Mo": no decimal, for a badge.
    static func compactBytes(_ b: Int64) -> String {
        let g = Double(b) / 1_073_741_824
        return g >= 1 ? L(format: "%lld GB", Int(g.rounded())) : L(format: "%lld MB", Int((g * 1024).rounded()))
    }

    static func bytes(_ b: Int64?) -> String {
        guard let b, b > 0 else { return "—" }
        return b.formatted(.byteCount(style: .memory).locale(locale))
    }

    static func ago(_ ms: Int64?) -> String {
        guard let ms, ms > 0 else { return "—" }
        let d = Date(timeIntervalSince1970: Double(ms) / 1000)
        let s = -d.timeIntervalSinceNow
        if s < 60 { return L("just now") }
        if s < 3600 { return L(format: "%lld min ago", Int(s / 60)) }
        if Calendar.current.isDateInToday(d) { return d.formatted(time) }
        if Calendar.current.isDateInYesterday(d) { return L(format: "yesterday %@", d.formatted(time)) }
        if s < 7 * 86400 { return d.formatted(.dateTime.weekday(.abbreviated).hour().minute().locale(locale)) }
        return thisYear(d) ? d.formatted(.dateTime.day().month(.abbreviated).locale(locale))
                           : d.formatted(.dateTime.day().month(.abbreviated).year().locale(locale))
    }

    /// Date and time; the year only if it is not the current year ("9 nov. à 14:51").
    /// Day alone ("26 nov.", the year if it is not the current one).
    static func day(_ ms: Int64) -> String {
        let d = Date(timeIntervalSince1970: Double(ms) / 1000)
        return thisYear(d) ? d.formatted(.dateTime.day().month(.abbreviated).locale(locale))
                           : d.formatted(.dateTime.day().month(.abbreviated).year().locale(locale))
    }

    static func date(_ ms: Int64?) -> String {
        guard let ms else { return "—" }
        let d = Date(timeIntervalSince1970: Double(ms) / 1000)
        return thisYear(d) ? d.formatted(.dateTime.day().month(.abbreviated).hour().minute().locale(locale))
                           : d.formatted(.dateTime.day().month(.abbreviated).year().hour().minute().locale(locale))
    }

    static func thisYear(_ d: Date) -> Bool { Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year) }

    static func duration(from a: Int64?, to b: Int64?) -> String {
        guard let a, let b, b > a else { return "—" }
        let s = Double(b - a) / 1000
        if s < 3600 { return L(format: "%lld min", Int(s / 60)) }
        let one = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(1)).locale(locale)
        if s < 86400 { return (s / 3600).formatted(one) + " h" }
        return (s / 86400).formatted(one) + L(" d")
    }

    static func number(_ n: Int64) -> String { n.formatted(.number.locale(locale)) }

    /// Numbers and dates in the interface language (`Lang`), not in the system region: an
    /// interface in French keeps "12,40" even on a Mac set to English.
    static let locale = Lang.locale
    static let time = Date.FormatStyle.dateTime.hour().minute().locale(locale)
}
