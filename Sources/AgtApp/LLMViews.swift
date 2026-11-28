import AgtCore
import GRDB
import SwiftUI

/// Two-layer text (P8): click → in-place editing; "modifié par toi" flags a manual edit. The field's
/// menu says who wrote it and when, and offers to revert to the generated version and to regenerate.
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

    var origin: TextOrigin { text?.origin ?? .missing }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let label { Text(label).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text) }
                if origin == .user { Chip(text: L("edited by you"), tone: .accent) }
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
                    Button("Save", action: save).themedButton(primary: true).keyboardShortcut(.return, modifiers: multiline ? .command : [])
                    Button("Cancel") { editing = false }.themedButton()
                }
            } else {
                Text(text?.value ?? placeholder)
                    .font(font)
                    .foregroundStyle(text?.value == nil ? theme.muted : theme.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { begin() }
                    .help("Click to edit")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("Edit \(label ?? field)")
            }
        }
    }

    var fieldMenu: some View {
        Menu {
            if let at = text?.generatedAt {
                Text("Generated \(Format.ago(at))\(text?.generatedModel.map { L(format: " by %@", Format.modelName($0)) } ?? "")")
                if let u = text?.userAt, origin == .user { Text("Edited by you \(Format.ago(u))") }
                Divider()
            }
            Button("Edit") { begin() }
            if origin == .user, text?.generatedValue != nil {
                Button("Revert to the generated version") { model.revertText(sessionID, field: field) }
            }
            if let regenerate { Button("Generate again", action: regenerate) }
        } label: { Image(systemName: "ellipsis") }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Actions on \(label ?? field)")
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

/// Session name: Claude Code's, the same as in `claude --resume`, the Remote Control list and
/// the tab. Renaming it here renames it in Claude Code. An open session keeps its name while it runs:
/// the app then copies the `/rename` command and opens its tab. The title written by the LLM engine is only a
/// suggestion (menu), unless Claude Code has not given any name yet.
struct SessionNameField: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let session: SessionSummary
    /// Title suggested by the LLM engine (`text_fields`, `title` field).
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
                    TextField("Session name", text: $draft).font(Typo.sessionTitle).textFieldStyle(.plain)
                        .padding(4).background(RoundedRectangle(cornerRadius: 6).fill(theme.raise))
                        .focused($focused).onSubmit(save).onExitCommand { editing = false }
                } else {
                    Text(session.title).font(Typo.sessionTitle).foregroundStyle(theme.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture { begin() }
                        .help(open ? "Click to rename. Open session: the app will copy the /rename command for its tab."
                                   : "Click to rename, here and in Claude Code")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityHint("Rename session")
                }
                menu
            }
            if editing {
                HStack(spacing: 8) {
                    Button(open ? "Copy /rename" : "Rename", action: save).themedButton(primary: true)
                    Button("Cancel") { editing = false }.themedButton()
                    if open {
                        Text("Open session: Claude Code keeps its name while it runs.")
                            .font(Typo.secondary).foregroundStyle(theme.muted).lineLimit(2)
                    }
                }
            }
        }
    }

    var menu: some View {
        Menu {
            Button("Rename…") { begin() }
            if let p = proposed { Button("Use the suggested title: \(p)") { model.rename(session, to: p) } }
            if session.titleOrigin == .user {
                Button("Revert to the Claude Code name") { model.revertText(session.id, field: "title") }
            }
            if model.llmConfigured {
                Button(proposed == nil ? "Suggest a title" : "Suggest another title") {
                    Task { await model.analyze("title", ids: [session.id]) }
                }
            }
            if let at = proposal?.generatedAt, proposal?.generatedValue != nil {
                Divider()
                Text("Suggested title \(Format.ago(at))\(proposal?.generatedModel.map { L(format: " by %@", Format.modelName($0)) } ?? "")")
            }
        } label: { Image(systemName: "ellipsis") }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Actions on the session name")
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

/// "Journal" section: summary, log, tags and notes, with the §5 empty state and the state of the last
/// run (in progress, failed with Retry).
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
        let has = ["summary", "journal", "tags", "notes"].contains { text($0) != nil }
        let running = runs["journal"]?.status == "in_progress" || model.isBusy("journal", [sessionID])
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionHeader(text: "Journal")
                if !running, let at = written, let last = detail.summary.lastMessageAt, last - at > Self.staleAfterMs {
                    Text("the session has continued since").font(Typo.secondary).foregroundStyle(theme.muted)
                        .help("Journal written on \(Format.date(at)), before the latest exchanges (\(Format.ago(last))). Generating again updates it.")
                }
                Spacer()
                if running { ProgressView().controlSize(.small); Text("generating…").font(Typo.secondary).foregroundStyle(theme.muted) }
                else if has && model.llmConfigured {
                    Button("Retry") { generate() }.themedButton().disabled(!model.daemonConnected)
                }
            }
            if let r = runs["journal"], r.status == "failed", !running {
                Banner(level: .error, text: "Failed: \(failure ?? r.failure ?? L("unknown reason"))") {
                    Button("Retry") { model.retry(run: r.id) }.themedButton(primary: true)
                }
            }
            if !has {
                if !model.llmConfigured {
                    HStack(spacing: 8) {
                        Text("No journal: no provider set up.").font(Typo.secondary).foregroundStyle(theme.muted)
                        Button("Set up the LLM engine") {
                            UserDefaults.standard.set("llm", forKey: "settingsTab")
                            openSettings()
                        }.themedButton()
                    }
                } else if !running {
                    HStack(spacing: 8) {
                        Text("No journal for this session yet.").font(Typo.secondary).foregroundStyle(theme.muted)
                        Button("Generate journal") { generate() }.themedButton(primary: true).disabled(!model.daemonConnected)
                    }
                }
            }
            ForEach(["summary", "journal", "tags", "notes"], id: \.self) { f in
                // Notes are yours alone: the field stays available even when empty.
                if text(f) != nil || f == "notes" {
                    TwoLayerField(sessionID: sessionID, field: f, label: Self.label(f), text: text(f),
                                  placeholder: f == "notes" ? L("Click to add notes") : "",
                                  multiline: f != "tags",
                                  regenerate: model.llmConfigured && f != "notes" ? { generate() } : nil)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10).fill(theme.panel))
                }
            }
        }
    }

    func generate() { Task { await model.analyze("journal", ids: [sessionID]) } }

    /// Log date: the most recent generation among its fields.
    var written: Int64? { ["summary", "journal", "tags"].compactMap { text($0)?.generatedAt }.max() }
    /// Exchanges after the log beyond which it is flagged as outdated.
    static let staleAfterMs: Int64 = 15 * 60_000

    static func label(_ f: String) -> String {
        switch f { case "summary": return L("Summary"); case "journal": return L("Journal"); case "notes": return L("Notes"); case "tags": return L("Tags"); default: return f }
    }
}

