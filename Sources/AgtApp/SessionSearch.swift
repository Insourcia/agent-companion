import AgtCore
import AgtLLM
import GRDB
import SwiftUI

/// Recherche dans la liste des sessions (document UX §4.5, fusionné avec §4.1) : un seul champ, en tête de la
/// liste. Les sessions trouvées par leur nom passent en tête, tout de suite ; celles trouvées par leur contenu
/// (index plein texte) arrivent dessous, par pertinence. La première ligne ne bouge donc pas quand le contenu
/// arrive : trois lettres puis Entrée (P1) marchent comme avant.

/// Où chercher. « Noms » est l'ancien filtre de la liste ; les trois derniers ne cherchent que dans le contenu.
enum SearchKind: String, CaseIterable, Hashable {
    case partout, noms, prompt, reponse, outil
    var includesNames: Bool { self == .partout || self == .noms }
    var includesContent: Bool { self != .noms }
    /// Types de messages de l'index ; nil : tous.
    var kinds: [String]? {
        switch self { case .prompt: ["prompt"]; case .reponse: ["reponse"]; case .outil: ["outil"]; default: nil }
    }
}

enum SearchPeriod: String, CaseIterable, Hashable {
    case tout, h24, j7, j30
    var since: Int64? {
        let day: Int64 = 86_400_000
        switch self {
        case .tout: return nil
        case .h24: return nowMs() - day
        case .j7: return nowMs() - 7 * day
        case .j30: return nowMs() - 30 * day
        }
    }
}

/// Résultats en tableau de sessions, en extraits groupés par session (l'ancienne page Recherche), ou triés par le
/// modèle à partir d'une question en langage naturel (`agco search --nl`).
enum SearchLayout: String, Hashable { case sessions, extraits, modele }

extension AppModel {
    var searchText: String { filterText.trimmingCharacters(in: .whitespaces) }
    var isSearching: Bool { !searchText.isEmpty }

    /// Lignes d'une recherche : par le nom d'abord, puis par le contenu, dans l'ordre de pertinence.
    /// Les filtres de la recherche s'appliquent aux deux ; l'état et l'épingle de la liste, à aucune.
    var searchRows: [ListRow] {
        let t = searchText
        let project = searchProject.trimmingCharacters(in: .whitespaces)
        let since = searchPeriod.since
        let content = searchKind.includesContent ? contentMatches : nil
        let byID = Dictionary((content?.matches ?? []).map { ($0.sessionID, $0) }, uniquingKeysWith: { a, _ in a })
        func kept(_ s: SessionSummary) -> Bool {
            if !searchIncludeArchived && s.state == .archivee { return false }
            return profileVisible(s)
        }
        var out: [ListRow] = []
        var seen = Set<String>()
        if searchKind.includesNames {
            for s in sessions where kept(s) && s.matches(t) {
                if let since, (s.lastMessageAt ?? s.startedAt ?? 0) < since { continue }
                if !project.isEmpty, !(s.project ?? "").localizedCaseInsensitiveContains(project) { continue }
                out.append(listRow(s, match: byID[s.id], byName: true))
                seen.insert(s.id)
            }
        }
        for m in content?.matches ?? [] where !seen.contains(m.sessionID) {
            guard let s = session(m.sessionID), kept(s) else { continue }
            out.append(listRow(s, match: m, byName: false))
        }
        return out
    }

    /// Messages trouvés dans cette session par la recherche en cours.
    func contentMatch(_ id: String) -> SessionMatch? {
        guard isSearching, searchKind.includesContent else { return nil }
        return contentMatches?.matches.first { $0.sessionID == id }
    }

    /// Options de l'index pour la recherche en cours. Un seul profil affiché : il passe dans la requête, pour que
    /// les 200 extraits viennent de lui ; sinon les profils masqués sont écartés après coup.
    var searchOptions: Queries.SearchOptions {
        var o = Queries.SearchOptions()
        o.kinds = searchKind.kinds
        o.since = searchPeriod.since
        let project = searchProject.trimmingCharacters(in: .whitespaces)
        o.project = project.isEmpty ? nil : project
        o.includeArchived = searchIncludeArchived
        o.profile = scopedProfile
        return o
    }

