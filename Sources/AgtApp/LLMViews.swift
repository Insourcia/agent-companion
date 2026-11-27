import AgtCore
import GRDB
import SwiftUI

/// Texte à deux couches (P8) : clic → édition en place ; « modifié par toi » signale une retouche. Le menu du
/// champ dit qui l'a écrit et quand, propose de revenir à la version générée et de relancer la génération.
struct TwoLayerField: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let sessionID: String
    let field: String
    let label: String?
    let text: TextFieldValue?
    var placeholder = ""
    var multiline = true
    var font = Typo.body
    var regenerate: (() -> Void)?

    @State private var editing = false
    @State private var draft = ""
    @FocusState private var focused: Bool

    var origin: TextOrigin { text?.origin ?? .aucun }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let label { Text(label).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text) }
                if origin == .utilisateur { Chip(text: "modifié par toi", tone: .accent) }
                Spacer()
                fieldMenu
            }
            if editing {
                Group {
                    if multiline {
                        TextEditor(text: $draft).font(font).frame(minHeight: 80).scrollContentBackground(.hidden)
                            .padding(4).background(RoundedRectangle(cornerRadius: 6).fill(theme.raise))
                    } else {
                        TextField(label ?? field, text: $draft).font(font).textFieldStyle(.plain)
                            .padding(4).background(RoundedRectangle(cornerRadius: 6).fill(theme.raise))
                            .onSubmit(save)
                    }
                }
                .focused($focused)
                .onExitCommand { editing = false }
                HStack {
                    Button("Enregistrer", action: save).themedButton(primary: true).keyboardShortcut(.return, modifiers: multiline ? .command : [])
                    Button("Annuler") { editing = false }.themedButton()
                }
            } else {
                Text(text?.value ?? placeholder)
                    .font(font)
                    .foregroundStyle(text?.value == nil ? theme.muted : theme.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { begin() }
                    .help("Cliquer pour modifier")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("Modifier \(label ?? field)")
            }
        }
    }

    var fieldMenu: some View {
        Menu {
            if let at = text?.generatedAt {
                Text("Généré \(Format.ago(at))\(text?.generatedModel.map { " par \(Format.modelName($0))" } ?? "")")
                if let u = text?.userAt, origin == .utilisateur { Text("Modifié par toi \(Format.ago(u))") }
                Divider()
            }
            Button("Modifier") { begin() }
            if origin == .utilisateur, text?.generatedValue != nil {
                Button("Revenir à la version générée") { model.revertText(sessionID, field: field) }
            }
            if let regenerate { Button("Relancer la génération", action: regenerate) }
        } label: { Image(systemName: "ellipsis") }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Actions sur \(label ?? field)")
        .disabled(!model.daemonConnected)
    }

    func begin() {
        draft = text?.value ?? ""
        editing = true
        focused = true
    }

    func save() {
        let v = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        editing = false
        guard v != (text?.value ?? "") else { return }
        model.editText(sessionID, field: field, value: v)
    }
}

/// Nom de la session : celui de Claude Code, le même que dans `claude --resume`, la liste Remote Control et
/// l'onglet. Le renommer ici le renomme dans Claude Code. Une session ouverte garde son nom tant qu'elle tourne :
/// l'app copie alors la commande `/rename` et ouvre son onglet. Le titre écrit par le moteur LLM n'est qu'une
/// proposition (menu), sauf si Claude Code n'a encore donné aucun nom.
struct SessionNameField: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let session: SessionSummary
    /// Titre proposé par le moteur LLM (`text_fields`, champ `titre`).
    let proposal: TextFieldValue?

    @State private var editing = false
    @State private var draft = ""
    @FocusState private var focused: Bool

    var open: Bool { session.pid != nil }
    var proposed: String? { proposal?.generatedValue.flatMap { $0.isEmpty || $0 == session.title ? nil : $0 } }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if editing {
                    TextField("Nom de la session", text: $draft).font(Typo.sessionTitle).textFieldStyle(.plain)
                        .padding(4).background(RoundedRectangle(cornerRadius: 6).fill(theme.raise))
                        .focused($focused).onSubmit(save).onExitCommand { editing = false }
                } else {
                    Text(session.title).font(Typo.sessionTitle).foregroundStyle(theme.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture { begin() }
                        .help(open ? "Cliquer pour renommer. Session ouverte : l'app copiera la commande /rename pour son onglet."
                                   : "Cliquer pour renommer, ici et dans Claude Code")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityHint("Renommer la session")
                }
                menu
            }
            if editing {
                HStack(spacing: 8) {
                    Button(open ? "Copier /rename" : "Renommer", action: save).themedButton(primary: true)
                    Button("Annuler") { editing = false }.themedButton()
                    if open {
                        Text("Session ouverte : Claude Code garde son nom tant qu'elle tourne.")
                            .font(Typo.secondary).foregroundStyle(theme.muted).lineLimit(2)
                    }
                }
            }
        }
    }

    var menu: some View {
        Menu {
            Button("Renommer…") { begin() }
            if let p = proposed { Button("Prendre le titre proposé : \(p)") { model.rename(session, to: p) } }
            if session.titleOrigin == .utilisateur {
                Button("Revenir au nom de Claude Code") { model.revertText(session.id, field: "titre") }
            }
            if model.llmConfigured {
                Button(proposed == nil ? "Proposer un titre" : "Proposer un autre titre") {
                    Task { await model.analyze("titre", ids: [session.id]) }
                }
            }
            if let at = proposal?.generatedAt, proposal?.generatedValue != nil {
                Divider()
                Text("Titre proposé \(Format.ago(at))\(proposal?.generatedModel.map { " par \(Format.modelName($0))" } ?? "")")
            }
        } label: { Image(systemName: "ellipsis") }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Actions sur le nom de la session")
        .disabled(!model.daemonConnected)
    }

    func begin() {
        draft = session.title
        editing = true
        focused = true
    }

    func save() {
        editing = false
        model.rename(session, to: draft)
    }
}

