import AgtCore
import GRDB
import SwiftUI

/// Duplicates sheet (P7): proposed groups (native evidence: copies, open sessions; grouping by topic:
/// LLM), a designated pivot per group, a checkbox per session, then "Fusionner" with a confirmation that lists what
/// goes to the Trash.
struct DuplicatesSheet: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @State private var result: AnalysisInfo?
    @State private var groups: [Group] = []
    @State private var proofs: [Proof] = []
    @State private var searching = false
    @State private var days = 30
    @State private var plan: JSONValue?
    @State private var planGroup: Int?
    @State private var merging = false
    @State private var merged: JSONValue?
    @State private var selftestRunning = false
    @State private var selftest: JSONValue?

    struct Group: Identifiable {
        let id: Int
        var subject: String
        var type: String
        var reason: String
        var sessions: [String]
        var pivot: String
        var checked: Set<String>
    }
    struct Proof: Identifiable {
        let id = UUID()
        var session: String
        var kind: String
        var detail: String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Rectangle().fill(theme.line).frame(height: 1)
            if searching {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Grouping by topic (the model reads a compact card per session)…").font(Typo.secondary).foregroundStyle(theme.muted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let merged {
                mergedView(merged)
            } else if result == nil {
                EmptyState(symbol: "square.on.square", title: "No search yet",
                           message: "“Search” groups recent sessions by topic and adds the mechanical evidence: copies across profiles, open sessions.") {
                    Button("Search") { search() }.themedButton(primary: true)
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if groups.isEmpty {
                            Text("No split topic found.").font(Typo.body).foregroundStyle(theme.muted)
                        }
                        ForEach($groups) { $g in groupView($g) }
                        if !proofs.isEmpty { proofsView }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(20)
        .frame(minWidth: 680, minHeight: 520)
        .background(theme.bg)
        .onAppear(perform: loadLast)
        .sheet(isPresented: Binding(get: { plan != nil }, set: { if !$0 { plan = nil } })) {
            if let plan { confirmation(plan) }
        }
    }

    var scope: [String] { model.duplicatesScope }

    var header: some View {
        HStack(spacing: 10) {
            Text("Duplicates").font(Typo.viewTitle).foregroundStyle(theme.text)
            if let r = result {
                Text("\(Format.ago(r.createdAt)) · \(r.scope.count) sessions read\(r.model.map { " · \($0)" } ?? "")\(TaskLabels.cost(r.costUSD).map { " · \($0)" } ?? "")")
                    .font(Typo.secondary).foregroundStyle(theme.muted)
            }
            Spacer()
            if scope.isEmpty {
                Picker("Period", selection: $days) {
                    Text("7 days").tag(7); Text("30 days").tag(30); Text("90 days").tag(90)
                }
                .labelsHidden().fixedSize()
            } else {
                Chip(text: L(format: "%lld sessions chosen", scope.count))
            }
            Button(result == nil ? "Search" : "Search again") { search() }.themedButton()
                .disabled(searching || merging || !model.llmConfigured)
            Button("Close") { model.showDuplicates = false }.themedButton(primary: true).keyboardShortcut(.cancelAction)
        }
    }

    func title(_ id: String) -> String { model.session(id)?.title ?? String(id.prefix(8)) }

    func groupView(_ g: Binding<Group>) -> some View {
        let v = g.wrappedValue
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(v.subject).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text)
                Chip(text: Self.typeLabel(v.type))
                Spacer()
                Button("Merge…") { prepare(v) }.themedButton(primary: true)
                    .disabled(v.checked.count < 2 || !v.checked.contains(v.pivot) || merging || !model.daemonConnected)
                    .help("Merges the checked sessions into a new session, in the pivot's profile and project")
            }
            if !v.reason.isEmpty { Text(v.reason).font(Typo.secondary).foregroundStyle(theme.muted) }
            ForEach(v.sessions, id: \.self) { id in
                let s = model.session(id)
                HStack(spacing: 8) {
                    Toggle(isOn: Binding(get: { g.wrappedValue.checked.contains(id) },
                                         set: { on in if on { g.wrappedValue.checked.insert(id) } else { g.wrappedValue.checked.remove(id) } })) {
                        EmptyView()
                    }
                    .toggleStyle(.checkbox).labelsHidden()
                    .accessibilityLabel("Include \(title(id))")
                    Button { g.wrappedValue.pivot = id } label: {
                        Image(systemName: v.pivot == id ? "largecircle.fill.circle" : "circle").foregroundStyle(v.pivot == id ? theme.accent : theme.muted)
                    }
                    .buttonStyle(.plain)
                    .help("Make pivot (the session kept)")
                    .accessibilityLabel(v.pivot == id ? "Pivot" : "Make pivot")
                    if let s { SessionStateIcon(state: s.state, lastMessageAt: s.lastMessageAt, waitingFor: s.waitingFor, statusSince: s.statusSince) }
                    Text(title(id)).font(Typo.body).foregroundStyle(theme.text).lineLimit(1)
                    if v.pivot == id { Chip(text: L("pivot"), tone: .accent) }
                    Spacer()
                    Text(id.prefix(8)).font(Typo.monoSmall).foregroundStyle(theme.muted)
                    Text(Format.ago(s?.lastMessageAt)).font(Typo.secondary).foregroundStyle(theme.muted)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(theme.panel))
    }

    var proofsView: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionHeader(text: "Mechanical evidence")
            ForEach(proofs) { p in
                HStack(spacing: 8) {
                    Chip(text: Self.proofLabel(p.kind), tone: p.kind == "ouverte" ? .warn : .neutral)
                    Text(title(p.session)).font(Typo.body).foregroundStyle(theme.text).lineLimit(1)
                    Text(p.detail).font(Typo.secondary).foregroundStyle(theme.muted).lineLimit(1)
                }
            }
        }
    }

    static func typeLabel(_ t: String) -> String {
        switch t {
        case "paralleles": return L("parallel")
        case "reprise_a_froid": return L("cold restart")
        case "suite_logique": return L("follow-up")
        case "utilitaire": return L("utility")
        default: return t
        }
    }

    static func proofLabel(_ k: String) -> String {
        switch k { case "copie_perimee": return L("stale copy"); case "divergee": return L("diverged copy"); case "ouverte": return L("still open"); default: return k }
    }

    // MARK: search

    func loadLast() {
        guard let db = model.openDB() else { return }
        Task {
            // On a selection, only a result covering exactly that selection is shown; otherwise the latest result
            // for the period.
            let wanted = Set(scope)
            let last = try? await db.read { db in
                try Queries.analyses(db, kind: "duplicates", limit: 30).first { wanted.isEmpty ? true : Set($0.scope) == wanted }
            }
            if let last { apply(last) }
        }
    }

    func apply(_ a: AnalysisInfo) {
        result = a
        let data = a.data.flatMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        groups = (data?["groupes"]?.arrayValue ?? []).enumerated().map { i, g in
            let ids = g["sessions"]?.stringArray ?? []
            return Group(id: i, subject: g["sujet"]?.stringValue ?? "Sujet", type: g["type"]?.stringValue ?? "",
                         reason: g["raison"]?.stringValue ?? "", sessions: ids, pivot: g["pivot"]?.stringValue ?? ids.first ?? "",
                         checked: Set(ids))
        }
        proofs = (data?["preuves"]?.arrayValue ?? []).map {
            Proof(session: $0["session"]?.stringValue ?? "", kind: $0["kind"]?.stringValue ?? "", detail: $0["detail"]?.stringValue ?? "")
        }
    }

    func search() {
        searching = true
        merged = nil
        Task {
            var params: [String: JSONValue] = [:]
            if scope.isEmpty { params["days"] = .int(Int64(days)) }
            let r = await model.analyze("duplicates", ids: scope, params: params)
            searching = false
            guard r?["ok"]?.boolValue == true, let id = r?["result"]?.intValue, let db = model.openDB() else { return }
            if let a = try? await db.read({ db in try Queries.analyses(db, kind: "duplicates", limit: 5).first { $0.id == id } }) { apply(a) }
        }
    }

    // MARK: merge

    func params(_ g: Group) -> [String: JSONValue] {
        ["pivot": .string(g.pivot), "others": .array(g.checked.subtracting([g.pivot]).sorted().map { .string($0) }), "name": .string(g.subject)]
    }

    func prepare(_ g: Group) {
        Task {
            planGroup = g.id
            selftest = nil
            plan = await model.act("sessions.merge.plan", params(g))
        }
    }

    func confirmation(_ p: JSONValue) -> some View {
        let trash = p["to_trash"]?.stringArray ?? []
        let problems = p["problems"]?.stringArray ?? []
        let selftestOK = p["selftest_ok"]?.boolValue == true || selftest?["ok"]?.boolValue == true
        return VStack(alignment: .leading, spacing: 12) {
            Text("Merge “\(p["name"]?.stringValue ?? "")”").font(Typo.viewTitle).foregroundStyle(theme.text)
            Text("A new session brings together the \(p["sources"]?.arrayValue?.count ?? 0) transcripts, from oldest activity to most recent, in the \(p["profile"]?.stringValue ?? "?") profile and the pivot's project, then it is compacted (combined context ~\((p["cumulative_tokens"]?.intValue ?? 0) / 1000) k tokens, sent once to the model).")
                .font(Typo.body).foregroundStyle(theme.text).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                SectionHeader(text: "Kept")
                Text("\(title(p["pivot"]?.stringValue ?? "")) (pivot)").font(Typo.body)
                SectionHeader(text: "To the Trash after merging (\(trash.count))").padding(.top, 6)
                ForEach(trash, id: \.self) { id in
                    HStack { Image(systemName: "trash").foregroundStyle(theme.bad).accessibilityHidden(true); Text(title(id)).font(Typo.body); Text(id.prefix(8)).font(Typo.monoSmall).foregroundStyle(theme.muted) }
                }
                Text("All their copies, in every profile. Recoverable from the Finder Trash.").font(Typo.secondary).foregroundStyle(theme.muted)
            }
            ForEach(p["notes"]?.stringArray ?? [], id: \.self) { Text("· \($0)").font(Typo.secondary).foregroundStyle(theme.muted) }
            ForEach(problems, id: \.self) { x in Banner(level: .error, text: LocalizedStringKey(x)) { EmptyView() } }
            if !selftestOK {
                Banner(level: .warn, text: "The transcript format has not been checked on Claude Code \(p["claude_version"]?.stringValue ?? "?"). The test runs about ten haiku and sonnet calls on throwaway sessions.") {
                    if selftestRunning { ProgressView().controlSize(.small) }
                    else { Button("Run the test") { runSelftest() }.themedButton(primary: true) }
                }
                if let st = selftest, st["ok"]?.boolValue != true {
                    ForEach(Array((st["checks"]?.arrayValue ?? []).enumerated()), id: \.offset) { _, c in
                        Text("\(c["ok"]?.boolValue == true ? "✓" : "✗") \(c["label"]?.stringValue ?? "") \(c["detail"]?.stringValue ?? "")")
                            .font(Typo.secondary).foregroundStyle(c["ok"]?.boolValue == true ? theme.muted : theme.bad)
                    }
                }
            }
            if merging, let step = model.mergeStep {
                HStack { ProgressView().controlSize(.small); Text(step).font(Typo.secondary).foregroundStyle(theme.muted) }
            }
            HStack {
                Spacer()
                Button("Cancel") { plan = nil }.themedButton().keyboardShortcut(.cancelAction).disabled(merging)
                Button(trash.isEmpty ? "Merge" : "Merge and move \(trash.count) session\(trash.count > 1 ? "s" : "") to the Trash", role: .destructive) {
                    runMerge()
                }
                .themedButton(primary: true)
                .disabled(!problems.isEmpty || !selftestOK || merging)
            }
        }
        .padding(20)
        .frame(width: 560)
        .background(theme.bg)
    }

    func runSelftest() {
        selftestRunning = true
        Task {
            let profile = plan?["profile"]?.stringValue ?? "claude-2"
            selftest = await model.act("sessions.merge.selftest", ["profile": .string(profile)])
            selftestRunning = false
        }
    }

    func runMerge() {
        guard let gi = planGroup, let g = groups.first(where: { $0.id == gi }) else { return }
        merging = true
        model.mergeStep = L("preparing")
        Task {
            var p = params(g)
            p["trash"] = true
            p["confirm"] = true
            let r = await model.act("sessions.merge", p)
            merging = false
            model.mergeStep = nil
            plan = nil
            if let r {
                merged = r
                groups.removeAll { $0.id == gi }
            }
        }
    }

    func mergedView(_ r: JSONValue) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Merged session: \(r["session"]?.stringValue?.prefix(8) ?? "?")", systemImage: "checkmark.circle").font(Typo.body.weight(.semibold))
                .foregroundStyle(theme.ok)
            if let n = r["trashed"]?.stringArray, !n.isEmpty {
                Text("\(n.count) session\(n.count > 1 ? "s" : "") moved to the Trash.").font(Typo.secondary).foregroundStyle(theme.muted)
            }
            ForEach(r["notes"]?.stringArray ?? [], id: \.self) { Text("· \($0)").font(Typo.secondary).foregroundStyle(theme.muted) }
            if let v = r["verification"]?.stringValue {
                SectionHeader(text: "Check (haiku, resume without writing)")
                ScrollView { MarkdownText(markdown: v) }.frame(maxHeight: 220)
                Text("Check that the answer covers each source; otherwise resume the session and correct it.").font(Typo.secondary).foregroundStyle(theme.muted)
            }
            HStack {
                Button("Open overview") {
                    if let id = r["session"]?.stringValue {
                        model.showDuplicates = false
                        model.scope = .all
                        model.selection = [id]
                        model.detailTab = .card
                    }
                }.themedButton(primary: true)
                Button("Copy resume command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(r["resume_command"]?.stringValue ?? "", forType: .string)
                }.themedButton()
                Button("Back to groups") { merged = nil }.themedButton()
            }
        }
    }
}
