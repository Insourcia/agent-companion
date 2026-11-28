import AgtCore
import AgtLLM
import AppKit
import Foundation
import GRDB
import SwiftUI

/// Ordre de la barre latérale, qui donne aussi les raccourcis ⌘1 à ⌘7 (`AppCommands`) : ⌘1 à ⌘4 suivent la
/// spécification (Sessions, Recherche, Fils du bus, Quotas), les vues venues ensuite se rangent après.
enum Pane: String, Hashable, CaseIterable {
    case sessions, fils, quotas, performance, salles, outils
    var label: String {
        switch self {
        case .sessions: L("Sessions"); case .fils: L("Fils du bus"); case .salles: L("Salles")
        case .quotas: L("Quotas"); case .performance: L("Performance"); case .outils: L("Outils")
        }
    }
    var symbol: String {
        switch self {
        case .sessions: "rectangle.stack"; case .fils: "bubble.left.and.bubble.right"
        case .salles: "person.3"
        case .quotas: "gauge.with.dots.needle.33percent"
        case .performance: "cpu"
        case .outils: "wrench.and.screwdriver"
        }
    }
    /// Rang dans la barre latérale, à partir de 1 : le chiffre du raccourci ⌘.
    var number: Int { (Pane.allCases.firstIndex(of: self) ?? 0) + 1 }
    var shortcutKey: KeyEquivalent { KeyEquivalent(Character("\(number)")) }
    /// « Quotas (⌘4) » : la bulle d'aide de la barre latérale fait connaître le raccourci.
    var shortcutHelp: String { L(format: "%@ (⌘%lld)", label, number) }
}

/// Correspondances : messages de la session trouvés par la recherche en cours (seulement pendant une recherche).
enum DetailTab: String, Hashable { case fiche, transcript, correspondances }

/// Ligne de la liste : une session, ou un de ses sous-agents (repliés sous la mère).
struct ListRow: Identifiable, Hashable {
    let id: String
    let session: SessionSummary
    let subagent: SubagentInfo?
    var children: [ListRow]?
    /// Recherche en cours : messages de la session trouvés par leur contenu.
    var match: SessionMatch? = nil
    /// Recherche en cours : trouvée par son nom, son projet ou son identifiant (ces lignes passent en tête).
    var byName = true

    var isSubagent: Bool { subagent != nil }
    var title: String { subagent.map { $0.description ?? $0.type ?? "sous-agent" } ?? session.title }
    var lastActivity: Int64 { subagent?.lastAt ?? session.lastMessageAt ?? session.startedAt ?? 0 }
    var messages: Int { subagent?.messageCount ?? session.messageCount }
    var ram: Int64 { subagent == nil ? (session.rssBytes ?? 0) : 0 }
    var model: String { subagent?.model ?? session.model ?? "" }
    var project: String { subagent == nil ? session.projectName : "" }
}

/// Bandeau de confirmation non bloquante, avec annulation (P3).
struct UndoBanner: Equatable {
    var text: String
    var sessions: [String]
}