/// Section « Journal » : résumé, journal, étiquettes et notes, avec l'état vide du §5 et l'état de la dernière
/// exécution (en cours, échec avec Relancer).
struct JournalSection: View {
    @Environment(\.theme) private var theme
    @Environment(\.openSettings) private var openSettings
    @EnvironmentObject var model: AppModel
    let sessionID: String
    let detail: SessionDetail
    let runs: [String: RunInfo]
    let failure: String?

    func text(_ f: String) -> TextFieldValue? { detail.texts.first { $0.field == f && $0.value != nil } }

    var body: some View {
        let has = ["resume", "journal", "etiquettes", "notes"].contains { text($0) != nil }
        let running = runs["journal"]?.status == "en_cours" || model.isBusy("journal", [sessionID])
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionHeader(text: "Journal")
                if !running, let at = written, let last = detail.summary.lastMessageAt, last - at > Self.staleAfterMs {
                    Text("la session a continué depuis").font(Typo.secondary).foregroundStyle(theme.muted)
                        .help("Journal écrit le \(Format.date(at)), avant les derniers échanges (\(Format.ago(last))). Relancer le met à jour.")
                }
                Spacer()
                if running { ProgressView().controlSize(.small); Text("génération…").font(Typo.secondary).foregroundStyle(theme.muted) }
                else if has && model.llmConfigured {
                    Button("Relancer") { generate() }.themedButton().disabled(!model.daemonConnected)
                }
            }
            if let r = runs["journal"], r.status == "echec", !running {
                Banner(level: .error, text: "Échec : \(failure ?? r.failure ?? "raison inconnue")") {
                    Button("Relancer") { model.retry(run: r.id) }.themedButton(primary: true)
                }
            }
            if !has {
                if !model.llmConfigured {
                    HStack(spacing: 8) {
                        Text("Pas de journal : aucun fournisseur réglé.").font(Typo.secondary).foregroundStyle(theme.muted)
                        Button("Régler le moteur LLM") {
                            UserDefaults.standard.set("llm", forKey: "settingsTab")
                            openSettings()
                        }.themedButton()
                    }
                } else if !running {
                    HStack(spacing: 8) {
                        Text("Pas encore de journal pour cette session.").font(Typo.secondary).foregroundStyle(theme.muted)
                        Button("Générer le journal") { generate() }.themedButton(primary: true).disabled(!model.daemonConnected)
                    }
                }
            }
            ForEach(["resume", "journal", "etiquettes", "notes"], id: \.self) { f in
                // Les notes sont à toi seul : le champ reste offert même vide.
                if text(f) != nil || f == "notes" {
                    TwoLayerField(sessionID: sessionID, field: f, label: Self.label(f), text: text(f),
                                  placeholder: f == "notes" ? "Cliquer pour ajouter des notes" : "",
                                  multiline: f != "etiquettes",
                                  regenerate: model.llmConfigured && f != "notes" ? { generate() } : nil)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10).fill(theme.panel))
                }
            }
        }
    }

    func generate() { Task { await model.analyze("journal", ids: [sessionID]) } }

    /// Date du journal : la génération la plus récente parmi ses champs.
    var written: Int64? { ["resume", "journal", "etiquettes"].compactMap { text($0)?.generatedAt }.max() }
    /// Échanges postérieurs au journal au-delà desquels il est signalé comme dépassé.
    static let staleAfterMs: Int64 = 15 * 60_000

    static func label(_ f: String) -> String {
        switch f { case "resume": return L("Résumé"); case "journal": return L("Journal"); case "notes": return L("Notes"); case "etiquettes": return L("Étiquettes"); default: return f }
    }
}

