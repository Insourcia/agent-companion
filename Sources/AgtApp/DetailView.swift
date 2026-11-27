import AgtCore
import GRDB
import SwiftUI

/// Panneau central : fiche (par défaut) ou transcript d'une session ; barre groupée pour une sélection multiple.
struct DetailPane: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel

    var body: some View {
        let sel = model.selectedSessions
        // Correspondances : seulement pendant une recherche qui a trouvé des messages dans cette session ;
        // sinon l'onglet retombe sur la fiche, sans perdre le choix pour la session suivante.
        let single = sel.count == 1 ? sel.first : nil
        let match = single.flatMap { model.contentMatch($0.id) }
        let tab = model.detailTab == .correspondances && match == nil ? .fiche : model.detailTab
        VStack(spacing: 0) {
            // En-tête de la zone, quel que soit son contenu : onglets au centre, boutons de zones à droite, dans l'ordre
            // des zones à l'écran (fiche, puis infos session quand elles sont masquées) comme au bout de la liste.
            ZStack {
                if single != nil {
                    Picker("Vue", selection: Binding(get: { tab }, set: { model.detailTab = $0 })) {
                        Text("Fiche").tag(DetailTab.fiche)
                        Text("Transcript").tag(DetailTab.transcript)
                        // Sans le nombre : la ligne de la liste et l'onglet le donnent, et la fiche reste étroite.
                        if match != nil { Text("Correspondances").tag(DetailTab.correspondances) }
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
            // Hauteur de la ligne de recherche de la liste (10 + 28 + 10) : les boutons des deux zones sur une ligne.
            .frame(height: 48)
            Rectangle().fill(theme.line).frame(height: 1)
            Group {
                if sel.count > 1 {
                    MultiSelectionView(sessions: sel)
                } else if let s = single {
                    switch tab {
                    case .fiche: SessionCard(sessionID: s.id).id(s.id)
                    case .transcript: TranscriptView(sessionID: s.id).id(s.id)
                    case .correspondances:
                        if let match { MatchesView(sessionID: s.id, match: match).id(s.id) }
                    }
                } else {
                    EmptyState(symbol: "sidebar.squares.right", title: "Aucune session choisie",
                               message: "Choisir une session dans la liste : ↑↓ puis Entrée pour aller à son onglet.") { EmptyView() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.bg)
    }
}

/// Chargement de la fiche : ne lit que la base, donc instantané, même pour une session archivée.
@MainActor
final class DetailLoader: ObservableObject {
    @Published var detail: SessionDetail?
    @Published var missing = false
    func load(_ model: AppModel, _ id: String) {
        guard let db = model.openDB() else { return }
        Task {
            let d = try? await db.read { try Queries.detail($0, id: id) }
            self.detail = d
            self.missing = d == nil
        }
    }
}

struct SessionCard: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @StateObject private var loader = DetailLoader()
    @StateObject private var analysis = AnalysisLoader()
    @StateObject private var dest = DestLoader()
    let sessionID: String

    var body: some View {
        ScrollView {
            if let d = loader.detail {
                let s = model.session(sessionID) ?? d.summary
                VStack(alignment: .leading, spacing: 18) {
                    header(s, d)
                    SessionActionBar(session: s, destStates: dest.states)
                    LimitBanner(session: s)
                    if let t = d.tasks { tasksSection(t) }
                    JournalSection(sessionID: sessionID, detail: d, runs: analysis.runs, failure: analysis.failures["journal"])
                    if !d.openPoints.isEmpty || !d.texts.isEmpty { PointsSection(sessionID: sessionID, points: d.openPoints) }
                    AnalysesSection(sessionID: sessionID, analyses: analysis.analyses, runs: analysis.runs, failures: analysis.failures)
                    DestinationsSection(loader: dest, sessionID: sessionID)
                    copiesSection(d)
                    if s.pid != nil { processSection(s) }
                    if let note = d.sleepNote, s.state == .endormie {
                        VStack(alignment: .leading, spacing: 6) {
                            SectionHeader(text: "Endormie")
                            Text("\(Format.date(s.sleptAt)) · \(note)").font(Typo.secondary).foregroundStyle(theme.muted)
                        }
                    }
                    if !d.files.isEmpty { filesSection(d) }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if loader.missing {
                EmptyState(symbol: "questionmark.folder", title: "Session introuvable", message: "Elle a peut-être été supprimée.") { EmptyView() }
            } else {
                ProgressView().padding(40)
            }
        }
        .onAppear { loader.load(model, sessionID); analysis.load(model, sessionID); dest.load(model, sessionID) }
        .onChange(of: model.lastDataAt) { _, _ in loader.load(model, sessionID); analysis.load(model, sessionID); dest.load(model, sessionID) }
    }

    func header(_ s: SessionSummary, _ d: SessionDetail) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                SessionStateIcon(state: s.state, lastMessageAt: s.lastMessageAt, waitingFor: s.waitingFor, statusSince: s.statusSince)
                SessionNameField(session: s, proposal: d.texts.first { $0.field == "titre" })
            }
            HStack(spacing: 8) {
                // Le nom de Claude Code est le cas normal : seuls les replis sont signalés.
                if s.titleOrigin != .claude { Chip(text: originLabel(s.titleOrigin)).help(originHelp(s.titleOrigin)) }
                // Une session qui attend le dit à la place de « Vivante » : c'est ce qui appelle un geste.
                if s.state.isLive, let w = s.waitingFor {
                    Text(Waiting.label(w, since: s.statusSince)).font(Typo.secondary.weight(.semibold)).foregroundStyle(theme.warn)
                } else {
                    Text(SessionStateIcon.label(s.state, lastMessageAt: s.lastMessageAt)).font(Typo.secondary).foregroundStyle(theme.muted)
                }
                if s.pinned { Label("épinglée", systemImage: "pin.fill").font(Typo.secondary).foregroundStyle(theme.muted) }
            }
            HStack(spacing: 10) {
                Text(Format.path(s.project)).font(Typo.mono).foregroundStyle(theme.muted).lineLimit(1).truncationMode(.head)
                    .help(s.project ?? "").textSelection(.enabled)
                if let b = s.gitBranch { Label(b, systemImage: "arrow.triangle.branch").font(Typo.mono).foregroundStyle(theme.muted) }
            }
            Text("\(s.messageCount) messages · \(d.toolCallCount) appels d'outils · \(Format.date(s.startedAt)) → \(Format.date(s.lastMessageAt))")
                .font(Typo.secondary).foregroundStyle(theme.muted)
        }
    }

    func originLabel(_ o: TextOrigin) -> String {
        switch o {
        case .utilisateur: return "pas encore dans Claude Code"
        case .genere: return "titre proposé par l'app"
        case .claude: return "nom Claude Code"
        case .premierPrompt: return "premier prompt"
        case .aucun: return "sans titre"
        }
    }

    func originHelp(_ o: TextOrigin) -> String {
        switch o {
        case .utilisateur: return "Renommée dans l'app pendant qu'elle tournait : le nom sera écrit dans Claude Code à son arrêt."
        case .genere: return "Claude Code n'a pas encore nommé cette session : l'app affiche le titre écrit par le moteur LLM."
        case .claude: return "Nom donné par Claude Code (/rename, -n, un hook ou son titre automatique)."
        case .premierPrompt: return "Ni Claude Code ni le moteur LLM n'ont nommé cette session : l'app affiche le début du premier prompt."
        case .aucun: return "Aucun nom ni prompt pour cette session."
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
                Text("\(d.subagents.count) sous-agent\(d.subagents.count > 1 ? "s" : "") · \(d.subagents.map(\.messageCount).reduce(0, +)) messages")
                    .font(Typo.secondary).foregroundStyle(theme.muted)
            }
        }
    }

    func processSection(_ s: SessionSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(text: "Processus")
            FlowLayout(spacing: 14, lineSpacing: 4) {
                Text("pid \(s.pid.map(String.init) ?? "—")").font(Typo.mono)
                Text(s.tty ?? "sans terminal").font(Typo.mono)
                Text(s.itermTab.map { "fenêtre \(s.itermWindow ?? 0) · onglet \($0)" } ?? "onglet inconnu").font(Typo.mono)
                Text("mémoire \(Format.bytes(s.rssBytes))").font(Typo.mono)
                    .help("Empreinte mémoire de la session et de ses processus enfants (serveurs MCP…), comme le Moniteur d'activité")
                if let w = s.waitingFor {
                    Text(Waiting.label(w, since: s.statusSince)).font(Typo.secondary).foregroundStyle(theme.warn)
                } else {
                    Text(s.liveStatus == "busy" ? "occupée" : "au repos").font(Typo.secondary)
                }
                if s.hook?.backgroundWork == true {
                    Text("Tâches de fond en cours").font(Typo.secondary)
                }
                if s.isUnread { Text("Tour fini, pas encore revu").font(Typo.secondary) }
            }
            .foregroundStyle(theme.muted)
        }
    }

    /// Liste de tâches native de la session : « 3/7 faites, en cours : X », puis chaque tâche.
    func tasksSection(_ t: TaskListSummary) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(t.items) { i in
                    HStack(spacing: 8) {
                        Image(systemName: i.status == .completed ? "checkmark.circle.fill" : i.status == .inProgress ? "circle.dotted.circle" : "circle")
                            .font(.system(size: 11))
                            .foregroundStyle(i.status == .completed ? theme.ok : i.status == .inProgress ? theme.accent : theme.muted)
                            .accessibilityLabel(i.status == .completed ? L("faite") : i.status == .inProgress ? L("en cours") : L("à faire"))
                        Text(i.subject).font(Typo.secondary).foregroundStyle(i.status == .completed ? theme.muted : theme.text)
                            .lineLimit(2).textSelection(.enabled)
                    }
                }
            }
            .padding(.top, 4)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                SectionHeader(text: "Tâches")
                Text(TaskSummaryText.line(t)).font(Typo.secondary).foregroundStyle(theme.text)
            }
        }
    }

    func filesSection(_ d: SessionDetail) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(d.files.prefix(200), id: \.path) { f in
                    HStack(spacing: 8) {
                        Text(f.op).font(Typo.monoSmall).foregroundStyle(theme.muted).frame(width: 90, alignment: .leading)
                        Text("×\(f.count)").font(Typo.monoSmall).foregroundStyle(theme.muted).frame(width: 36, alignment: .trailing)
                        Text(f.path).font(Typo.monoSmall).foregroundStyle(theme.text).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    }
                }
            }
            .padding(.top, 4)
        } label: {
            SectionHeader(text: "Fichiers touchés (\(d.files.count))")
        }
    }
}