    /// Relance la recherche dans l'index, 150 ms après la dernière frappe ; les correspondances par le nom, elles,
    /// se calculent à chaque frappe sur la liste en mémoire.
    func runSearch() {
        searchTask?.cancel()
        let q = searchText
        guard !q.isEmpty, searchKind.includesContent, let db = openDB() else {
            contentMatches = nil; excerpts = nil; searchError = nil; searchPending = false
            return
        }
        let opts = searchOptions
        let wantExcerpts = searchLayout == .extraits
        searchPending = true
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            do {
                let r = try await db.read { db in
                    (try Queries.searchSessions(db, query: q, options: opts), wantExcerpts ? try Queries.search(db, query: q, options: opts) : nil)
                }
                guard !Task.isCancelled else { return }
                contentMatches = r.0
                excerpts = r.1
                searchError = nil
            } catch {
                guard !Task.isCancelled else { return }
                contentMatches = nil
                excerpts = nil
                searchError = L(format: "Requête invalide : %@", error.localizedDescription)
            }
            searchPending = false
        }
    }

    /// Une phrase de quatre mots ou plus, sans opérateur : elle trouve surtout les sessions où elle a déjà été écrite.
    var searchLooksLikeQuestion: Bool {
        let words = searchText.split(whereSeparator: \.isWhitespace)
        return words.count >= 4 && !searchText.contains("\"") && !words.contains { ["AND", "OR", "NOT"].contains(String($0)) }
    }

    /// Pose la question du champ au modèle (deux appels au moteur LLM, par le démon), avec les filtres de la recherche.
    func runModelSearch() {
        let q = searchText
        guard !q.isEmpty, !modelRunning else { return }
        searchLayout = .modele
        var p: [String: JSONValue] = ["question": .string(q), "trigger": "manuel"]
        let o = searchOptions
        if let s = o.since { p["since"] = .int(s) }
        if let pr = o.project { p["project"] = .string(pr) }
        if let pf = o.profile { p["profile"] = .string(pf) }
        let id = UUID().uuidString
        p["id"] = .string(id)
        modelSearchID = id
        modelQuestion = q
        modelRunning = true
        Task {
            let r = await act("search.nl", p) { m in
                if self.modelSearchID == id { self.errorMessage = m }
            }
            // Arrêtée entre-temps : sa réponse (ou son erreur « arrêtée à la demande ») ne compte plus.
            guard modelSearchID == id else { return }
            modelSearchID = nil
            modelRunning = false
            guard let r else { return }
            do { modelResult = try JSONDecoder().decode(NLSearchResult.self, from: JSONEncoder().encode(r)) } catch {
                errorMessage = L("Réponse de la recherche illisible.")
            }
        }
    }

    /// Texte du champ changé. Une nouvelle recherche repart sur la présentation Sessions, et la réponse du modèle,
    /// qui portait sur l'ancienne question, s'efface (la recherche en cours s'arrête). Tant qu'aucune question n'a
    /// été posée, la présentation Modèle reste : on y tape sa question avant d'appuyer sur Entrée.
    func searchTextEdited() {
        guard let asked = modelQuestion, searchText != asked else { return }
        stopModelSearch()
        modelQuestion = nil
        modelResult = nil
        if searchLayout == .modele { searchLayout = .sessions }
    }

    /// Arrête la recherche par le modèle : le démon tue l'appel en cours et ne lance pas la phase suivante.
    func stopModelSearch() {
        guard let id = modelSearchID else { return }
        modelSearchID = nil
        modelRunning = false
        Task { _ = await act("search.cancel", ["id": .string(id)]) { _ in } }
    }

    /// Montre un message trouvé : la session choisie, son transcript positionné sur ce message (P2).
    func showHit(_ sessionID: String, uuid: String) {
        selection = [sessionID]
        transcriptTarget = (sessionID, uuid)
        detailTab = .transcript
    }
}

enum SearchText {
    static let indexed: LocalizedStringKey =
        "Indexés : prompts, réponses et appels d'outils. Non indexés : réflexion, sorties d'outils, sous-agents, contexte injecté."

    static func kindLabel(_ k: String) -> String {
        switch k { case "prompt": return L("prompt"); case "reponse": return L("réponse"); case "outil": return L("outil"); default: return k }
    }

    /// Extrait de l'index : les termes trouvés sont entre crochets.
    static func highlighted(_ snippet: String, theme: Theme) -> Text {
        var out = Text("")
        var rest = Substring(snippet)
        while let open = rest.firstIndex(of: "[") {
            out = out + Text(String(rest[..<open])).foregroundColor(theme.muted)
            let after = rest[rest.index(after: open)...]
            guard let close = after.firstIndex(of: "]") else { rest = after; break }
            out = out + Text(String(after[..<close])).foregroundColor(theme.text).bold()
            rest = after[after.index(after: close)...]
        }
        return out + Text(String(rest)).foregroundColor(theme.muted)
    }

