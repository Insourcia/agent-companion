import AgtCore
import AgtLLM
import GRDB
import SwiftUI

/// Search in the session list (UX document §4.5, merged with §4.1): a single field, at the top of the
/// list. Sessions found by name go first, immediately; those found by content (full-text index) come
/// below, by relevance. So the first row does not move when content results arrive: three letters then
/// Return (P1) work as before.

/// Where to search. "Noms" is the list's former filter; the last three only search the content.
enum SearchKind: String, CaseIterable, Hashable {
    case everywhere = "partout", names = "noms", prompt, response = "reponse", tool = "outil"
    var includesNames: Bool { self == .everywhere || self == .names }
    var includesContent: Bool { self != .names }
    /// Index message types; nil: all.
    var kinds: [String]? {
        switch self { case .prompt: ["prompt"]; case .response: ["response"]; case .tool: ["tool"]; default: nil }
    }
}

enum SearchPeriod: String, CaseIterable, Hashable {
    case all = "tout", h24, d7 = "j7", d30 = "j30"
    var since: Int64? {
        let day: Int64 = 86_400_000
        switch self {
        case .all: return nil
        case .h24: return nowMs() - day
        case .d7: return nowMs() - 7 * day
        case .d30: return nowMs() - 30 * day
        }
    }
}

/// Results as a session table, as excerpts grouped by session (the former Search page), or ranked by the
/// model from a natural-language question (`agco search --nl`).
enum SearchLayout: String, Hashable { case sessions, excerpts = "extraits", model = "modele" }

extension AppModel {
    var searchText: String { filterText.trimmingCharacters(in: .whitespaces) }
    var isSearching: Bool { !searchText.isEmpty }

    /// Rows of a search: by name first, then by content, in relevance order.
    /// The search filters apply to both; the list's state and pin, to neither.
    var searchRows: [ListRow] {
        let t = searchText
        let project = searchProject.trimmingCharacters(in: .whitespaces)
        let since = searchPeriod.since
        let content = searchKind.includesContent ? contentMatches : nil
        let byID = Dictionary((content?.matches ?? []).map { ($0.sessionID, $0) }, uniquingKeysWith: { a, _ in a })
        func kept(_ s: SessionSummary) -> Bool {
            if !searchIncludeArchived && s.state == .archived { return false }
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

    /// Messages found in this session by the current search.
    func contentMatch(_ id: String) -> SessionMatch? {
        guard isSearching, searchKind.includesContent else { return nil }
        return contentMatches?.matches.first { $0.sessionID == id }
    }

    /// Index options for the current search. A single profile shown: it goes into the query, so that
    /// the 200 excerpts come from it; otherwise hidden profiles are filtered out afterwards.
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

    /// Reruns the index search 150 ms after the last keystroke; name matches, on the other hand, are computed
    /// on every keystroke from the in-memory list.
    func runSearch() {
        searchTask?.cancel()
        let q = searchText
        guard !q.isEmpty, searchKind.includesContent, let db = openDB() else {
            contentMatches = nil; excerpts = nil; searchError = nil; searchPending = false
            return
        }
        let opts = searchOptions
        let wantExcerpts = searchLayout == .excerpts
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
                searchError = L(format: "Invalid query: %@", error.localizedDescription)
            }
            searchPending = false
        }
    }

    /// A phrase of four words or more, without operators: it mostly finds the sessions where it was already typed.
    var searchLooksLikeQuestion: Bool {
        let words = searchText.split(whereSeparator: \.isWhitespace)
        return words.count >= 4 && !searchText.contains("\"") && !words.contains { ["AND", "OR", "NOT"].contains(String($0)) }
    }