/// Actions selon l'état (document UX §4.2) ; les mêmes commandes que le CLI. Libellés avec symbole ; si le
/// panneau est trop étroit, les symboles seuls (libellé en bulle d'aide et pour VoiceOver).
struct SessionActionBar: View {
    @EnvironmentObject var model: AppModel
    let session: SessionSummary
    var destStates: [DestState] = []

    var body: some View {
        // Tout en libellés, puis le bouton principal seul avec son libellé, puis tout en icônes.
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
            switch s.state {
            case .vivante, .inactive:
                Button { model.open(s) } label: { ActionLabel(title: "Aller à l'onglet", symbol: "arrow.up.forward.app", compact: primaryCompact) }
                    .themedButton(primary: true).keyboardShortcut(.defaultAction)
                Button { model.sleep([s]) } label: { ActionLabel(title: "Endormir", symbol: "moon.zzz", compact: compact) }
                    .themedButton().disabled(s.pinned)
                pinButton(s, compact: compact)
            case .endormie:
                Button { model.wake([s]) } label: { ActionLabel(title: "Réveiller", symbol: "sunrise", compact: primaryCompact) }
                    .themedButton(primary: true).keyboardShortcut(.defaultAction)
                Button { model.copyResumeCommand(s) } label: { ActionLabel(title: "Copier la commande", symbol: "doc.on.doc", compact: compact) }
                    .themedButton()
                pinButton(s, compact: compact)
            case .arretee:
                Button { model.open(s) } label: { ActionLabel(title: "Reprendre", symbol: "play", compact: primaryCompact) }
                    .themedButton(primary: true).keyboardShortcut(.defaultAction)
                Button { model.copyResumeCommand(s) } label: { ActionLabel(title: "Copier la commande", symbol: "doc.on.doc", compact: compact) }
                    .themedButton()
                pinButton(s, compact: compact)
            case .archivee:
                Label("Transcript archivé : plus reprenable", systemImage: "archivebox").font(Typo.secondary).lineLimit(1)
            }
            RetrospectiveButton(sessionID: s.id, compact: compact)
            Menu {
                if model.multiProfile && !s.state.isLive {
                    Menu("Déplacer vers…") {
                        ForEach(model.enabledProfiles.filter { !s.profiles.contains($0.displayLabel) }, id: \.id) { p in
                            Button(p.displayLabel) { model.move([s], to: p) }
                        }
                    }
                }
                SendToMenu(states: destStates, sessionID: s.id)
                if model.busInfos.contains(where: { $0.bus.hasPrefix("espace-") }), s.state != .archivee {
                    Button("Envoyer à un collègue…") { model.sendTarget = SendTarget(id: s.id) }
                }
                if s.state.isLive { Button("Copier la commande") { model.copyResumeCommand(s) } }
                Button("Copier l'ID") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s.id, forType: .string) }
                Divider()
                Button(s.state == .archivee ? "Supprimer de la base…" : "Supprimer…", role: .destructive) { model.confirmDelete = [s.id] }
                    .disabled(s.state.isLive)
            } label: { ActionLabel(title: "Plus", symbol: "ellipsis.circle", compact: compact) }
            .menuStyle(.borderlessButton).fixedSize()
            .accessibilityLabel("Autres actions")
            Spacer(minLength: 0)
        }
    }

    func pinButton(_ s: SessionSummary, compact: Bool) -> some View {
        Button { model.setPinned([s], !s.pinned) } label: {
            ActionLabel(title: s.pinned ? "Retirer l'épingle" : "Épingler", symbol: s.pinned ? "pin.slash" : "pin", compact: compact)
        }
        .themedButton()
    }
}