    /// Même extrait, termes en gras seulement : la couleur suit la ligne du tableau (blanc quand elle est choisie).
    static func bolded(_ snippet: String) -> Text {
        var out = Text("")
        var rest = Substring(snippet)
        while let open = rest.firstIndex(of: "[") {
            out = out + Text(String(rest[..<open]))
            let after = rest[rest.index(after: open)...]
            guard let close = after.firstIndex(of: "]") else { rest = after; break }
            out = out + Text(String(after[..<close])).bold()
            rest = after[after.index(after: close)...]
        }
        return out + Text(String(rest))
    }

    static func plain(_ snippet: String) -> String {
        snippet.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "")
    }
}

/// Filtres d'une recherche, à la place de l'état et de l'épingle tant que le champ n'est pas vide.
///
/// Une fenêtre moins large que ses quatre zones laisse à la liste moins que son minimum (400 pt sur la capture du
/// 25/11). macOS donne à chaque segment la largeur du plus long : « Chercher dans » fait à lui seul 510 pt en
/// français. Les sélecteurs passent donc à la ligne, puis en menus, au lieu d'élargir la barre au-delà de la liste,
/// qui la coupait des deux côtés, champ de recherche compris.
struct SearchFilterBar: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let rows: [ListRow]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    kindPicker.pickerStyle(.segmented)
                    Spacer(minLength: 8)
                    layoutPicker.pickerStyle(.segmented)
                }
                VStack(alignment: .leading, spacing: 8) {
                    kindPicker.pickerStyle(.segmented)
                    layoutPicker.pickerStyle(.segmented)
                }
                HStack(spacing: 8) { kindPicker.pickerStyle(.menu); layoutPicker.pickerStyle(.segmented) }
                // En menu, l'icône des entrées n'entre pas dans la largeur calculée : « Sessions » serait tronqué.
                HStack(spacing: 8) { kindPicker.pickerStyle(.menu); layoutPicker.pickerStyle(.menu).labelStyle(.titleOnly) }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { periodPicker; projectField; archivedToggle }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) { periodPicker; projectField }
                    archivedToggle
                }
            }
            summary
        }
        .font(Typo.secondary)
    }

    var kindPicker: some View {
        Picker("Chercher dans", selection: $model.searchKind) {
            Text("Partout").tag(SearchKind.partout)
            Text("Noms").tag(SearchKind.noms)
            Text("Prompts").tag(SearchKind.prompt)
            Text("Réponses").tag(SearchKind.reponse)
            Text("Appels d'outils").tag(SearchKind.outil)
        }
        .labelsHidden().fixedSize()
        .help("Noms : nom, projet ou identifiant de la session. Les autres choix cherchent dans le contenu indexé.")
    }

    var layoutPicker: some View {
        Picker("Présentation", selection: $model.searchLayout) {
            Label("Sessions", systemImage: "list.bullet").tag(SearchLayout.sessions)
            Label("Extraits", systemImage: "text.quote").tag(SearchLayout.extraits)
            Label("Modèle", systemImage: "sparkle.magnifyingglass").tag(SearchLayout.modele)
        }
        .labelsHidden().fixedSize()
        .disabled(!model.searchKind.includesContent)
        .help("Sessions : une ligne par session. Extraits : tous les messages trouvés, groupés par session. Modèle : décris la session avec tes mots, puis Entrée ; le modèle choisit les mots à chercher et trie les sessions trouvées.")
    }

    var periodPicker: some View {
        Picker("Période", selection: $model.searchPeriod) {
            Text("Toujours").tag(SearchPeriod.tout); Text("24 h").tag(SearchPeriod.h24)
            Text("7 jours").tag(SearchPeriod.j7); Text("30 jours").tag(SearchPeriod.j30)
        }
        .labelsHidden().fixedSize()
        .accessibilityLabel("Période")
    }

    var projectField: some View {
        TextField("Projet", text: $model.searchProject).textFieldStyle(.roundedBorder).frame(width: 140)
            .accessibilityLabel("Filtrer par projet")
    }

    var archivedToggle: some View {
        Toggle("Archivées incluses", isOn: $model.searchIncludeArchived)
    }

    @ViewBuilder var summary: some View {
        if model.searchLayout == .modele { modelSummary } else { contentSummary }
    }

    @ViewBuilder var modelSummary: some View {
        HStack(spacing: 6) {
            if model.modelRunning {
                ProgressView().controlSize(.mini)
                Text("Le modèle choisit les mots, puis relit les sessions trouvées…")
            } else if let r = model.modelResult {
                Text(verbatim: ModelSearchList.summary(r))
            } else {
                Text("Entrée pose la question au modèle.")
            }
            Spacer(minLength: 0)
            if model.modelRunning {
                Button("Arrêter") { model.stopModelSearch() }.themedButton()
                    .keyboardShortcut(.cancelAction)
                    .help("Arrête la recherche : l'appel au modèle en cours est interrompu (Échap).")
            } else {
                Button("Demander") { model.runModelSearch() }.themedButton()
                    .disabled(model.searchText.isEmpty)
            }
        }
        .font(Typo.mono).foregroundStyle(theme.muted)
    }

    @ViewBuilder var contentSummary: some View {
        HStack(spacing: 6) {
            counts
            if model.searchPending, model.contentMatches != nil { ProgressView().controlSize(.mini) }
            if let e = model.searchError {
                Text(verbatim: e).foregroundStyle(theme.warn).lineLimit(1).help(e)
            }
            if model.searchLooksLikeQuestion && model.searchKind.includesContent {
                Spacer(minLength: 8)
                Button("Demander au modèle") { model.runModelSearch() }.themedButton()
                    .help("Une phrase entière trouve surtout les sessions où tu l'as déjà écrite : le modèle choisit les mots à chercher, puis trie les sessions trouvées.")
            }
        }
        .font(Typo.mono).foregroundStyle(theme.muted)
        .accessibilityElement(children: .combine)
    }

    /// Comptes de la recherche en un seul texte : dans une liste étroite, il passe à la ligne entre deux mots, au lieu
    /// que chaque morceau se replie sur lui-même.
    var counts: Text {
        let names = rows.filter(\.byName).count
        let content = rows.count - names
        var parts: [Text] = []
        if model.searchKind.includesNames { parts.append(Text(names == 1 ? "1 par le nom" : "\(names) par le nom")) }
        if model.searchKind.includesContent {
            if let m = model.contentMatches {
                parts.append(Text(content == 1 ? "1 par le contenu" : "\(content) par le contenu") + Text(verbatim: " ")
                    + Text(m.total == 1 ? "(1 message)" : "(\(m.total) messages)"))
                parts.append(Text(verbatim: "\(Int(m.elapsedMs.rounded())) ms"))
            } else if model.searchPending {
                parts.append(Text("contenu en cours…"))
            }
        }
        // Espace insécable après le point : à la ligne, il part avec le morceau qu'il annonce.
        guard let first = parts.first else { return Text(verbatim: "") }
        return parts.dropFirst().reduce(first) { $0 + Text(verbatim: " ·\u{00A0}") + $1 }
    }
}

