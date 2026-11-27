import AgtCore
import SwiftUI

/// Sessions › liste (document UX §4.1) : tableau dense et triable, sous-agents repliés sous leur mère.
struct SessionsList: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @AppStorage("density") private var density = "compacte"
    @SceneStorage("sessionColumns") private var columns = TableColumnCustomization<ListRow>()
    @State private var sortOrder = [KeyPathComparator(\ListRow.lastActivity, order: .reverse)]
    /// Tri choisi pendant la recherche : il s'applique aussi aux sessions trouvées par leur contenu, qui sinon
    /// restent dans l'ordre de pertinence.
    @State private var searchSorted = false
    @FocusState private var filterFocused: Bool

    var rowHeight: CGFloat { density == "confortable" ? 44 : 28 }

    /// Recherche : celles trouvées par leur nom d'abord, triées comme la liste ; celles trouvées par leur contenu
    /// ensuite, par pertinence tant qu'aucun tri n'a été choisi pendant la recherche.
    var sortedRows: [ListRow] {
        let rows = model.rows
        guard model.isSearching else { return rows.sorted(using: sortOrder) }
        let names = rows.filter(\.byName).sorted(using: sortOrder)
        let content = rows.filter { !$0.byName }
        return names + (searchSorted ? content.sorted(using: sortOrder) : content)
    }

    var body: some View {
        VStack(spacing: 0) {
            let rows = sortedRows
            filterBar(rows)
            if model.sessions.isEmpty {
                emptyList
            } else if model.isSearching && model.searchLayout == .modele && model.searchKind.includesContent {
                ModelSearchList()
            } else if model.isSearching && model.searchLayout == .extraits && model.searchKind.includesContent {
                ExcerptsList(rows: rows)
            } else if model.isSearching && rows.isEmpty {
                SearchEmptyState()
            } else {
                table(rows)
            }
        }
        .background(theme.bg)
        .onChange(of: model.focusFilterToken) { _, _ in filterFocused = true }
        .onChange(of: model.filterText) { old, t in
            if t.trimmingCharacters(in: .whitespaces).isEmpty { searchSorted = false }
            if old.trimmingCharacters(in: .whitespaces) != t.trimmingCharacters(in: .whitespaces) {
                model.searchTextEdited()
                model.runSearch()
            }
        }
        .onChange(of: model.searchKind) { _, _ in model.runSearch() }
        .onChange(of: model.searchPeriod) { _, _ in model.runSearch() }
        .onChange(of: model.searchProject) { _, _ in model.runSearch() }
        .onChange(of: model.searchIncludeArchived) { _, _ in model.runSearch() }
        .onChange(of: model.searchLayout) { _, _ in model.runSearch() }
        .onChange(of: model.scopedProfile) { _, _ in if model.isSearching { model.runSearch() } }
        // Les sessions trouvées par leur contenu arrivent après la frappe : sans session choisie, la première.
        .onChange(of: model.contentMatches?.query) { _, _ in if model.isSearching { followFilter() } }
        // Filtre d'état changé, ou session passée dans un autre état : la fiche ne montre pas une ligne absente.
        .onChange(of: Set(model.rows.map(\.id))) { _, visible in dropHidden(visible) }
        .onChange(of: sortOrder) { _, _ in if model.isSearching { searchSorted = true } }
        .task { try? await Task.sleep(for: .milliseconds(120)); filterFocused = true }
        .onAppear { model.refreshIdleCandidates() }
    }

    func filterBar(_ rows: [ListRow]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(theme.muted).accessibilityHidden(true)
                    TextField("Chercher dans les noms, projets et contenus…", text: $model.filterText)
                        .textFieldStyle(.plain)
                        .font(Typo.body)
                        .foregroundStyle(theme.text)
                        .focused($filterFocused)
                        .accessibilityLabel("Chercher dans les sessions")
                        // Échap arrête d'abord une recherche par le modèle en cours, puis efface le champ.
                        .onExitCommand { if model.modelRunning { model.stopModelSearch() } else { model.filterText = "" } }
                        .onKeyPress(.downArrow) { moveSelection(1); return .handled }
                        .onKeyPress(.upArrow) { moveSelection(-1); return .handled }
                        .onSubmit {
                            // Présentation Modèle : Entrée pose la question, au lieu d'ouvrir la session choisie.
                            if model.searchLayout == .modele && model.searchKind.includesContent { model.runModelSearch(); return }
                            followFilter()
                            model.primaryAction(model.selection)
                        }
                        .onChange(of: model.filterText) { _, t in if !t.isEmpty { followFilter() } }
                    if !model.filterText.isEmpty {
                        Button { model.filterText = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(theme.muted).accessibilityLabel("Effacer la recherche")
                            .help("Effacer la recherche (Échap)")
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(theme.panel))
                // Portée par profil : à côté du champ, parce qu'elle vaut pour la liste comme pour la recherche.
                if model.multiProfile { ProfileScopePicker() }
            }
            // Zones repliées : le bouton qui les rouvre se met au bord de la liste, qui ne se replie jamais.
            .modifier(ReopenPaneButtons())
            if model.isSearching {
                SearchFilterBar(rows: rows)
            } else {
                stateBar
            }
        }
        .padding(10)
    }

    /// État, épingle et actions sur la liste. Liste étroite (voir `SearchFilterBar`) : les actions passent sous l'état,
    /// puis l'état devient un menu, au lieu de déborder de la liste des deux côtés.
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
        Picker("État", selection: $model.scope) {
            Text("Vivantes \(model.count(.live))").tag(SessionFilter.Scope.live)
            Text("Endormies \(model.count(.asleep))").tag(SessionFilter.Scope.asleep)
            Text("Archivées \(model.count(.archived))").tag(SessionFilter.Scope.archived)
            Text("Toutes \(model.count(.all))").tag(SessionFilter.Scope.all)
        }
        .labelsHidden()
        .fixedSize()
        .help("État des sessions affichées. Un texte tapé cherche dans tous les états.")
    }

    var pinnedToggle: some View {
        Toggle(isOn: $model.pinnedOnly) { Label("Épinglées", systemImage: "pin") }
            .toggleStyle(.button)
            .accessibilityLabel("Épinglées seulement")
    }

    /// Actions sur la liste : ici plutôt que dans la barre d'outils, au milieu des boutons de zones.
    @ViewBuilder var listActions: some View {
        Button { model.duplicatesScope = []; model.showDuplicates = true } label: {
            Label("Doublons", systemImage: "square.on.square")
        }
        .themedButton()
        .help(model.llmConfigured ? "Chercher les sujets éclatés sur plusieurs sessions" : "Chercher les doublons : aucun fournisseur LLM réglé")
        .disabled(!model.daemonConnected)
        let idle = model.liveIdleCandidates.count
        if idle > 0 {
            Button("Endormir les inactives (\(idle))") { model.sleepIdle() }
                .themedButton()
                .help("Sessions vivantes au repos depuis plus que le seuil d'hibernation, hors épinglées")
        }
    }

    @ViewBuilder var emptyList: some View {
        if let i = model.status?.ingest, i.running {
            EmptyState(symbol: "tray.and.arrow.down", title: "Indexation en cours",
                       message: "\(i.files_done) transcripts sur \(i.files_total) lus. La liste se remplit au fil de l'eau.") {
                ProgressView(value: Double(i.files_done), total: Double(max(i.files_total, 1))).frame(width: 240)
            }
        } else if !model.daemonConnected && model.openDB() == nil {
            EmptyState(symbol: "bolt.horizontal.circle", title: "Le démon ne répond pas",
                       message: "Aucune donnée indexée pour l'instant. Le démon lit les transcripts de Claude Code dès qu'il tourne.") {
                Button("Relancer le démon") { model.restartDaemon() }.themedButton(primary: true)
            }
        } else {
            EmptyState(symbol: "rectangle.stack", title: "Aucune session",
                       message: "Aucun transcript de Claude Code trouvé dans les profils activés. Réglages › Profils pour en activer d'autres.") {
                SettingsLink { Text("Ouvrir les réglages") }.themedButton()
            }
        }
    }

    func table(_ rows: [ListRow]) -> some View {
        Table(of: ListRow.self, selection: $model.selection, sortOrder: $sortOrder, columnCustomization: $columns) {
            TableColumn("État") { (r: ListRow) in
                if r.isSubagent {
                    Image(systemName: "arrow.turn.down.right").cellForeground().accessibilityLabel("Sous-agent")
                } else {
                    SessionStateIcon(state: r.session.state, lastMessageAt: r.session.lastMessageAt, waitingFor: r.session.waitingFor, statusSince: r.session.statusSince)
                }
            }
            .width(34)
            .customizationID("etat")
            .disabledCustomizationBehavior(.visibility)

            TableColumn("Titre", value: \ListRow.title) { (r: ListRow) in
                titleCell(r)
            }
            .width(min: 200, ideal: 280)
            .customizationID("titre")
            .disabledCustomizationBehavior(.visibility)

            TableColumn("Modèle", value: \ListRow.model) { (r: ListRow) in ModelChip(model: r.model) }
                .width(min: 50, ideal: 70)
                .customizationID("modele")

            TableColumn("Dernière activité", value: \ListRow.lastActivity) { (r: ListRow) in
                // Une session qui attend dit depuis quand : c'est ce temps-là qui compte, pas celui du dernier message.
                if !r.isSubagent, r.session.state.isLive, r.session.isWaiting {
                    Text(Waiting.short(since: r.session.statusSince)).font(Typo.numbers.weight(.medium)).cellForeground(tone: .warn).lineLimit(1)
                        .help(Waiting.label(r.session.waitingFor ?? "", since: r.session.statusSince))
                } else {
                    Text(Format.ago(r.lastActivity)).font(Typo.numbers).cellForeground().lineLimit(1)
                }
            }
            .width(min: 90, ideal: 120)
            .customizationID("activite")

            TableColumn("Projet", value: \ListRow.project) { (r: ListRow) in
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

            TableColumn("Mémoire", value: \ListRow.ram) { (r: ListRow) in
                Text(r.ram > 0 ? Format.bytes(r.ram) : "").font(Typo.mono).cellForeground()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 60, ideal: 80)
            .customizationID("ram")

            TableColumn("Profils") { (r: ListRow) in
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
        // ⌘C sur la liste : commande de reprise (dans les champs de texte, ⌘C reste le copier habituel).
        .onCopyCommand {
            if let s = model.selectedSessions.first, model.selectedSessions.count == 1, s.state.isResumable { model.copyResumeCommand(s) }
            return []
        }
        .accessibilityLabel("Sessions")
    }

    /// La sélection suit le filtre : une session masquée par le texte tapé ne reste pas affichée dans la fiche
    /// (ni visée par Entrée) ; la première ligne visible la remplace.
    func followFilter() {
        let visible = Set(sortedRows.map(\.id))
        let kept = model.selection.filter { visible.contains(String($0.split(separator: "/").first ?? "")) }
        if kept.isEmpty { model.selection = sortedRows.first.map { [$0.id] } ?? [] }
        else if kept.count != model.selection.count { model.selection = kept }
    }

    /// Hors recherche, une session sortie de la liste quitte la sélection sans qu'une autre la remplace : la fiche
    /// d'une session qu'aucune ligne ne montre en surbrillance laissait croire qu'elle était choisie (capture du 25/11,
    /// filtre « Live » et fiche d'une session arrêtée). Liste encore vide au chargement : rien n'est retiré.
    func dropHidden(_ visible: Set<String>) {
        guard !model.sessions.isEmpty, !model.selection.isEmpty else { return }
        if model.isSearching { followFilter(); return }
        let kept = model.selection.filter { visible.contains(String($0.split(separator: "/").first ?? "")) }
        if kept.count != model.selection.count { model.selection = kept }
    }

    func titleCell(_ r: ListRow) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            titleLine(r)
            // Recherche : le meilleur message trouvé, termes en gras, et combien d'autres.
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
                // Description donnée au lancement quand elle est connue, sinon l'identifiant de l'agent.
                if let d = r.subagent?.description {
                    Text(d).font(Typo.body).cellForeground(primary: true).lineLimit(1)
                } else {
                    Text(r.subagent?.id ?? "").font(Typo.monoSmall).cellForeground().lineLimit(1)
                }
            } else {
                if let p = OwnerPrefix.split(r.title) {
                    // Le préfixe de propriétaire reste dans le nom, en retrait : les noms se lisent par leur sujet.
                    HStack(spacing: 0) {
                        Text(p.prefix).font(Typo.body).cellForeground(faint: true).fixedSize()
                        Text(p.rest).font(Typo.body).cellForeground(primary: true)
                    }
                    .lineLimit(1)
                } else {
                    Text(r.title).font(Typo.body).cellForeground(primary: true).lineLimit(1)
                }
                if let n = r.children?.count, n > 0 {
                    Text("(\(n))").font(Typo.mono).cellForeground(faint: true).help(n > 1 ? "\(n) sous-agents" : "1 sous-agent")
                }
                if r.session.pinned { Image(systemName: "pin.fill").font(.system(size: 9)).cellForeground().accessibilityLabel("épinglée") }
                // Hooks de Claude Code : tour fini pas encore vu.
                if r.session.isUnread {
                    Circle().fill(Color.accentColor).frame(width: 7, height: 7)
                        .help("Tour fini, onglet pas encore revu").accessibilityLabel("non lue")
                }
            }
        }
    }

    /// Lecture VoiceOver d'une ligne : titre, état, projet, dernière activité, RAM.
    func rowLabel(_ r: ListRow) -> String {
        if let a = r.subagent {
            return "Sous-agent \(a.type ?? "")\(a.description.map { ", \($0)" } ?? ""), \(a.messageCount) messages, modèle \(a.model ?? "inconnu")"
        }
        let s = r.session
        var parts = [s.title, SessionStateIcon.label(s.state, lastMessageAt: s.lastMessageAt)]
        if let p = s.project { parts.append(L(format: "projet %@", (p as NSString).lastPathComponent)) }
        parts.append(L(format: "dernière activité %@", Format.ago(s.lastMessageAt)))
        if let ram = s.rssBytes, ram > 0 { parts.append(L(format: "mémoire %@", Format.bytes(ram))) }
        if s.pinned { parts.append(L("épinglée")) }
        if s.isUnread { parts.append(L("non lue")) }
        if let n = r.children?.count, n > 0 { parts.append(n > 1 ? L(format: "%lld sous-agents", n) : L("1 sous-agent")) }
        if let m = r.match {
            parts.append(m.count == 1 ? L("1 message trouvé") : L(format: "%lld messages trouvés", m.count))
            parts.append(SearchText.plain(m.snippet))
        }
        return parts.joined(separator: ", ")
    }

    /// ↑↓ depuis le champ de filtre : déplace la sélection sans quitter le champ (P1).
    func moveSelection(_ delta: Int) {
        let ids = sortedRows.map(\.id)
        guard !ids.isEmpty else { return }
        let current = model.selection.first.flatMap { ids.firstIndex(of: $0) }
        let next = current.map { min(max($0 + delta, 0), ids.count - 1) } ?? (delta > 0 ? 0 : ids.count - 1)
        model.selection = [ids[next]]
    }
}