/// Open items: checkboxes, add, "écrit par toi"; items written by hand are never rewritten.
struct PointsSection: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let sessionID: String
    let points: [OpenPoint]
    @State private var newPoint = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(text: "Open items")
            ForEach(points) { p in
                HStack(spacing: 8) {
                    Button { model.point(sessionID, p.done ? "undo" : "done", point: p.id) } label: {
                        Image(systemName: p.done ? "checkmark.square" : "square").foregroundStyle(p.done ? theme.ok : theme.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(p.done ? "Mark as to do" : "Mark as done")
                    Text(p.text).font(Typo.body).foregroundStyle(p.done ? theme.muted : theme.text).strikethrough(p.done).textSelection(.enabled)
                    if p.origin == "user" { Chip(text: L("written by you"), tone: .accent) }
                    Spacer()
                }
                .contextMenu {
                    Button(p.done ? "Mark as to do" : "Mark as done") { model.point(sessionID, p.done ? "undo" : "done", point: p.id) }
                    if p.origin == "user" { Button("Delete", role: .destructive) { model.point(sessionID, "delete", point: p.id) } }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(p.done ? L("checked") : L("to do")): \(p.text)\(p.origin == "user" ? L(", written by you") : "")")
            }
            HStack(spacing: 6) {
                Image(systemName: "plus.square").foregroundStyle(theme.muted).accessibilityHidden(true)
                TextField("Add an item…", text: $newPoint).textFieldStyle(.plain).font(Typo.body)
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

/// Session analyses: date, model, cost, text. A failed analysis offers Retry.
struct AnalysesSection: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let sessionID: String
    let analyses: [AnalysisInfo]
    let runs: [String: RunInfo]
    let failures: [String: String]

    var body: some View {
        let retroRunning = runs["retrospective"]?.status == "in_progress" || model.isBusy("retrospective", [sessionID])
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionHeader(text: "Analyses")
                Spacer()
                if retroRunning { ProgressView().controlSize(.small); Text("retrospective in progress…").font(Typo.secondary).foregroundStyle(theme.muted) }
            }
            if let r = runs["retrospective"], r.status == "failed", !retroRunning {
                Banner(level: .error, text: "Retrospective: failed. \(failures["retrospective"] ?? r.failure ?? "")") {
                    Button("Retry") { model.retry(run: r.id) }.themedButton(primary: true)
                }
            }
            if analyses.isEmpty && !retroRunning {
                Text("No analysis. “Retrospective” runs one on this session.").font(Typo.secondary).foregroundStyle(theme.muted)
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
                Button("Open") { model.shownAnalysis = analysis }.buttonStyle(.link).font(Typo.secondary)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(theme.panel))
    }
}

/// Analysis Markdown: headings, lists and paragraphs, with AttributedString's inline formatting.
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

/// Analysis sheet (report on the selection, opened retrospective).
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
                Button("Copy text") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(analysis.markdown, forType: .string)
                }.themedButton()
                Button("Close") { model.shownAnalysis = nil }.themedButton(primary: true).keyboardShortcut(.cancelAction)
            }
            Rectangle().fill(theme.line).frame(height: 1)
            ScrollView { MarkdownText(markdown: analysis.markdown).padding(.vertical, 4) }
        }
        .padding(20)
        .frame(minWidth: 620, minHeight: 480)
        .background(theme.bg)
    }
}