/// Points ouverts : cases à cocher, ajout, « écrit par toi » ; les points écrits à la main ne sont jamais réécrits.
struct PointsSection: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let sessionID: String
    let points: [OpenPoint]
    @State private var newPoint = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(text: "Points ouverts")
            ForEach(points) { p in
                HStack(spacing: 8) {
                    Button { model.point(sessionID, p.done ? "undo" : "done", point: p.id) } label: {
                        Image(systemName: p.done ? "checkmark.square" : "square").foregroundStyle(p.done ? theme.ok : theme.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(p.done ? "Marquer à faire" : "Marquer fait")
                    Text(p.text).font(Typo.body).foregroundStyle(p.done ? theme.muted : theme.text).strikethrough(p.done).textSelection(.enabled)
                    if p.origin == "utilisateur" { Chip(text: "écrit par toi", tone: .accent) }
                    Spacer()
                }
                .contextMenu {
                    Button(p.done ? "Marquer à faire" : "Marquer fait") { model.point(sessionID, p.done ? "undo" : "done", point: p.id) }
                    if p.origin == "utilisateur" { Button("Supprimer", role: .destructive) { model.point(sessionID, "delete", point: p.id) } }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(p.done ? "fait" : "à faire") : \(p.text)\(p.origin == "utilisateur" ? ", écrit par toi" : "")")
            }
            HStack(spacing: 6) {
                Image(systemName: "plus.square").foregroundStyle(theme.muted).accessibilityHidden(true)
                TextField("Ajouter un point…", text: $newPoint).textFieldStyle(.plain).font(Typo.body)
                    .onSubmit {
                        let t = newPoint.trimmingCharacters(in: .whitespaces)
                        guard !t.isEmpty else { return }
                        model.point(sessionID, "add", text: t)
                        newPoint = ""
                    }
            }
            .disabled(!model.daemonConnected)
        }
    }
}

/// Analyses de la session : date, modèle, coût, texte. Une analyse en échec offre Relancer.
struct AnalysesSection: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let sessionID: String
    let analyses: [AnalysisInfo]
    let runs: [String: RunInfo]
    let failures: [String: String]

    var body: some View {
        let retroRunning = runs["retrospective"]?.status == "en_cours" || model.isBusy("retrospective", [sessionID])
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionHeader(text: "Analyses")
                Spacer()
                if retroRunning { ProgressView().controlSize(.small); Text("rétrospective en cours…").font(Typo.secondary).foregroundStyle(theme.muted) }
            }
            if let r = runs["retrospective"], r.status == "echec", !retroRunning {
                Banner(level: .error, text: "Rétrospective : échec. \(failures["retrospective"] ?? r.failure ?? "")") {
                    Button("Relancer") { model.retry(run: r.id) }.themedButton(primary: true)
                }
            }
            if analyses.isEmpty && !retroRunning {
                Text("Aucune analyse. « Rétrospective » en lance une sur cette session.").font(Typo.secondary).foregroundStyle(theme.muted)
            }
            ForEach(analyses) { a in AnalysisRow(analysis: a) }
        }
    }
}

struct AnalysisRow: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let analysis: AnalysisInfo
    @State private var open = false

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            MarkdownText(markdown: analysis.markdown).padding(.top, 6)
        } label: {
            HStack(spacing: 8) {
                Text(TaskLabels.label(analysis.kind)).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text)
                if analysis.scope.count > 1 { Chip(text: "\(analysis.scope.count) sessions") }
                Text([Format.ago(analysis.createdAt), analysis.model, TaskLabels.cost(analysis.costUSD)].compactMap { $0 }.joined(separator: " · "))
                    .font(Typo.secondary).foregroundStyle(theme.muted)
                Spacer()
                Button("Ouvrir") { model.shownAnalysis = analysis }.buttonStyle(.link).font(Typo.secondary)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(theme.panel))
    }
}