/// Sessions bloquées sur toi (permission, question), au-dessus du filtre : le geste qui débloque une session passe
/// avant la liste. Une ligne par session, la plus ancienne attente d'abord ; un clic montre sa fiche, le bouton
/// amène son onglet.
struct WaitingStrip: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let sessions: [SessionSummary]
    static let shown = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill").foregroundStyle(theme.warn).accessibilityHidden(true)
                Text(sessions.count == 1 ? "1 session attend ta réponse" : "\(sessions.count) sessions attendent ta réponse")
                    .font(Typo.body.weight(.semibold)).foregroundStyle(theme.text)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Text("⇧⌘J : la suivante").font(Typo.secondary).foregroundStyle(theme.muted)
                    .help("Session › Session suivante qui attend")
            }
            ForEach(sessions.prefix(Self.shown)) { s in
                HStack(spacing: 10) {
                    Button { model.selection = [s.id]; model.detailTab = .fiche } label: {
                        HStack(spacing: 8) {
                            Text(s.title).font(Typo.body).foregroundStyle(theme.text).lineLimit(1)
                            Text(Waiting.label(s.waitingFor ?? "", since: s.statusSince)).font(Typo.secondary)
                                .foregroundStyle(theme.warn).lineLimit(1).layoutPriority(-1)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Montrer sa fiche")
                    Button { model.open(s) } label: { ActionLabel(title: "Aller à l'onglet", symbol: "arrow.up.forward.app") }
                        .themedButton(primary: s.id == sessions.first?.id)
                        .disabled(!model.daemonConnected)
                }
                .accessibilityElement(children: .combine)
            }
            if sessions.count > Self.shown {
                Text("et \(sessions.count - Self.shown) autres, signalées par une main dans la liste")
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

/// Menu contextuel d'une ou plusieurs lignes : les actions de la fiche (§4.2), plus Copier l'ID et le Finder.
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
            if s.state.isLive { Button("Aller à l'onglet") { model.open(s) } }
            if s.state == .endormie { Button("Réveiller") { model.wake([s]) } }
            if s.state == .arretee { Button("Reprendre dans un nouvel onglet") { model.open(s) } }
            if s.state.isLive { Button("Endormir") { model.sleep([s]) } }
            Button(s.pinned ? "Retirer l'épingle" : "Épingler") { model.setPinned([s], !s.pinned) }
            if s.state.isResumable { Button("Copier la commande de reprise") { model.copyResumeCommand(s) } }
            Button("Demander à cette session…") { model.askSession(s) }.disabled(s.state == .archivee)
            autoReplyMenu(s)
            if model.teamEnabled {
                let discreet = model.teamDiscreet.contains(s.id)
                Button { model.setDiscreet(s, !discreet) } label: {
                    if discreet { Label("Discrète pour l'équipe", systemImage: "checkmark") } else { Text("Discrète pour l'équipe") }
                }
                .disabled(s.state == .archivee)
            }
            Divider()
            moveMenu(l)
            Button("Copier l'ID") {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s.id, forType: .string)
            }
            if s.state != .archivee { Button("Afficher le transcript dans le Finder") { model.revealTranscript(s) } }
            Divider()
            Button("Supprimer…", role: .destructive) { model.confirmDelete = [s.id] }.disabled(s.state.isLive)
        } else if !l.isEmpty {
            Button("Endormir (\(l.filter { $0.state.isLive }.count))") { model.sleep(l) }
            Button("Réveiller (\(l.filter { $0.state == .endormie }.count))") { model.wake(l) }
            Button("Épingler") { model.setPinned(l, true) }
            Button("Retirer l'épingle") { model.setPinned(l, false) }
            Divider()
            Button("Ouvrir une salle…") { model.proposeRoom(l) }
                .disabled(l.filter { $0.state.isLive || $0.state.isResumable }.count < 2)
            Divider()
            moveMenu(l)
        }
    }

    /// Réponses automatiques aux messages du bus reçus sur les fils de cette session.
    @ViewBuilder func autoReplyMenu(_ s: SessionSummary) -> some View {
        let current = model.busAutoModes[s.id] ?? .off
        Menu("Réponses du bus") {
            ForEach(BusAutoReply.Mode.allCases, id: \.self) { m in
                Button { model.setAutoReply(s, m) } label: {
                    if m == current { Label(Self.autoReplyLabel(m), systemImage: "checkmark") } else { Text(Self.autoReplyLabel(m)) }
                }
            }
        }
        .disabled(s.state == .archivee)
    }

    static func autoReplyLabel(_ m: BusAutoReply.Mode) -> String {
        switch m {
        case .off: return "Désactivées"
        case .draft: return "En brouillon, à relire"
        case .direct: return "Directes (session de garde)…"
        }
    }

    @ViewBuilder func moveMenu(_ l: [SessionSummary]) -> some View {
        if model.multiProfile {
            Menu("Déplacer vers…") {
                ForEach(model.enabledProfiles, id: \.id) { p in
                    Button(p.displayLabel) { model.move(l, to: p) }
                }
            }
            .disabled(l.contains { $0.state.isLive })
        }
    }
}

/// Portée par profil de la liste des sessions : tous, ou un seul. Un choix unique plutôt qu'une bascule par profil :
/// on clique le profil qu'on veut voir, et l'état se lit d'un coup d'œil. Au-delà de trois profils, un menu.
struct ProfileScopePicker: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let labels = model.enabledProfiles.map(\.displayLabel)
        let compact = labels.count <= 3
        let picker = Picker("Profil", selection: Binding(get: { model.scopedProfile }, set: { model.profileScope = $0 })) {
            Text(compact ? "Tous" : "Tous les profils").tag(String?.none)
            ForEach(labels, id: \.self) { Text(verbatim: $0).tag(String?.some($0)) }
        }
        .labelsHidden()
        .fixedSize()
        .help("Profil dont les sessions sont affichées, recherche comprise")
        if compact { picker.pickerStyle(.segmented) } else { picker.pickerStyle(.menu) }
    }
}

/// À droite du champ de recherche : rouvre la fiche repliée, et les infos session quand la fiche, qui porterait
/// sinon leur bouton, est repliée aussi.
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