/// "Rétrospective" button with the menu of configured providers (the first in the chain by default).
struct RetrospectiveButton: View {
    @EnvironmentObject var model: AppModel
    let sessionID: String
    var compact = false

    var body: some View {
        let busy = model.isBusy("retrospective", [sessionID])
        Menu {
            ForEach(model.configuredProviders, id: \.id) { p in
                Button("With \(p.label)") { Task { await model.analyze("retrospective", ids: [sessionID], provider: p.id) } }
            }
        } label: {
            ActionLabel(title: busy ? "Retrospective…" : "Retrospective", symbol: "clock.arrow.circlepath", compact: compact)
        } primaryAction: {
            Task { await model.analyze("retrospective", ids: [sessionID]) }
        }
        .menuStyle(.borderedButton).fixedSize()
        .disabled(busy || !model.llmConfigured || !model.daemonConnected)
        .help(model.llmConfigured ? "Session retrospective (fallback chain from settings, or chosen provider)" : "No provider set up")
    }
}

/// Reads a session's runs and analyses for the sheet.
@MainActor
final class AnalysisLoader: ObservableObject {
    @Published var runs: [String: RunInfo] = [:]
    @Published var analyses: [AnalysisInfo] = []
    /// Readable reason for a failure, with its fallbacks ("quota claude-2 épuisé, puis clé Anthropic refusée").
    @Published var failures: [String: String] = [:]

    func load(_ model: AppModel, _ id: String) {
        guard let db = model.openDB() else { return }
        Task {
            let r = try? await db.read { db -> ([String: RunInfo], [AnalysisInfo], [String: String]) in
                let runs = try Queries.latestRuns(db, session: id)
                var failures: [String: String] = [:]
                for (t, run) in runs where run.status == "failed" {
                    failures[t] = try Queries.attempts(db, run: run.id).compactMap(\.failure).joined(separator: L(", then "))
                }
                return (runs, try Queries.analyses(db, session: id).filter { $0.kind == "retrospective" || $0.kind == "report" }, failures)
            }
            if let r { runs = r.0; analyses = r.1; failures = r.2 }
        }
    }
}