/// État vide d'une recherche : en cours, requête illisible, ou rien de trouvé.
struct SearchEmptyState: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if model.searchPending {
            EmptyState(symbol: "magnifyingglass", title: "Recherche…", message: SearchText.indexed) { ProgressView().controlSize(.small) }
        } else if let e = model.searchError, !model.searchKind.includesNames {
            EmptyState(symbol: "exclamationmark.magnifyingglass", title: "Requête illisible", message: LocalizedStringKey(e)) { EmptyView() }
        } else {
            EmptyState(symbol: "magnifyingglass", title: "Aucun résultat",
                       message: model.searchKind.includesContent ? SearchText.indexed : "Aucune session de ce nom, de ce projet ou de cet identifiant.") {
                if !model.searchIncludeArchived { Button("Inclure les archivées") { model.searchIncludeArchived = true }.themedButton() }
            }
        }
    }
}

/// Présentation Extraits : les messages trouvés groupés par session, comme l'ancienne page Recherche, avec la
/// fiche à côté. Un titre montre la fiche, un extrait ouvre le transcript sur ce message.
struct ExcerptsList: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let rows: [ListRow]

    var body: some View {
        let groups = (model.excerpts?.groups ?? []).filter { g in model.session(g.session.id).map(model.profileVisible) ?? true }
        let byName = rows.filter { $0.byName && $0.match == nil }
        if groups.isEmpty && byName.isEmpty {
            SearchEmptyState()
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if !byName.isEmpty { nameMatches(byName) }
                    ForEach(groups) { g in group(g) }
                    if let r = model.excerpts, r.total > r.groups.reduce(0, { $0 + $1.hits.count }) {
                        Text("Les 200 messages les plus pertinents sont affichés. La présentation Sessions les compte tous.")
                            .font(Typo.secondary).foregroundStyle(theme.muted)
                    }
                    Text(SearchText.indexed).font(Typo.secondary).foregroundStyle(theme.muted).padding(.top, 8)
                }
                .padding(14)
            }
        }
    }

    /// Sessions trouvées par leur nom sans message trouvé : pas d'extrait à montrer, mais elles restent là.
    func nameMatches(_ rows: [ListRow]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(text: "Par le nom")
            ForEach(rows) { r in
                header(r.session)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(theme.panel))
    }

    func header(_ s: SessionSummary) -> some View {
        HStack(spacing: 8) {
            SessionStateIcon(state: s.state, lastMessageAt: s.lastMessageAt, waitingFor: s.waitingFor, statusSince: s.statusSince)
            Button { model.selection = [s.id]; model.detailTab = .fiche } label: {
                Text(s.title).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text).lineLimit(1)
            }
            .buttonStyle(.plain)
            .help("Montrer sa fiche")
            ProfileBadges(profiles: s.profiles)
            Text(s.project ?? "").font(Typo.monoSmall).foregroundStyle(theme.muted).lineLimit(1).truncationMode(.middle)
            Spacer()
            actionButton(s)
        }
    }

    func group(_ g: SearchGroup) -> some View {
        let s = model.session(g.session.id) ?? g.session
        let selected = model.selection.contains(s.id)
        return VStack(alignment: .leading, spacing: 6) {
            header(s)
            ForEach(g.hits) { h in
                HitRow(hit: h) { model.showHit(s.id, uuid: h.messageUUID) }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? theme.accent : .clear, lineWidth: 1.5))
    }

    @ViewBuilder func actionButton(_ s: SessionSummary) -> some View {
        switch s.state {
        case .vivante, .inactive: Button("Aller à l'onglet") { model.open(s) }.themedButton()
        case .endormie: Button("Réveiller") { model.wake([s]) }.themedButton()
        case .arretee: Button("Reprendre") { model.open(s) }.themedButton()
        case .archivee: EmptyView()
        }
    }
}