/// Markdown des analyses : titres, listes et paragraphes, avec la mise en forme en ligne d'AttributedString.
struct MarkdownText: View {
    @Environment(\.theme) private var theme
    let markdown: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, b in
                switch b.kind {
                case .heading(let level):
                    Text(inline(b.text)).font(level <= 1 ? Typo.viewTitle : Typo.body.weight(.semibold)).foregroundStyle(theme.text).padding(.top, 4)
                case .bullet:
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•").foregroundStyle(theme.muted)
                        Text(inline(b.text)).font(Typo.body).foregroundStyle(theme.text)
                    }
                case .paragraph:
                    Text(inline(b.text)).font(Typo.body).foregroundStyle(theme.text)
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    enum Kind { case heading(Int), bullet, paragraph }
    struct Block { var kind: Kind; var text: String }

    var blocks: [Block] {
        var out: [Block] = []
        for raw in markdown.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#") {
                let level = line.prefix { $0 == "#" }.count
                out.append(Block(kind: .heading(level), text: String(line.dropFirst(level)).trimmingCharacters(in: .whitespaces)))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                out.append(Block(kind: .bullet, text: String(line.dropFirst(2))))
            } else if case .paragraph = out.last?.kind, !raw.hasPrefix(" ") {
                out[out.count - 1].text += " " + line
            } else {
                out.append(Block(kind: .paragraph, text: line))
            }
        }
        return out
    }

    func inline(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }
}

/// Feuille d'une analyse (rapport sur la sélection, rétrospective ouverte).
struct AnalysisSheet: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let analysis: AnalysisInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(TaskLabels.label(analysis.kind)).font(Typo.viewTitle).foregroundStyle(theme.text)
                Text([Format.date(analysis.createdAt), analysis.model, TaskLabels.cost(analysis.costUSD), "\(analysis.scope.count) session\(analysis.scope.count > 1 ? "s" : "")"]
                    .compactMap { $0 }.joined(separator: " · ")).font(Typo.secondary).foregroundStyle(theme.muted)
                Spacer()
                Button("Copier le texte") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(analysis.markdown, forType: .string)
                }.themedButton()
                Button("Fermer") { model.shownAnalysis = nil }.themedButton(primary: true).keyboardShortcut(.cancelAction)
            }
            Rectangle().fill(theme.line).frame(height: 1)
            ScrollView { MarkdownText(markdown: analysis.markdown).padding(.vertical, 4) }
        }
        .padding(20)
        .frame(minWidth: 620, minHeight: 480)
        .background(theme.bg)
    }
}

/// Bouton « Rétrospective » avec le menu des fournisseurs réglés (le premier de la chaîne par défaut).
struct RetrospectiveButton: View {
    @EnvironmentObject var model: AppModel
    let sessionID: String
    var compact = false

    var body: some View {
        let busy = model.isBusy("retrospective", [sessionID])
        Menu {
            ForEach(model.configuredProviders, id: \.id) { p in
                Button("Avec \(p.label)") { Task { await model.analyze("retrospective", ids: [sessionID], provider: p.id) } }
            }
        } label: {
            ActionLabel(title: busy ? "Rétrospective…" : "Rétrospective", symbol: "clock.arrow.circlepath", compact: compact)
        } primaryAction: {
            Task { await model.analyze("retrospective", ids: [sessionID]) }
        }
        .menuStyle(.borderedButton).fixedSize()
        .disabled(busy || !model.llmConfigured || !model.daemonConnected)
        .help(model.llmConfigured ? "Rétrospective de la session (chaîne de repli du réglage, ou fournisseur choisi)" : "Aucun fournisseur réglé")
    }
}

/// Lecture des exécutions et analyses d'une session pour la fiche.
@MainActor
final class AnalysisLoader: ObservableObject {
    @Published var runs: [String: RunInfo] = [:]
    @Published var analyses: [AnalysisInfo] = []
    /// Raison lisible d'un échec, avec ses replis (« quota claude-2 épuisé, puis clé Anthropic refusée »).
    @Published var failures: [String: String] = [:]

    func load(_ model: AppModel, _ id: String) {
        guard let db = model.openDB() else { return }
        Task {
            let r = try? await db.read { db -> ([String: RunInfo], [AnalysisInfo], [String: String]) in
                let runs = try Queries.latestRuns(db, session: id)
                var failures: [String: String] = [:]
                for (t, run) in runs where run.status == "echec" {
                    failures[t] = try Queries.attempts(db, run: run.id).compactMap(\.failure).joined(separator: ", puis ")
                }
                return (runs, try Queries.analyses(db, session: id).filter { $0.kind == "retrospective" || $0.kind == "rapport" }, failures)
            }
            if let r { runs = r.0; analyses = r.1; failures = r.2 }
        }
    }
}