/// Sélection multiple : « N sessions sélectionnées » avec les actions groupées.
struct MultiSelectionView: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let sessions: [SessionSummary]

    var body: some View {
        let live = sessions.filter { $0.state.isLive }
        let asleep = sessions.filter { $0.state == .endormie }
        let ram = live.compactMap(\.rssBytes).reduce(0, +)
        VStack(alignment: .leading, spacing: 14) {
            Text("\(sessions.count) sessions sélectionnées").font(Typo.viewTitle).foregroundStyle(theme.text)
            Text("\(live.count) vivantes (\(Format.bytes(ram))) · \(asleep.count) endormies · \(sessions.filter(\.pinned).count) épinglées")
                .font(Typo.secondary).foregroundStyle(theme.muted)
            FlowLayout(spacing: 8) {
                Button("Endormir (\(live.filter { !$0.pinned }.count))") { model.sleep(sessions) }.themedButton(primary: true)
                    .disabled(live.isEmpty)
                Button("Réveiller (\(asleep.count))") { model.wake(sessions) }.themedButton().disabled(asleep.isEmpty)
                Button("Épingler") { model.setPinned(sessions, true) }.themedButton()
                Button(model.isBusy("rapport", sessions.map(\.id)) ? "Rapport en cours…" : "Rapport sur la sélection") { model.report(sessions) }
                    .themedButton()
                    .disabled(!model.llmConfigured || model.isBusy("rapport", sessions.map(\.id)))
                    .help(model.llmConfigured ? "Bilan des sessions choisies (rapport multi-sessions)" : "Aucun fournisseur réglé")
                Button("Chercher les doublons") { model.duplicatesScope = sessions.map(\.id); model.showDuplicates = true }
                    .themedButton().disabled(!model.llmConfigured)
                if model.multiProfile {
                    Menu("Déplacer vers…") {
                        ForEach(model.enabledProfiles, id: \.id) { p in Button(p.displayLabel) { model.move(sessions, to: p) } }
                    }
                    .fixedSize()
                    .disabled(!live.isEmpty)
                }
            }
            .disabled(!model.daemonConnected)
            Rectangle().fill(theme.line).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(sessions) { s in
                        HStack(spacing: 8) {
                            SessionStateIcon(state: s.state, lastMessageAt: s.lastMessageAt, waitingFor: s.waitingFor, statusSince: s.statusSince)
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