/// État de l'app : lectures directes de la base (lecture seule), actions par la socket du démon.
@MainActor
final class AppModel: ObservableObject {
    @Published var daemonConnected = false
    @Published var lastDataAt: Date?
    @Published var status: DaemonStatus?
    @Published var registration = ""
    @Published var sessions: [SessionSummary] = []
    @Published var subagents: [String: [SubagentInfo]] = [:]
    @Published var profiles: [ProfileRow] = []
    @Published var pane: Pane = .sessions
    // Bus (jalon 5)
    @Published var busInfos: [BusInfo] = []
    /// Réponses automatiques du bus, session → mode (`BusAutoReply`).
    @Published var busAutoModes: [String: BusAutoReply.Mode] = [:]
    /// Session pour laquelle on confirme le mode « direct » (réponses envoyées sans relecture).
    @Published var confirmDirectReply: SessionSummary?
    @Published var busTeamHome = "~/.agent-bus"
    @Published var busSelected: String?
    @Published var busThreadSelection: String?
    @Published var busUnread = 0
    // Équipe, étape « observer » (TeamViews)
    @Published var teamEnabled = false
    @Published var teamDiscreet = Set<String>()
    // Quotas (jalon 6)
    @Published var quotaCards: [QuotaCardData] = []
    @Published var selection = Set<String>()
    @Published var detailTab: DetailTab = .fiche
    @Published var showInspector = true
    /// Fiche à droite de la liste, repliable pour donner toute la largeur à la liste ; gardé d'un lancement à l'autre.
    @Published var showDetail = UserDefaults.standard.object(forKey: "sessions.showDetail") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showDetail, forKey: "sessions.showDetail") }
    }
    @Published var scope: SessionFilter.Scope = .live
    @Published var pinnedOnly = false
    @Published var filterText = ""
    /// Profil dont la liste montre seule les sessions (recherche comprise) ; nil : tous. À lire par `scopedProfile`.
    @Published var profileScope: String?
    @Published var errorMessage: String?
    @Published var undo: UndoBanner?
    @Published var restorePlan: JSONValue?
    @Published var restoreChecked = Set<String>()
    @Published var focusFilterToken = 0
    // Recherche dans la liste des sessions (SessionSearch.swift) : le texte est `filterText`.
    @Published var searchKind: SearchKind = .partout
    @Published var searchPeriod: SearchPeriod = .tout
    @Published var searchProject = ""
    @Published var searchIncludeArchived = true
    @Published var searchLayout: SearchLayout = .sessions
    @Published var contentMatches: SessionMatches?
    /// Vue Extraits : les messages trouvés, groupés par session (200 au plus, comme `agco search`).
    @Published var excerpts: SearchResult?
    @Published var searchError: String?
    @Published var searchPending = false
    /// Présentation Modèle : la dernière question posée au modèle et sa réponse.
    @Published var modelResult: NLSearchResult?
    @Published var modelRunning = false
    /// Recherche par le modèle en cours, pour l'arrêter (`search.cancel`) et ignorer sa réponse une fois arrêtée.
    var modelSearchID: String?
    /// Question posée au modèle (en cours ou affichée) : un autre texte dans le champ est une nouvelle recherche.
    var modelQuestion: String?
    var searchTask: Task<Void, Never>?
    /// Message à atteindre dans le transcript (P2).
    @Published var transcriptTarget: (session: String, uuid: String)?
    @Published var confirmDelete: [String]?
    // Jalon 4 : moteur LLM, analyses, doublons.
    @Published var llmStatus: JSONValue?
    /// Tâches à la demande lancées depuis l'app et pas encore revenues (clé : type + sessions).
    @Published var busyTasks = Set<String>()
    @Published var showDuplicates = false
    /// Assistant de premier lancement (`OnboardingSheet`).
    @Published var showOnboarding = false
    /// Volet des Réglages à ouvrir (valeur de `SettingsPane`), pour du code qui n'est pas une vue : la fenêtre
    /// principale l'ouvre par `openSettings`, seul chemin qui marche depuis macOS 14 (`showSettingsWindow:` est ignoré).
    @Published var settingsRequest: String?
    /// Lien d'invitation ouvert depuis un message, en attente d'être repris par Réglages › Équipe.
    @Published var pendingInvitationLink: String?
    /// Dossiers qui changent de compte par `/login` (`AccountSwitch`), et celui dont la séparation est ouverte.
    @Published var accountSwitches: [AccountSwitch] = []
    @Published var splitTarget: AccountSwitch?
    /// Salles : sessions choisies pour en ouvrir une (feuille), salle affichée.
    @Published var roomCandidates: RoomCandidates?
    @Published var askTarget: AskTarget?
    /// Session à envoyer à un collègue, et envoi reçu à reprendre ou enregistrer.
    @Published var sendTarget: SendTarget?
    @Published var receiveTarget: EnvoiRef?
    @Published var roomSelection: String?
    /// Sessions où chercher les doublons ; vide : les sessions récentes.
    @Published var duplicatesScope: [String] = []
    @Published var mergeStep: String?
    @Published var shownAnalysis: AnalysisInfo?
    @Published var exportTarget: ExportTarget?

    let paths = AgtPaths()
    let client: AgtEventClient
    var db: DatabaseQueue?
    private var reloadTask: Task<Void, Never>?
    private var pendingReload = false

    init() {
        try? FileManager.default.createDirectory(at: paths.logsDir, withIntermediateDirectories: true)
        AgtLog.shared.open(paths.logsDir.appendingPathComponent("app.log"))
        client = AgtEventClient(paths: paths)
        // Une instance de capture ne touche pas à launchd : lancée depuis build/, elle lui rattacherait le démon.
        let (mode, msg) = SceneSnapshots.active ? (DaemonManager.Mode.none, "capture") : DaemonManager.ensureRegistered()
        registration = "\(mode.rawValue)" + (msg.map { " — \($0)" } ?? "")
        client.onConnectionChange = { [weak self] ok in
            Task { @MainActor in
                guard let self else { return }
                self.daemonConnected = ok
                if ok { self.refreshStatus(); self.reload(); self.checkRestore(); self.refreshLLMStatus(); self.refreshBus(); self.refreshQuotas(); self.refreshUpdater() }
            }
        }
        client.onEvent = { [weak self] e in
            Task { @MainActor in self?.handle(e) }
        }
        client.start()
        reload()
    }

    // MARK: Lectures

    func openDB() -> DatabaseQueue? {
        if let db { return db }
        guard FileManager.default.fileExists(atPath: paths.database.path) else { return nil }
        db = try? AgtDatabase.openReader(paths: paths)
        return db
    }

    /// Relit la liste ; regroupe les demandes rapprochées (les événements arrivent par paquets de 250 ms).
    func reload() {
        if reloadTask != nil { pendingReload = true; return }
        guard let db = openDB() else { return }
        reloadTask = Task.detached(priority: .userInitiated) { [weak self] in
            let r = try? await db.read { db -> ([SessionSummary], [String: [SubagentInfo]], [ProfileRow], [AccountSwitch]) in
                var f = SessionFilter(); f.scope = .all
                // `profile_accounts` manque tant que le démon n'a pas migré la base (schéma 9).
                return (try Queries.sessions(db, filter: f), try Queries.subagentsBySession(db), try Queries.profiles(db),
                        (try? AccountSwitch.detect(db)) ?? [])
            }
            await MainActor.run {
                guard let self else { return }
                if let r { self.sessions = r.0; self.subagents = r.1; self.profiles = r.2; self.accountSwitches = r.3; self.lastDataAt = Date() }
                self.reloadTask = nil
                if self.pendingReload { self.pendingReload = false; self.reload() }
            }
        }
    }

    func handle(_ e: AgtEvent) {
        switch e.event {
        case "db.changed":
            reload()
            if e.tables?.contains("profiles") == true || e.tables?.contains("sessions") == true { refreshStatus() }
            if e.tables?.contains("settings") == true || e.tables?.contains("profiles") == true { refreshLLMStatus() }
            if e.tables?.contains("bus_threads") == true || e.tables?.contains("settings") == true { refreshBus() }
            if e.tables?.contains("quota_readings") == true || e.tables?.contains("profiles") == true { refreshQuotas() }
            if e.tables?.contains("sessions") == true || e.tables?.contains("live_processes") == true { refreshIdleCandidates(throttled: true) }
        case "notify":
            Notifier.shared.post(e.data)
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

    /// Le flux des mises à jour vient du serveur de l'espace d'équipe (`AppUpdater`).
    func refreshUpdater() {
        Task {
            guard let raw = try? await client.call("espace.status") else { return }
            let spaces = (try? raw["espaces"]?.decode([EspaceStatus].self)) ?? []
            AppUpdater.shared.use(servers: spaces.map(\.server))
        }
    }

    private var daemonRefreshed = false

    /// Après une mise à jour (Sparkle, ou l'app remplacée à la main), le démon tourne encore sur l'ancien binaire du
    /// paquet : l'app le réenregistre, comme `build-app.sh` après une installation. Une fois par lancement, et seulement
    /// si le démon vient de ce même paquet et a un build plus ancien. Une copie lancée d'ailleurs (`build/`) ne lui
    /// prend pas le démon ; un démon antérieur aux mises à jour automatiques ne dit ni son paquet ni son build.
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

    var enabledProfiles: [ProfileRow] { profiles.filter(\.enabled) }
    var multiProfile: Bool { enabledProfiles.count > 1 }

    /// Lignes de la liste selon le filtre d'état, l'épingle, les profils et le texte.
    var rows: [ListRow] {
        // Texte tapé : recherche dans toutes les sessions, quel que soit l'état ou l'épingle (P1 : Entrée réveille
        // une endormie, ouvre la fiche d'une archivée).
        if isSearching { return searchRows }
        return sessions.filter { s in
            switch scope {
            case .live: if !s.state.isLive { return false }
            case .asleep: if s.state != .endormie { return false }
            case .archived: if s.state != .arretee && s.state != .archivee { return false }
            case .all: break
            }
            if pinnedOnly && !s.pinned { return false }
            return profileVisible(s)
        }.map { listRow($0) }
    }

    /// Portée en vigueur : celle choisie, tant que son profil est encore actif et qu'il y en a plusieurs. Un profil
    /// désactivé pendant qu'il était choisi ne doit pas laisser une liste vide sans rien pour en sortir.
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
        sessions.filter { s in
            switch scope {
            case .live: return s.state.isLive
            case .asleep: return s.state == .endormie
            case .archived: return s.state == .arretee || s.state == .archivee
            case .all: return true
            }
        }.count
    }

    /// Sessions sélectionnées (une ligne de sous-agent désigne sa session mère).
    var selectedSessions: [SessionSummary] {
        let ids = Set(selection.map { String($0.split(separator: "/").first ?? "") })
        return sessions.filter { ids.contains($0.id) }
    }

    func session(_ id: String) -> SessionSummary? { sessions.first { $0.id == id } }

    /// Mémoire des sessions vivantes, sous-processus compris.
    var liveMemory: Int64 { sessions.filter { $0.state.isLive }.reduce(0) { $0 + ($1.rssBytes ?? 0) } }

    /// Sessions vivantes bloquées sur l'utilisateur (permission, question), la plus ancienne attente d'abord :
    /// ce qui demande un geste passe avant tout le reste (bandeau de la liste, badge, barre de menus).
    var waitingSessions: [SessionSummary] {
        sessions.filter { $0.state.isLive && $0.isWaiting }
            .sorted { ($0.statusSince ?? .max) < ($1.statusSince ?? .max) }
    }

    /// Session › Session suivante qui attend (⇧⌘J) : la plus ancienne d'abord, puis la suivante à chaque appel, en
    /// boucle. Montre sa fiche dans la vue Sessions, sur une liste qui la contient.
    func selectNextWaiting() {
        let w = waitingSessions
        guard !w.isEmpty else { return }
        let current = selection.first.flatMap { id in w.firstIndex { $0.id == id } }
        let next = current.map { w[($0 + 1) % w.count] } ?? w[0]
        pane = .sessions
        if scope == .asleep || scope == .archived { scope = .live }
        selection = [next.id]
        detailTab = .fiche
    }

    // MARK: Actions (socket du démon)

    /// Appel d'action. Le démon rend l'AppleScript quand il n'a pas l'autorisation du terminal : l'app l'exécute.
    @discardableResult
    /// `onRefused` reçoit tout échec (démon injoignable, refus du démon, erreur de transport) pour que l'appelant
    /// l'affiche à côté de son action. Sans lui, l'échec part dans l'alerte de la fenêtre principale : depuis les
    /// Réglages, elle s'ouvrait derrière, hors de vue.
    func act(_ method: String, _ params: [String: JSONValue], onRefused: ((String) -> Void)? = nil) async -> JSONValue? {
        let fail: (String) -> Void = { m in if let onRefused { onRefused(m) } else { self.errorMessage = m } }
        // Mode capture : l'app tourne devant le vrai démon, et une touche Entrée tapée ailleurs pendant qu'elle a le
        // focus déclenchait « Aller à l'onglet » (vécu le 2026-11-24). Aucune action ne part d'une capture.
        guard !SceneSnapshots.active else { AgtLog.shared.info("capture : action \(method) ignorée"); return nil }
        guard daemonConnected else { fail(L("Le démon ne répond pas : action impossible.")); return nil }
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
            if ["sessions.open", "sessions.wake", "envoi.reprendre"].contains(method), r["ok"]?.boolValue != false { Self.bringTerminalForward(r["terminal_bundle"]?.stringValue) }
            return r
        } catch AgtClient.Failure.remote(let e) {
            AgtLog.shared.info("refus du démon pour \(method)")
            fail(e.message)
        } catch {
            fail("\(error)")
        }
        return nil
    }

    /// macOS 14 ignore souvent l'`activate` d'un AppleScript lancé par un processus d'arrière-plan (le démon) :
    /// l'app, au premier plan, cède l'activation au terminal (iTerm ou Terminal).
    static func bringTerminalForward(_ bundleID: String?) {
        guard let term = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID ?? "com.googlecode.iterm2").first,
              let url = term.bundleURL else { return }
        NSApp.yieldActivation(to: term)
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, err in
            if let err { AgtLog.shared.error("activation du terminal : \(err.localizedDescription)") }
        }
    }

    /// Action principale d'une ligne (P1) : aller à l'onglet, réveiller, ou ouvrir la fiche d'une archivée.
    func primaryAction(_ ids: Set<String>) {
        guard let first = ids.first.map({ String($0.split(separator: "/").first ?? "") }), let s = session(first) else { return }
        switch s.state {
        case .vivante, .inactive: open(s)
        case .endormie: Task { await act("sessions.wake", ["id": .string(s.id), "ask": true]) }
        case .arretee: open(s)
        case .archivee: selection = [s.id]; detailTab = .fiche
        }
    }

    func open(_ s: SessionSummary) {
        Task { await act("sessions.open", ["id": .string(s.id), "ask": true], onRefused: { self.openFailure = OpenFailure(session: s, message: $0) }) }
    }

    /// P1, cas d'erreur : l'onglet n'est pas joignable. La fiche propose alors la reprise ou la commande.
    struct OpenFailure: Identifiable {
        var id: String { session.id }
        let session: SessionSummary
        let message: String
    }
    @Published var openFailure: OpenFailure?

    func wake(_ list: [SessionSummary]) {
        Task { for s in list where s.state == .endormie { await act("sessions.wake", ["id": .string(s.id), "ask": true]) } }
    }

    func sleep(_ list: [SessionSummary]) {
        let live = list.filter { $0.state.isLive }
        let pinned = live.filter(\.pinned)
        let targets = live.filter { !$0.pinned }
        guard !targets.isEmpty else {
            errorMessage = pinned.isEmpty ? L("Aucune session vivante dans la sélection.") : L("Sessions épinglées : jamais endormies.")
            return
        }
        Task {
            guard let r = await act("sessions.sleep", ["ids": .array(targets.map { .string($0.id) })]) else { return }
            let slept = r["slept"]?.stringArray ?? []
            let freed = r["freed_bytes"]?.intValue ?? 0
            // Une phrase par nombre : les accords du français ne se traduisent pas par un suffixe.
            var text = slept.count == 1 ? L(format: "1 session endormie, %@ libérés", Format.bytes(freed))
                : L(format: "%lld sessions endormies, %@ libérés", slept.count, Format.bytes(freed))
            if !pinned.isEmpty {
                text += " · " + (pinned.count == 1 ? L("1 épinglée laissée éveillée") : L(format: "%lld épinglées laissées éveillées", pinned.count))
            }
            let skipped = r["skipped"]?.arrayValue ?? []
            if !skipped.isEmpty {
                let reason = skipped.first?["reason"]?.stringValue ?? ""
                text += " · " + (skipped.count == 1 ? L(format: "1 ignorée (%@)", reason) : L(format: "%lld ignorées (%@)", skipped.count, reason))
            }
            undo = UndoBanner(text: text, sessions: slept)
        }
    }

    /// « Endormir les inactives (N) » : même calcul que `--idle-over` (seuil d'hibernation, sans plancher de récentes).
    @Published var idleCandidates: [String] = []
    /// Candidates encore vivantes : une session endormie entre deux calculs ne compte plus, sans attendre le suivant.
    var liveIdleCandidates: [String] {
        let live = Set(sessions.filter { $0.state.isLive }.map(\.id))
        return idleCandidates.filter { live.contains($0) }
    }
    private var idleCandidatesAt: Date?
    /// Le calcul relit les transcripts (réveils programmés) : quelques secondes côté démon. Sur un changement de la
    /// base, une fois par minute au plus ; à l'ouverture de la vue Sessions, toujours.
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

    func undoSleep() {
        guard let u = undo else { return }
        undo = nil
        Task { for id in u.sessions { await act("sessions.wake", ["id": .string(id), "ask": true]) } }
    }

    func setPinned(_ list: [SessionSummary], _ on: Bool) {
        Task { await act("sessions.keep", ["ids": .array(list.map { .string($0.id) }), "on": .bool(on)]) }
    }

    func copyResumeCommand(_ s: SessionSummary) {
        Task {
            guard let r = await act("sessions.resume_command", ["id": .string(s.id)]), let c = r["command"]?.stringValue else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(c, forType: .string)
            undo = UndoBanner(text: L("Commande de reprise copiée"), sessions: [])
        }
    }

    func move(_ list: [SessionSummary], to profile: ProfileRow) {
        Task {
            for s in list {
                if let r = await act("sessions.move", ["id": .string(s.id), "to": .string(profile.configDir)]) {
                    undo = UndoBanner(text: L(format: "%@ vers %@", L(r["action"]?.stringValue ?? "copie"), profile.displayLabel), sessions: [])
                }
            }
        }
    }

    func delete(_ ids: [String]) {
        Task {
            for id in ids { await act("sessions.delete", ["id": .string(id), "confirm": true]) }
            selection.subtract(ids)
        }
    }

    func revealTranscript(_ s: SessionSummary) {
        Task {
            guard let db = openDB(), let d = try? await db.read({ try Queries.detail($0, id: s.id) }),
                  let c = d.copies.first(where: { !$0.isSubagent && $0.state != "disparu" }) else { return }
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

    // MARK: Restauration (P5)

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
                undo = UndoBanner(text: L(format: "%lld sessions restaurées", (r["opened"]?.stringArray ?? []).count), sessions: [])
            }
        }
    }

    func dismissRestore() {
        restorePlan = nil
        restoreDismissedBoot = currentBoot
    }
}