/// Un message trouvé : type, extrait surligné, ancienneté. Un clic ouvre le transcript sur ce message.
struct HitRow: View {
    @Environment(\.theme) private var theme
    let hit: SearchHit
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 8) {
                Chip(text: SearchText.kindLabel(hit.kind))
                SearchText.highlighted(hit.snippet, theme: theme).font(Typo.secondary).frame(maxWidth: .infinity, alignment: .leading)
                Text(Format.ago(hit.ts)).font(Typo.monoSmall).foregroundStyle(theme.muted)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(SearchText.kindLabel(hit.kind)) : \(SearchText.plain(hit.snippet))")
        .accessibilityHint("Ouvre le transcript sur ce message")
    }
}

/// Onglet Correspondances de la fiche : les messages de cette session trouvés par la recherche en cours.
struct MatchesView: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let sessionID: String
    let match: SessionMatch
    @State private var hits: [SearchHit] = []
    @State private var loaded = false

    var key: String {
        let o = model.searchOptions
        return [sessionID, model.searchText, model.searchKind.rawValue, model.searchPeriod.rawValue, o.project ?? ""].joined(separator: "\u{1F}")
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                Text(match.count == 1 ? "1 message trouvé" : "\(match.count) messages trouvés")
                    .font(Typo.mono).foregroundStyle(theme.muted)
                if match.count > hits.count && loaded {
                    Text("Les \(hits.count) plus pertinents sont affichés.").font(Typo.secondary).foregroundStyle(theme.muted)
                }
                ForEach(hits) { h in
                    HitRow(hit: h) { model.showHit(sessionID, uuid: h.messageUUID) }
                        .padding(.vertical, 2)
                }
            }
            .padding(14)
        }
        .task(id: key) { await load() }
    }

    func load() async {
        guard let db = model.openDB() else { return }
        var o = model.searchOptions
        o.sessionID = sessionID
        o.profile = nil
        let q = model.searchText, opts = o
        let r = try? await db.read { try Queries.search($0, query: q, options: opts) }
        hits = r?.groups.first?.hits ?? []
        loaded = true
    }
}

