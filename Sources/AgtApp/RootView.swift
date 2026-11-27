import AgtCore
import SwiftUI

/// Fenêtre principale (document UX §3) : barre latérale, liste, détail, inspecteur, bandeaux.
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
                    // Sessions qui attendent : en travers de la liste et de la fiche, comme les autres bandeaux, pour
                    // que les en-têtes des deux zones (et leurs boutons) partent de la même hauteur.
                    let waiting = model.waitingSessions
                    if !waiting.isEmpty {
                        WaitingStrip(sessions: waiting)
                        Rectangle().fill(theme.paneLine).frame(height: 1)
                    }
                    HSplitView {
                        // La liste prend la place ; la fiche garde une largeur de lecture.
                        SessionsList().frame(minWidth: 560, idealWidth: 760).layoutPriority(1)
                        if model.showDetail { DetailPane().frame(minWidth: 420, idealWidth: 460, maxWidth: 620) }
                    }
                case .fils:
                    BusView()
                case .salles:
                    RoomsView()
                case .quotas:
                    QuotasView()
                case .performance:
                    PerformanceView()
                case .outils:
                    ToolsView()
                }
            }
            .background(theme.bg.ignoresSafeArea())
            // L'inspecteur décrit la session choisie dans la liste : seulement dans la vue Sessions.
            .inspector(isPresented: Binding(get: { model.showInspector && model.pane == .sessions },
                                            set: { if model.pane == .sessions { model.showInspector = $0 } })) {
                SessionInspector().inspectorColumnWidth(min: 220, ideal: 260, max: 340)
            }
            // Après l'inspecteur, pour le couvrir aussi : la barre d'outils n'a pas de fond propre, et sans cet aplat les
            // séparateurs de colonnes (liste et fiche, inspecteur) monteraient jusqu'au titre. Elle garde ainsi la teinte
            // du contenu jusqu'au bord droit de la fenêtre.
            .overlay(alignment: .top) {
                GeometryReader { g in
                    theme.bg.frame(height: g.safeAreaInsets.top).offset(y: -g.safeAreaInsets.top)
                }
                .allowsHitTesting(false)
            }
            // Trait sous la barre d'outils, de la barre latérale au bord droit : les séparateurs de colonnes en descendent
            // au lieu de partir de nulle part.
            .overlay(alignment: .top) { Rectangle().fill(theme.paneLine).frame(height: 1).allowsHitTesting(false) }
        }
        // Pas de fond propre à la barre d'outils : la barre latérale monte jusqu'en haut de la fenêtre avec sa teinte, et
        // le reste de la barre, inspecteur compris, prend la teinte du contenu (aplat ci-dessus). Le titre de la page se
        // détache ainsi de la barre latérale, plus sombre, et le haut de la fenêtre reste d'un seul tenant.
        .toolbarBackground(.hidden, for: .windowToolbar)
        .sheet(isPresented: $model.showDuplicates) { DuplicatesSheet() }
        .sheet(isPresented: $model.showOnboarding) { OnboardingSheet() }
        .sheet(item: $model.splitTarget) { w in AccountSplitSheet(sw: w) }
        .sheet(item: $model.roomCandidates) { c in RoomSheet(candidates: c) }
        .sheet(item: $model.askTarget) { t in AskSheet(target: t) }
        .sheet(item: $model.sendTarget) { t in SendSessionSheet(sessionID: t.id) }
        .sheet(item: $model.receiveTarget) { r in ReceiveSheet(ref: r) }
        // Premier lancement : une fois le démon joint et les profils lus.
        .onChange(of: model.profiles.count) { _, n in
            if n > 0 && OnboardingSheet.needed && !model.showOnboarding { model.showOnboarding = true }
        }
        .sheet(item: $model.shownAnalysis) { a in AnalysisSheet(analysis: a) }
        .sheet(item: $model.exportTarget) { t in ExportSheet(target: t) }
        .navigationTitle(model.pane.label)
        .onChange(of: model.settingsRequest) { _, pane in
            guard let pane else { return }
            UserDefaults.standard.set(pane, forKey: "settingsTab")
            openSettings()
            model.settingsRequest = nil
        }
        .alert("Action impossible", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .alert(item: $model.openFailure) { f in
            Alert(title: Text("Impossible d'aller à l'onglet de « \(f.session.title) »"),
                  message: Text(f.message + (f.session.state.isLive
                      ? ". La session tourne hors d'iTerm : sa commande de reprise permet de la rouvrir ailleurs une fois arrêtée."
                      : ".")),
                  primaryButton: f.session.state.isLive
                      ? .default(Text("Copier la commande de reprise")) { model.copyResumeCommand(f.session) }
                      : .default(Text("Reprendre dans un nouvel onglet")) {
                          Task { await model.act("sessions.open", ["id": .string(f.session.id), "ask": true]) } },
                  secondaryButton: f.session.state.isLive
                      ? .cancel(Text("Fermer"))
                      : .default(Text("Copier la commande de reprise")) { model.copyResumeCommand(f.session) })
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { model.confirmDelete != nil }, set: { if !$0 { model.confirmDelete = nil } }),
                            titleVisibility: .visible) {
            Button("Placer dans la Corbeille", role: .destructive) {
                if let ids = model.confirmDelete { model.delete(ids) }
                model.confirmDelete = nil
            }
            Button("Annuler", role: .cancel) { model.confirmDelete = nil }
        } message: {
            Text("Les transcripts de toutes les copies partent dans la Corbeille, d'où ils se récupèrent. L'index les oublie.")
        }
        .confirmationDialog("Réponses directes pour « \(model.confirmDirectReply?.title ?? "") » ?",
                            isPresented: Binding(get: { model.confirmDirectReply != nil }, set: { if !$0 { model.confirmDirectReply = nil } }),
                            titleVisibility: .visible) {
            Button("Activer les réponses directes") {
                if let s = model.confirmDirectReply { model.setAutoReply(s, .direct, confirmed: true) }
                model.confirmDirectReply = nil
            }
            Button("Annuler", role: .cancel) { model.confirmDirectReply = nil }
        } message: {
            Text("Quand un message du bus arrive sur un fil de cette session, elle rédige la réponse sans outils, depuis ce qu'elle sait, et la réponse part en ton nom sans que tu la relises. Elle commence par « [réponse automatique … non relue] ». Plafond par expéditeur et par jour au tarif API, payé par ton compte : \(Int(BusAutoReply.defaultDailyUSD)) $ par défaut (agco bus auto --plafond).")
        }
    }

    var deleteTitle: String {
        let n = model.confirmDelete?.count ?? 0
        if n == 1, let id = model.confirmDelete?.first, let s = model.session(id) { return "Supprimer « \(s.title) » ?" }
        return "Supprimer \(n) sessions ?"
    }

    // MARK: Barre latérale

    /// Sessions : celles qui attendent une réponse (le seul compte qui appelle un geste). Fils : messages non lus.
    /// Performance : mémoire des sessions vivantes, sous-processus compris (le chiffre qui dit quand endormir ; le
    /// CPU varie trop d'une minute à l'autre pour un badge).
    func badge(_ p: Pane) -> Text? {
        switch p {
        case .sessions: model.waitingSessions.isEmpty ? nil : Text("\(model.waitingSessions.count)")
        case .fils: model.busUnread > 0 ? Text("\(model.busUnread)") : nil
        case .performance: model.liveMemory > 0 ? Text(Format.compactBytes(model.liveMemory)) : nil
        default: nil
        }
    }

    func sidebarLabel(_ p: Pane) -> String {
        switch p {
        case .sessions:
            let n = model.waitingSessions.count
            return n == 0 ? p.label : n == 1 ? L("Sessions, 1 attend ta réponse") : L(format: "Sessions, %lld attendent ta réponse", n)
        case .fils: return model.busUnread > 0 ? L(format: "%@, %lld non lus", p.label, model.busUnread) : p.label
        case .performance: return model.liveMemory > 0 ? L(format: "%@, %@ de mémoire pour les sessions", p.label, Format.bytes(model.liveMemory)) : p.label
        default: return p.label
        }
    }

    var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Une seule liste, sans en-tête « Vues » : l'en-tête ne disait rien que la liste ne montre déjà.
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
                Text(model.daemonConnected ? L("Démon actif") : L("Démon injoignable")).font(Typo.secondary).foregroundStyle(theme.text)
            }
            if let st = model.status {
                Text("\(st.sessions) sessions indexées").font(Typo.monoSmall).foregroundStyle(theme.muted)
                    .help("Schéma de la base : version \(st.schema_version)")
                // L'indexation est un état du démon : elle vit ici, pas dans un bandeau qui ferait sauter la liste.
                // Liste encore vide (premier lancement) : la grande barre de son état vide prend le relais.
                if let i = st.ingest, i.running {
                    ProgressView(value: Double(i.files_done), total: Double(max(i.files_total, 1)))
                        .progressViewStyle(.linear).controlSize(.small).padding(.top, 2)
                    Text("Indexation \(i.files_done)/\(i.files_total)").font(Typo.monoSmall).foregroundStyle(theme.muted)
                        .help("Indexation : \(i.files_done) transcripts sur \(i.files_total)")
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
                   text: model.lastDataAt.map { d -> LocalizedStringKey in "Le démon ne répond pas. Les données affichées datent de \(d.formatted(Format.time))." }
                       ?? "Le démon ne répond pas. Aucune donnée chargée.") {
                Button("Relancer") { model.restartDaemon() }.themedButton(primary: true)
            }
        }
        ForEach(model.accountSwitches) { w in
            Banner(level: .info,
                   text: "Tu changes de compte dans \(AccountSwitch.shorten(w.configDir)) (\(w.otherName) puis \(w.currentName)). Garder les deux connectés ?") {
                Button("Séparer…") { model.splitTarget = w }.themedButton(primary: true)
                Button("Ignorer") { Task { await model.act("profiles.ignore_switch", ["profile": .int(w.profileID)]) } }.themedButton()
            }
        }
        if let plan = model.restorePlan {
            let ids = plan["opened"]?.stringArray ?? []
            VStack(alignment: .leading, spacing: 0) {
                Banner(level: .info,
                       text: ids.count > 1 ? "\(ids.count) sessions ouvertes avant le redémarrage. Les rouvrir dans iTerm ?"
                           : "1 session ouverte avant le redémarrage. La rouvrir dans iTerm ?") {
                    Button(showRestoreList ? "Masquer la liste" : "Choisir…") { showRestoreList.toggle() }.themedButton()
                    Button("Restaurer") { model.restore(typeOnly: false) }.themedButton(primary: true).disabled(model.restoreChecked.isEmpty)
                    Button("Taper seulement") { model.restore(typeOnly: true) }.themedButton().disabled(model.restoreChecked.isEmpty)
                        .help("Tape la commande de reprise sans l'exécuter")
                    Button("Ignorer") { model.dismissRestore() }.themedButton()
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
                if !u.sessions.isEmpty { Button("Annuler") { model.undoSleep() }.themedButton(primary: true) }
                Button("Fermer") { model.undo = nil }.themedButton()
            }
            .task(id: u.text) {
                try? await Task.sleep(for: .seconds(12))
                if model.undo?.text == u.text { model.undo = nil }
            }
        }
    }
}