    /// Asks the model the field's question (two calls to the LLM engine, via the daemon), with the search filters.
    func runModelSearch() {
        let q = searchText
        guard !q.isEmpty, !modelRunning else { return }
        searchLayout = .model
        var p: [String: JSONValue] = ["question": .string(q), "trigger": "manual"]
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
            // Stopped in the meantime: its answer (or its "arrêtée à la demande" error) no longer counts.
            guard modelSearchID == id else { return }
            modelSearchID = nil
            modelRunning = false
            guard let r else { return }
            do { modelResult = try JSONDecoder().decode(NLSearchResult.self, from: JSONEncoder().encode(r)) } catch {
                errorMessage = L("Unreadable search response.")
            }
        }
    }

    /// Field text changed. A new search goes back to the Sessions presentation, and the model's answer,
    /// which was about the old question, is cleared (the running search stops). As long as no question has
    /// been asked, the Model presentation stays: you type your question there before pressing Return.
    func searchTextEdited() {
        guard let asked = modelQuestion, searchText != asked else { return }
        stopModelSearch()
        modelQuestion = nil
        modelResult = nil
        if searchLayout == .model { searchLayout = .sessions }
    }

    /// Stops the model search: the daemon kills the running call and does not start the next phase.
    func stopModelSearch() {
        guard let id = modelSearchID else { return }
        modelSearchID = nil
        modelRunning = false
        Task { _ = await act("search.cancel", ["id": .string(id)]) { _ in } }
    }

    /// Shows a found message: the session selected, its transcript scrolled to that message (P2).
    func showHit(_ sessionID: String, uuid: String) {
        selection = [sessionID]
        transcriptTarget = (sessionID, uuid)
        detailTab = .transcript
    }
}

enum SearchText {
    static let indexed: LocalizedStringKey =
        "Indexed: prompts, replies and tool calls. Not indexed: thinking, tool output, subagents, injected context."

    static func kindLabel(_ k: String) -> String {
        switch k { case "prompt": return L("prompt"); case "response": return L("response"); case "tool": return L("tool"); default: return k }
    }

    /// Index excerpt: the matched terms are between brackets.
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

    /// Same excerpt, terms in bold only: the color follows the table row (white when it is selected).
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

/// Search filters, in place of the state and pin while the field is not empty.
///
/// A window narrower than its four panes leaves the list less than its minimum (400 pt on the 25/11
/// screenshot). macOS gives each segment the width of the longest one: "Chercher dans" alone takes 510 pt in
/// French. So the pickers wrap, then become menus, instead of widening the bar beyond the list,
/// which cut it off on both sides, search field included.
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
                // In a menu, the item icons are not counted in the computed width: "Sessions" would be truncated.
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
        Picker("Search in", selection: $model.searchKind) {
            Text("Everywhere").tag(SearchKind.everywhere)
            Text("Names").tag(SearchKind.names)
            Text("Prompts").tag(SearchKind.prompt)
            Text("Replies").tag(SearchKind.response)
            Text("Tool calls").tag(SearchKind.tool)
        }
        .labelsHidden().fixedSize()
        .help("Names: session name, project or ID. The other choices search the indexed content.")
    }

    var layoutPicker: some View {
        Picker("Layout", selection: $model.searchLayout) {
            Label("Sessions", systemImage: "list.bullet").tag(SearchLayout.sessions)
            Label("Excerpts", systemImage: "text.quote").tag(SearchLayout.excerpts)
            Label("Model", systemImage: "sparkle.magnifyingglass").tag(SearchLayout.model)
        }
        .labelsHidden().fixedSize()
        .disabled(!model.searchKind.includesContent)
        .help("Sessions: one row per session. Excerpts: every message found, grouped by session. Model: describe the session in your own words, then Return; the model picks the words to search for and sorts the sessions found.")
    }

    var periodPicker: some View {
        Picker("Period", selection: $model.searchPeriod) {
            Text("All time").tag(SearchPeriod.all); Text("24 h").tag(SearchPeriod.h24)
            Text("7 days").tag(SearchPeriod.d7); Text("30 days").tag(SearchPeriod.d30)
        }
        .labelsHidden().fixedSize()
        .accessibilityLabel("Period")
    }

    var projectField: some View {
        TextField("Project", text: $model.searchProject).textFieldStyle(.roundedBorder).frame(width: 140)
            .accessibilityLabel("Filter by project")
    }

    var archivedToggle: some View {
        Toggle("Archived included", isOn: $model.searchIncludeArchived)
    }

    @ViewBuilder var summary: some View {
        if model.searchLayout == .model { modelSummary } else { contentSummary }
    }

    @ViewBuilder var modelSummary: some View {
        HStack(spacing: 6) {
            if model.modelRunning {
                ProgressView().controlSize(.mini)
                Text("The model picks the words, then reads the sessions found…")
            } else if let r = model.modelResult {
                Text(verbatim: ModelSearchList.summary(r))
            } else {
                Text("Return asks the model.")
            }
            Spacer(minLength: 0)
            if model.modelRunning {
                Button("Stop") { model.stopModelSearch() }.themedButton()
                    .keyboardShortcut(.cancelAction)
                    .help("Stops the search: the running model call is interrupted (Esc).")
            } else {
                Button("Ask") { model.runModelSearch() }.themedButton()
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
                Button("Ask the model") { model.runModelSearch() }.themedButton()
                    .help("A whole sentence mostly finds the sessions where you already typed it: the model picks the words to search for, then sorts the sessions found.")
            }
        }
        .font(Typo.mono).foregroundStyle(theme.muted)
        .accessibilityElement(children: .combine)
    }

    /// Search counts as a single text: in a narrow list, it wraps between two words, instead of
    /// each piece folding onto itself.
    var counts: Text {
        let names = rows.filter(\.byName).count
        let content = rows.count - names
        var parts: [Text] = []
        if model.searchKind.includesNames { parts.append(Text(names == 1 ? "1 by name" : "\(names) by name")) }
        if model.searchKind.includesContent {
            if let m = model.contentMatches {
                parts.append(Text(content == 1 ? "1 by content" : "\(content) by content") + Text(verbatim: " ")
                    + Text(m.total == 1 ? "(1 message)" : "(\(m.total) messages)"))
                parts.append(Text(verbatim: "\(Int(m.elapsedMs.rounded())) ms"))
            } else if model.searchPending {
                parts.append(Text("searching content…"))
            }
        }
        // Non-breaking space after the dot: on wrapping, it goes with the piece it introduces.
        guard let first = parts.first else { return Text(verbatim: "") }
        return parts.dropFirst().reduce(first) { $0 + Text(verbatim: " ·\u{00A0}") + $1 }
    }
}

