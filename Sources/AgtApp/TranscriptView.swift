import AgtCore
import AppKit
import GRDB
import SwiftUI
import UniformTypeIdentifiers

/// Sessions › transcript (document UX §4.3) : puces de rôle, tours paginés, sorties d'outils lues dans le JSONL.
@MainActor
final class TranscriptLoader: ObservableObject {
    @Published var items: [Queries.TranscriptItem] = []
    @Published var counts = Queries.RoleCounts()
    @Published var filter: Queries.RoleFilter = .all
    @Published var showMeta = false
    @Published var hasMore = false
    @Published var transcriptMissing = false
    @Published var highlight: String?
    let pageSize = 300
    var sessionID = ""

    func load(_ db: DatabaseQueue, sessionID: String, around uuid: String? = nil) {
        self.sessionID = sessionID
        let f = filter, meta = showMeta, size = pageSize
        Task {
            let r = try? await db.read { db -> ([Queries.TranscriptItem], Queries.RoleCounts, Bool) in
                var offset = 0
                if let uuid, f == .all, let o = try Queries.pageOffset(db, sessionID: sessionID, uuid: uuid, showMeta: meta) {
                    offset = max(0, o - 20)
                }
                let items = try Queries.transcriptPage(db, sessionID: sessionID, filter: f, showMeta: meta, offset: offset, limit: size)
                let alive = try Int.fetchOne(db, sql: "SELECT count(*) FROM session_copies WHERE session_id=? AND is_subagent=0 AND state IS NOT 'disparu'",
                                             arguments: [sessionID]) ?? 0
                return (items, try Queries.roleCounts(db, sessionID: sessionID), alive == 0)
            }
            guard let r else { return }
            items = r.0; counts = r.1; transcriptMissing = r.2
            hasMore = r.0.count == size
            highlight = uuid
        }
    }

    func more(_ db: DatabaseQueue) {
        let f = filter, meta = showMeta, size = pageSize, offset = items.count, sid = sessionID
        Task {
            let page = try? await db.read { try Queries.transcriptPage($0, sessionID: sid, filter: f, showMeta: meta, offset: offset, limit: size) }
            guard let page else { return }
            items += page
            hasMore = page.count == size
        }
    }
}