/// Commandes de menu et raccourcis (document UX §6).
struct AppCommands: Commands {
    @ObservedObject var model: AppModel

    var body: some Commands {
        CommandGroup(after: .appInfo) { CheckForUpdatesCommand() }
        CommandGroup(after: .sidebar) {
            // ⌘1 à ⌘6 dans l'ordre de la barre latérale : le raccourci se devine en regardant la liste.
            ForEach(Pane.allCases, id: \.self) { p in
                Button(p.label) { model.pane = p }
                    .keyboardShortcut(p.shortcutKey)
            }
            Divider()
            Button(model.showDetail ? "Replier la fiche" : "Afficher la fiche") { model.showDetail.toggle() }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .disabled(model.pane != .sessions)
            Button(model.showInspector ? "Masquer les infos session" : "Afficher les infos session") { model.showInspector.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(model.pane != .sessions)
        }
        CommandGroup(after: .textEditing) {
            // Un seul champ : ⇧⌘F y cherche aussi dans le contenu, ⌘K garde le choix en cours.
            Button("Rechercher dans les sessions") {
                model.pane = .sessions
                if model.searchKind == .noms { model.searchKind = .partout }
                model.focusFilterToken += 1
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            Button("Filtrer la liste") { model.pane = .sessions; model.focusFilterToken += 1 }
                .keyboardShortcut("k", modifiers: [.command])
        }
        CommandGroup(replacing: .help) {
            Button("Assistant de démarrage…") { model.showOnboarding = true }
        }
        CommandMenu("Session") {
            let sel = model.selectedSessions
            Button("Session suivante qui attend") { model.selectNextWaiting() }
                .keyboardShortcut("j", modifiers: [.command, .shift])
                .disabled(model.waitingSessions.isEmpty)
            Divider()
            Button("Aller à l'onglet / Réveiller") { model.primaryAction(model.selection) }
                .keyboardShortcut("o", modifiers: [.command])
                .disabled(sel.isEmpty)
            Button("Endormir") { model.sleep(sel) }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .disabled(!sel.contains { $0.state.isLive })
            Button("Réveiller") { model.wake(sel) }
                // ⌥⌘W (document UX) est pris par « Tout fermer » du menu Fichier : ⌥⌘R (écart noté).
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(!sel.contains { $0.state == .endormie })
            Button("Copier la commande de reprise") { if let s = sel.first { model.copyResumeCommand(s) } }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(sel.count != 1 || !(sel.first?.state.isResumable ?? false))
            Divider()
            Button("Épingler / retirer l'épingle") {
                model.setPinned(sel, !(sel.allSatisfy(\.pinned)))
            }
            .keyboardShortcut("p", modifiers: [.command, .option])
            .disabled(sel.isEmpty)
            Button("Chercher les doublons…") { model.duplicatesScope = sel.count > 1 ? sel.map(\.id) : []; model.showDuplicates = true }
                .disabled(!model.daemonConnected)
            Divider()
            Button("Fiche") { model.detailTab = .fiche }.keyboardShortcut("[", modifiers: [.command])
            Button("Transcript") { model.detailTab = .transcript }.keyboardShortcut("]", modifiers: [.command])
            Divider()
            Button("Supprimer…") { model.confirmDelete = sel.map(\.id) }
                .keyboardShortcut(.delete, modifiers: [.command])
                .disabled(sel.isEmpty || sel.contains { $0.state.isLive })
        }
    }
}