/// Empty state of a search: in progress, unreadable query, or nothing found.
struct SearchEmptyState: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if model.searchPending {
            EmptyState(symbol: "magnifyingglass", title: "Searching…", message: SearchText.indexed) { ProgressView().controlSize(.small) }
        } else if let e = model.searchError, !model.searchKind.includesNames {
            EmptyState(symbol: "exclamationmark.magnifyingglass", title: "Unreadable query", message: LocalizedStringKey(e)) { EmptyView() }
        } else {
            EmptyState(symbol: "magnifyingglass", title: "No results",
                       message: model.searchKind.includesContent ? SearchText.indexed : "No session with this name, project or ID.") {
                if !model.searchIncludeArchived { Button("Include archived") { model.searchIncludeArchived = true }.themedButton() }
            }
        }
    }
}

/// Excerpts presentation: found messages grouped by session, like the former Search page, with the
/// detail pane alongside. A title shows the detail pane, an excerpt opens the transcript on that message.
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
                        Text("The 200 most relevant messages are shown. The Sessions layout counts them all.")
                            .font(Typo.secondary).foregroundStyle(theme.muted)
                    }
                    Text(SearchText.indexed).font(Typo.secondary).foregroundStyle(theme.muted).padding(.top, 8)
                }
                .padding(14)
            }
        }
    }

    /// Sessions found by name with no message found: no excerpt to show, but they stay there.
    func nameMatches(_ rows: [ListRow]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(text: "By name")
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
            Button { model.selection = [s.id]; model.detailTab = .card } label: {
                Text(s.title).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text).lineLimit(1)
            }
            .buttonStyle(.plain)
            .help("Show its overview")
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
        case .live, .inactive: Button("Go to tab") { model.open(s) }.themedButton()
        case .asleep: Button("Wake") { model.wake([s]) }.themedButton()
        case .stopped: Button("Use") { model.open(s) }.themedButton()
        case .archived: EmptyView()
        }
    }
}