struct TranscriptView: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @StateObject private var loader = TranscriptLoader()
    @AppStorage("transcriptFontSize") private var fontSize = 13.0
    @State private var find = ""
    @State private var cursor: Int = -1
    @FocusState private var findFocused: Bool
    let sessionID: String

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            if loader.transcriptMissing {
                Banner(level: .warn, text: "Sorties d'outils indisponibles : le transcript n'existe plus. Les messages viennent de la base.") { EmptyView() }
            }
            Rectangle().fill(theme.line).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        // Un message de l'agent sans texte ni appel d'outil (réflexion seule) n'a rien à montrer.
                        ForEach(loader.items.filter { !($0.role == "assistant" && ($0.text ?? "").isEmpty && $0.tools.isEmpty && $0.toolResultLen == 0) }) { it in
                            TurnView(item: it, fontSize: fontSize, find: find, highlighted: loader.highlight == it.uuid)
                                .id(it.uuid)
                        }
                        if loader.hasMore {
                            Button("Charger la suite") { if let db = model.openDB() { loader.more(db) } }.themedButton().padding()
                        }
                        if loader.items.isEmpty {
                            Text("Aucun message pour ce filtre.").font(Typo.secondary).foregroundStyle(theme.muted).padding(20)
                        }
                    }
                    .padding(16)
                }
                .onChange(of: loader.highlight) { _, h in
                    if let h { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { withAnimation(nil) { proxy.scrollTo(h, anchor: .center) } } }
                }
                .onChange(of: cursor) { _, c in
                    let hits = matches
                    if c >= 0 && c < hits.count { proxy.scrollTo(hits[c], anchor: .center) }
                }
            }
        }
        .onAppear { reload() }
        .onChange(of: loader.filter) { _, _ in reload(keepTarget: false) }
        .onChange(of: loader.showMeta) { _, _ in reload(keepTarget: false) }
        .onChange(of: model.transcriptTarget?.uuid) { _, _ in reload() }
        .background {
            Button("") { findFocused = true }.keyboardShortcut("f", modifiers: .command).hidden()
        }
    }

    func reload(keepTarget: Bool = true) {
        guard let db = model.openDB() else { return }
        let target = keepTarget && model.transcriptTarget?.session == sessionID ? model.transcriptTarget?.uuid : nil
        loader.load(db, sessionID: sessionID, around: target)
    }

    var matches: [String] {
        let f = find.lowercased()
        guard !f.isEmpty else { return [] }
        return loader.items.filter { ($0.text ?? "").lowercased().contains(f) || $0.tools.contains { $0.summary.lowercased().contains(f) } }.map(\.uuid)
    }

    /// Sur une ligne quand la place suffit ; sinon les filtres passent à la ligne et la recherche descend
    /// d'un cran. La barre ne dépasse jamais la colonne (elle décalait tout le transcript hors de l'écran).
    var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                filters
                Spacer(minLength: 8)
                findControls
            }
            VStack(alignment: .leading, spacing: 6) {
                FlowLayout(spacing: 6, lineSpacing: 6) { filters }
                HStack(spacing: 6) { findControls }
            }
        }
        .font(Typo.secondary)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder var filters: some View {
        ForEach(Queries.RoleFilter.allCases, id: \.self) { f in
            Button {
                loader.filter = f
            } label: {
                HStack(spacing: 4) {
                    Text(label(f))
                    Text(Format.number(Int64(loader.counts[f]))).font(Typo.monoSmall)
                }
            }
            .themedButton(primary: loader.filter == f)
            .fixedSize()
            .accessibilityLabel("\(label(f)), \(loader.counts[f]) messages\(loader.filter == f ? ", choisi" : "")")
        }
        Toggle("Contexte \(Format.number(Int64(loader.counts.meta)))", isOn: $loader.showMeta).toggleStyle(.button).fixedSize()
            .help("Messages injectés par le harnais (skills, rappels système), masqués par défaut")
    }

    @ViewBuilder var findControls: some View {
        TextField("Trouver…", text: $find).textFieldStyle(.roundedBorder).frame(minWidth: 90, idealWidth: 160, maxWidth: 200)
            .focused($findFocused)
            .onSubmit { step(1) }
        Text(find.isEmpty ? "" : "\(matches.isEmpty ? 0 : cursor + 1)/\(matches.count)").font(Typo.monoSmall).foregroundStyle(theme.muted)
            .fixedSize()
        Button { step(-1) } label: { Image(systemName: "chevron.up") }.buttonStyle(.borderless).accessibilityLabel("Occurrence précédente")
        Button { step(1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.borderless).accessibilityLabel("Occurrence suivante")
        Button { fontSize = max(10, fontSize - 1) } label: { Text("A−") }.buttonStyle(.borderless).accessibilityLabel("Texte plus petit")
        Button { fontSize = min(20, fontSize + 1) } label: { Text("A+") }.buttonStyle(.borderless).accessibilityLabel("Texte plus grand")
        Button { copyAll() } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.borderless).help("Copier").accessibilityLabel("Copier le transcript")
        Button { export() } label: { Image(systemName: "square.and.arrow.up") }.buttonStyle(.borderless).help("Exporter en Markdown").accessibilityLabel("Exporter en Markdown")
    }

    func step(_ d: Int) {
        let n = matches.count
        guard n > 0 else { return }
        cursor = ((cursor + d) % n + n) % n
    }

    func label(_ f: Queries.RoleFilter) -> String {
        switch f { case .all: return "Tout"; case .user: return "Toi"; case .agent: return "Agent"; case .tools: return "Outils"; case .errors: return "Erreurs" }
    }

    var markdown: String {
        loader.items.map { it in
            var s = "### \(it.role == "assistant" ? "Agent" : "Toi") · \(Format.date(it.ts))\n\n"
            if let t = it.text, !t.isEmpty { s += t + "\n" }
            for tc in it.tools { s += "\n- `\(tc.tool)` \(tc.summary)" }
            return s
        }.joined(separator: "\n\n")
    }

    func copyAll() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
    }

    func export() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "transcript-\(sessionID.prefix(8)).md"
        if panel.runModal() == .OK, let url = panel.url { try? markdown.write(to: url, atomically: true, encoding: .utf8) }
    }
}