/// Exécution locale d'un AppleScript rendu par le démon (l'app demande alors sa propre autorisation).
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
        if n >= 1_000_000_000 { return (Double(n) / 1e9).formatted(one) + L(" Md") }
        if n >= 1_000_000 { return (Double(n) / 1e6).formatted(one) + " M" }
        return n >= 1000 ? String(format: "%.0f k", Double(n) / 1e3) : "\(n)"
    }

    /// « 1 234 $ », « 12,40 $ » : sans centimes au-delà de 100 $. `digits` force la précision (coûts de
    /// quelques millièmes de dollar d'une tâche LLM).
    static func dollars(_ v: Double, digits: Int? = nil) -> String {
        let n = v.formatted(.number.precision(.fractionLength(digits ?? (v >= 100 ? 0 : 2))).locale(locale))
        return Lang.rendered == "en" ? "$" + n : n + "\u{202F}$"
    }

    /// Nom court d'un modèle : sans le préfixe du fournisseur ni la date de version
    /// (« deepseek/deepseek-v4-flash-0731 » → « deepseek-v4-flash »).
    static func modelName(_ id: String) -> String {
        let last = id.split(separator: "/").last.map(String.init) ?? id
        return last.replacingOccurrences(of: #"-\d{4,8}$"#, with: "", options: .regularExpression)
    }

    /// « ~/Perso/agent-companion » : le dossier personnel abrégé, comme dans le terminal. Le chemin entier tient
    /// alors dans la fiche au lieu d'y être coupé par le début.
    static func path(_ p: String?) -> String {
        guard let p, !p.isEmpty else { return "—" }
        let home = NSHomeDirectory()
        if p == home { return "~" }
        return p.hasPrefix(home + "/") ? "~" + p.dropFirst(home.count) : p
    }

    /// « 14 Go », « 850 Mo » : sans décimale, pour un badge.
    static func compactBytes(_ b: Int64) -> String {
        let g = Double(b) / 1_073_741_824
        return g >= 1 ? L(format: "%lld Go", Int(g.rounded())) : L(format: "%lld Mo", Int((g * 1024).rounded()))
    }

    static func bytes(_ b: Int64?) -> String {
        guard let b, b > 0 else { return "—" }
        return b.formatted(.byteCount(style: .memory).locale(locale))
    }

    static func ago(_ ms: Int64?) -> String {
        guard let ms, ms > 0 else { return "—" }
        let d = Date(timeIntervalSince1970: Double(ms) / 1000)
        let s = -d.timeIntervalSinceNow
        if s < 60 { return L("à l'instant") }
        if s < 3600 { return L(format: "il y a %lld min", Int(s / 60)) }
        if Calendar.current.isDateInToday(d) { return d.formatted(time) }
        if Calendar.current.isDateInYesterday(d) { return L(format: "hier %@", d.formatted(time)) }
        if s < 7 * 86400 { return d.formatted(.dateTime.weekday(.abbreviated).hour().minute().locale(locale)) }
        return thisYear(d) ? d.formatted(.dateTime.day().month(.abbreviated).locale(locale))
                           : d.formatted(.dateTime.day().month(.abbreviated).year().locale(locale))
    }

    /// Date et heure ; l'année seulement si ce n'est pas l'année en cours (« 9 nov. à 14:51 »).
    /// Jour seul (« 26 nov. », l'année si ce n'est pas celle en cours).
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
        return (s / 86400).formatted(one) + L(" j")
    }

    static func number(_ n: Int64) -> String { n.formatted(.number.locale(locale)) }

    /// Nombres et dates dans la langue de l'interface (`Lang`), pas dans la région du système : une
    /// interface en français garde « 12,40 » même sur un Mac réglé en anglais.
    static let locale = Lang.locale
    static let time = Date.FormatStyle.dateTime.hour().minute().locale(locale)
}