/// A found message: type, highlighted excerpt, age. A click opens the transcript on that message.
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
        .accessibilityLabel("\(SearchText.kindLabel(hit.kind)): \(SearchText.plain(hit.snippet))")
        .accessibilityHint("Opens the transcript at this message")
    }
}

/// Matches tab of the detail pane: the messages of this session found by the current search.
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
                Text(match.count == 1 ? "1 message found" : "\(match.count) messages found")
                    .font(Typo.mono).foregroundStyle(theme.muted)
                if match.count > hits.count && loaded {
                    Text("The \(hits.count) most relevant are shown.").font(Typo.secondary).foregroundStyle(theme.muted)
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

/// Model presentation: the sessions picked by the model, each with its reason and the excerpt to open, then the
/// other sessions where the words appear.
struct ModelSearchList: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel

    static func summary(_ r: NLSearchResult) -> String {
        func pl(_ k: Int) -> String { k > 1 ? "s" : "" }
        let n = r.results.count, c = r.candidateCount, e = r.echoesDropped
        var parts = [r.ranked ? L(format: "%1$lld session%2$@ picked by the model", n, pl(n))
                              : L(format: "%1$lld session%2$@ ranked by the index", n, pl(n)),
                     L(format: "%lld candidate%@", c, pl(c))]
        if e > 0 { parts.append(L(format: "%1$lld search echo%2$@ set aside", e, pl(e))) }
        parts.append(String(format: "%.1f s", r.elapsedMs / 1000))
        return parts.joined(separator: " · ")
    }

    var body: some View {
        if model.modelRunning && model.modelResult == nil {
            EmptyState(symbol: "sparkle.magnifyingglass", title: "Searching",
                       message: "The model picks the words to search for, then reads the sessions found.") {
                VStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Button("Stop") { model.stopModelSearch() }.themedButton()
                }
            }
        } else if let r = model.modelResult {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    Text(L("Question: ") + L(format: "“%@”", r.question)).font(Typo.secondary.weight(.semibold)).foregroundStyle(theme.text)
                        .textSelection(.enabled)
                    if !r.queries.isEmpty {
                        Text(L("Queries: ") + r.queries.map { L(format: "“%@”", $0) }.joined(separator: " · "))
                            .font(Typo.secondary).foregroundStyle(theme.muted).textSelection(.enabled)
                    }
                    ForEach(r.notes, id: \.self) { n in
                        Label(n, systemImage: "exclamationmark.triangle").font(Typo.secondary).foregroundStyle(theme.muted)
                    }
                    if r.results.isEmpty && r.others.isEmpty {
                        EmptyState(symbol: "magnifyingglass", title: "No session found",
                                   message: "Rephrase with other words, or widen the period.") { EmptyView() }
                    }
                    ForEach(r.results) { h in card(h, picked: true) }
                    if !r.others.isEmpty {
                        SectionHeader(text: "Other sessions where the words appear").padding(.top, 6)
                        ForEach(r.others) { h in card(h, picked: false) }
                    }
                }
                .padding(14)
            }
        } else {
            EmptyState(symbol: "sparkle.magnifyingglass", title: "Question for the model",
                       message: "Describe the session in your own words, then Return. The model picks the words to search for in prompts and replies, then reads the sessions found and keeps the ones that match. It goes through the LLM engine from Settings.") {
                Button("Ask") { model.runModelSearch() }.themedButton().disabled(model.searchText.isEmpty)
            }
        }
    }

    func card(_ h: NLSearchHit, picked: Bool) -> some View {
        let s = model.session(h.session.id) ?? h.session
        let selected = model.selection.contains(s.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                SessionStateIcon(state: s.state, lastMessageAt: s.lastMessageAt, waitingFor: s.waitingFor, statusSince: s.statusSince)
                Button { model.selection = [s.id]; model.detailTab = .card } label: {
                    Text(s.title).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text).lineLimit(1)
                }
                .buttonStyle(.plain)
                .help("Show its overview")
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
        case .live, .inactive: Button("Go to tab") { model.open(s) }.themedButton()
        case .asleep: Button("Wake") { model.wake([s]) }.themedButton()
        case .stopped: Button("Use") { model.open(s) }.themedButton()
        case .archived: EmptyView()
        }
    }
}