/// Un tour : filet de couleur de rôle et libellé texte (jamais la couleur seule).
struct TurnView: View {
    @Environment(\.theme) private var theme
    let item: Queries.TranscriptItem
    let fontSize: Double
    let find: String
    let highlighted: Bool
    @State private var output: [(toolUseID: String?, text: String, isError: Bool)]?
    @State private var expanded = false

    var role: (String, Color) {
        if item.isMeta { return ("Contexte", theme.muted) }
        if item.toolError { return ("Erreur d'outil", theme.bad) }
        if item.toolResultLen > 0 { return ("Sortie d'outil", theme.muted) }
        return item.role == "assistant" ? ("Agent", theme.accent) : ("Toi", theme.ok)
    }

    var body: some View {
        let (label, color) = role
        HStack(alignment: .top, spacing: 10) {
            Rectangle().fill(color).frame(width: 3)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    if item.toolError { Image(systemName: "exclamationmark.triangle").foregroundStyle(theme.bad).accessibilityHidden(true) }
                    Text(label).font(Typo.section).foregroundStyle(color)
                    Text(Format.date(item.ts)).font(Typo.monoSmall).foregroundStyle(theme.muted)
                    if let m = item.model, item.role == "assistant", !m.hasPrefix("<") { Text(m).font(Typo.monoSmall).foregroundStyle(theme.muted) }
                }
                if let t = item.text, !t.isEmpty, item.toolResultLen == 0 || item.role == "assistant" {
                    Text(t).font(.system(size: fontSize)).foregroundStyle(theme.text).textSelection(.enabled)
                        .lineLimit(item.isMeta && !expanded ? 3 : nil)
                }
                ForEach(Array(item.tools.enumerated()), id: \.offset) { _, tc in
                    HStack(spacing: 6) {
                        Image(systemName: "wrench.and.screwdriver").foregroundStyle(theme.muted).accessibilityHidden(true)
                        Text(tc.tool).font(Typo.mono).foregroundStyle(theme.text)
                        Text(tc.summary).font(Typo.mono).foregroundStyle(theme.muted).lineLimit(2).textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Appel d'outil \(tc.tool) : \(tc.summary)")
                }
                if item.toolResultLen > 0 { outputView }
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(highlighted ? theme.raise : (item.toolError ? theme.panel : theme.bg)))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(item.toolError ? theme.bad : (isMatch ? theme.accent : theme.bg), lineWidth: 1))
    }

    var isMatch: Bool {
        let f = find.lowercased()
        return !f.isEmpty && ((item.text ?? "").lowercased().contains(f) || item.tools.contains { $0.summary.lowercased().contains(f) })
    }

    @ViewBuilder var outputView: some View {
        if let output {
            ForEach(Array(output.enumerated()), id: \.offset) { _, o in
                let lines = o.text.split(separator: "\n", omittingEmptySubsequences: false)
                VStack(alignment: .leading, spacing: 4) {
                    Text(expanded || lines.count <= 20 ? o.text : lines.prefix(20).joined(separator: "\n"))
                        .font(.system(size: fontSize - 1, design: .monospaced))
                        .foregroundStyle(o.isError ? theme.bad : theme.text)
                        .textSelection(.enabled)
                    if lines.count > 20 {
                        Button(expanded ? "Replier" : "Afficher les \(lines.count) lignes") { expanded.toggle() }.buttonStyle(.link)
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(theme.panel))
            }
        } else {
            Button("Sortie d'outil (\(Format.number(Int64(item.toolResultLen))) caractères)") { loadOutput() }
                .buttonStyle(.link)
                .disabled(item.transcriptPath == nil || item.byteOffset == nil)
        }
    }

    func loadOutput() {
        guard let p = item.transcriptPath, let off = item.byteOffset else { return }
        Task.detached {
            let o = Queries.toolOutputs(path: p, offset: off)
            await MainActor.run { output = o.isEmpty ? [(nil, "Sortie illisible ou transcript modifié.", true)] : o }
        }
    }
}