/// Présentation Modèle : les sessions retenues par le modèle, chacune avec sa raison et l'extrait à ouvrir, puis les
/// autres sessions où les mots apparaissent.
struct ModelSearchList: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel

    static func summary(_ r: NLSearchResult) -> String {
        func pl(_ k: Int) -> String { k > 1 ? "s" : "" }
        let n = r.results.count, c = r.candidateCount, e = r.echoesDropped
        var parts = [r.ranked ? L(format: "%lld session%@ retenue%@ par le modèle", n, pl(n), pl(n))
                              : L(format: "%lld session%@ classée%@ par l'index", n, pl(n), pl(n)),
                     L(format: "%lld candidate%@", c, pl(c))]
        if e > 0 { parts.append(L(format: "%lld écho%@ de recherche écarté%@", e, pl(e), pl(e))) }
        parts.append(String(format: "%.1f s", r.elapsedMs / 1000))
        return parts.joined(separator: " · ")
    }

    var body: some View {
        if model.modelRunning && model.modelResult == nil {
            EmptyState(symbol: "sparkle.magnifyingglass", title: "Recherche en cours",
                       message: "Le modèle choisit les mots à chercher, puis relit les sessions trouvées.") {
                VStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Button("Arrêter") { model.stopModelSearch() }.themedButton()
                }
            }
        } else if let r = model.modelResult {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    Text(L("Question : ") + "« \(r.question) »").font(Typo.secondary.weight(.semibold)).foregroundStyle(theme.text)
                        .textSelection(.enabled)
                    if !r.queries.isEmpty {
                        Text(L("Requêtes : ") + r.queries.map { "« \($0) »" }.joined(separator: " · "))
                            .font(Typo.secondary).foregroundStyle(theme.muted).textSelection(.enabled)
                    }
                    ForEach(r.notes, id: \.self) { n in
                        Label(n, systemImage: "exclamationmark.triangle").font(Typo.secondary).foregroundStyle(theme.muted)
                    }
                    if r.results.isEmpty && r.others.isEmpty {
                        EmptyState(symbol: "magnifyingglass", title: "Aucune session trouvée",
                                   message: "Reformule avec d'autres mots, ou élargis la période.") { EmptyView() }
                    }
                    ForEach(r.results) { h in card(h, picked: true) }
                    if !r.others.isEmpty {
                        SectionHeader(text: "Autres sessions où les mots apparaissent").padding(.top, 6)
                        ForEach(r.others) { h in card(h, picked: false) }
                    }
                }
                .padding(14)
            }
        } else {
            EmptyState(symbol: "sparkle.magnifyingglass", title: "Question au modèle",
                       message: "Décris la session avec tes mots, puis Entrée. Le modèle choisit les mots à chercher dans les prompts et les réponses, puis relit les sessions trouvées et garde celles qui correspondent. Il passe par le moteur LLM des réglages.") {
                Button("Demander") { model.runModelSearch() }.themedButton().disabled(model.searchText.isEmpty)
            }
        }
    }

    func card(_ h: NLSearchHit, picked: Bool) -> some View {
        let s = model.session(h.session.id) ?? h.session
        let selected = model.selection.contains(s.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                SessionStateIcon(state: s.state, lastMessageAt: s.lastMessageAt, waitingFor: s.waitingFor, statusSince: s.statusSince)
                Button { model.selection = [s.id]; model.detailTab = .fiche } label: {
                    Text(s.title).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text).lineLimit(1)
                }
                .buttonStyle(.plain)
                .help("Montrer sa fiche")
                ProfileBadges(profiles: s.profiles)
                Text(s.project ?? "").font(Typo.monoSmall).foregroundStyle(theme.muted).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(Format.ago(s.lastMessageAt)).font(Typo.monoSmall).foregroundStyle(theme.muted)
                actionButton(s)
            }
            if let reason = h.reason {
                Text(reason).font(Typo.secondary).foregroundStyle(theme.text).frame(maxWidth: .infinity, alignment: .leading)
            }
            if let e = h.excerpt {
                HitRow(hit: e) { model.showHit(s.id, uuid: e.messageUUID) }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(picked ? theme.panel : theme.bg))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? theme.accent : (picked ? .clear : theme.line), lineWidth: selected ? 1.5 : 1))
    }

    @ViewBuilder func actionButton(_ s: SessionSummary) -> some View {
        switch s.state {
        case .vivante, .inactive: Button("Aller à l'onglet") { model.open(s) }.themedButton()
        case .endormie: Button("Réveiller") { model.wake([s]) }.themedButton()
        case .arretee: Button("Reprendre") { model.open(s) }.themedButton()
        case .archivee: EmptyView()
        }
    }
}
