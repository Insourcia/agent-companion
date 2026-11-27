import AgtCore
import GRDB
import SwiftUI

/// Feuille Doublons (P7) : groupes proposés (preuves natives : copies, sessions ouvertes ; regroupement par sujet :
/// LLM), pivot désigné par groupe, case par session, puis « Fusionner » avec une confirmation qui liste ce qui part
/// à la corbeille.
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
                    Text("Regroupement par sujet en cours (le modèle lit une fiche compacte par session)…").font(Typo.secondary).foregroundStyle(theme.muted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let merged {
                mergedView(merged)
            } else if result == nil {
                EmptyState(symbol: "square.on.square", title: "Pas encore de recherche",
                           message: "« Chercher » regroupe les sessions récentes par sujet et ajoute les preuves mécaniques : copies entre profils, sessions ouvertes.") {
                    Button("Chercher") { search() }.themedButton(primary: true)
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if groups.isEmpty {
                            Text("Aucun sujet éclaté trouvé.").font(Typo.body).foregroundStyle(theme.muted)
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
            Text("Doublons").font(Typo.viewTitle).foregroundStyle(theme.text)
            if let r = result {
                Text("\(Format.ago(r.createdAt)) · \(r.scope.count) sessions lues\(r.model.map { " · \($0)" } ?? "")\(TaskLabels.cost(r.costUSD).map { " · \($0)" } ?? "")")
                    .font(Typo.secondary).foregroundStyle(theme.muted)
            }
            Spacer()
            if scope.isEmpty {
                Picker("Période", selection: $days) {
                    Text("7 jours").tag(7); Text("30 jours").tag(30); Text("90 jours").tag(90)
                }
                .labelsHidden().fixedSize()
            } else {
                Chip(text: "\(scope.count) sessions choisies")
            }
            Button(result == nil ? "Chercher" : "Relancer la recherche") { search() }.themedButton()
                .disabled(searching || merging || !model.llmConfigured)
            Button("Fermer") { model.showDuplicates = false }.themedButton(primary: true).keyboardShortcut(.cancelAction)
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
                Button("Fusionner…") { prepare(v) }.themedButton(primary: true)
                    .disabled(v.checked.count < 2 || !v.checked.contains(v.pivot) || merging || !model.daemonConnected)
                    .help("Fusionne les sessions cochées dans une nouvelle session, dans le profil et le projet du pivot")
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
                    .accessibilityLabel("Inclure \(title(id))")
                    Button { g.wrappedValue.pivot = id } label: {
                        Image(systemName: v.pivot == id ? "largecircle.fill.circle" : "circle").foregroundStyle(v.pivot == id ? theme.accent : theme.muted)
                    }
                    .buttonStyle(.plain)
                    .help("Désigner comme pivot (la session gardée)")
                    .accessibilityLabel(v.pivot == id ? "Pivot" : "Désigner comme pivot")
                    if let s { SessionStateIcon(state: s.state, lastMessageAt: s.lastMessageAt, waitingFor: s.waitingFor, statusSince: s.statusSince) }
                    Text(title(id)).font(Typo.body).foregroundStyle(theme.text).lineLimit(1)
                    if v.pivot == id { Chip(text: "pivot", tone: .accent) }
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
            SectionHeader(text: "Preuves mécaniques")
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
        case "paralleles": return "parallèles"
        case "reprise_a_froid": return "reprise à froid"
        case "suite_logique": return "suite logique"
        case "utilitaire": return "utilitaire"
        default: return t
        }
    }

    static func proofLabel(_ k: String) -> String {
        switch k { case "copie_perimee": return "copie périmée"; case "divergee": return "copie divergée"; case "ouverte": return "ouverte"; default: return k }
    }

    // MARK: recherche

    func loadLast() {
        guard let db = model.openDB() else { return }
        Task {
            // Sur une sélection, seul un résultat qui porte exactement sur elle s'affiche ; sinon le dernier résultat
            // de la période.
            let wanted = Set(scope)
            let last = try? await db.read { db in
                try Queries.analyses(db, kind: "doublons", limit: 30).first { wanted.isEmpty ? true : Set($0.scope) == wanted }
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
            let r = await model.analyze("doublons", ids: scope, params: params)
            searching = false
            guard r?["ok"]?.boolValue == true, let id = r?["result"]?.intValue, let db = model.openDB() else { return }
            if let a = try? await db.read({ db in try Queries.analyses(db, kind: "doublons", limit: 5).first { $0.id == id } }) { apply(a) }
        }
    }

    // MARK: fusion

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
            Text("Fusionner « \(p["name"]?.stringValue ?? "") »").font(Typo.viewTitle).foregroundStyle(theme.text)
            Text("Une nouvelle session réunit les \(p["sources"]?.arrayValue?.count ?? 0) transcripts, de la plus ancienne activité à la plus récente, dans le profil \(p["profile"]?.stringValue ?? "?") et le projet du pivot, puis elle est compactée (contexte cumulé ~\((p["cumulative_tokens"]?.intValue ?? 0) / 1000) k tokens, envoyé une fois au modèle).")
                .font(Typo.body).foregroundStyle(theme.text).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                SectionHeader(text: "Gardée")
                Text("\(title(p["pivot"]?.stringValue ?? "")) (pivot)").font(Typo.body)
                SectionHeader(text: "À la corbeille après la fusion (\(trash.count))").padding(.top, 6)
                ForEach(trash, id: \.self) { id in
                    HStack { Image(systemName: "trash").foregroundStyle(theme.bad).accessibilityHidden(true); Text(title(id)).font(Typo.body); Text(id.prefix(8)).font(Typo.monoSmall).foregroundStyle(theme.muted) }
                }
                Text("Toutes leurs copies, dans chaque profil. Récupérables dans la Corbeille du Finder.").font(Typo.secondary).foregroundStyle(theme.muted)
            }
            ForEach(p["notes"]?.stringArray ?? [], id: \.self) { Text("· \($0)").font(Typo.secondary).foregroundStyle(theme.muted) }
            ForEach(problems, id: \.self) { x in Banner(level: .error, text: LocalizedStringKey(x)) { EmptyView() } }
            if !selftestOK {
                Banner(level: .warn, text: "Le format des transcripts n'a pas été vérifié sur Claude Code \(p["claude_version"]?.stringValue ?? "?"). Le test lance une dizaine d'appels haiku et sonnet sur des sessions jetables.") {
                    if selftestRunning { ProgressView().controlSize(.small) }
                    else { Button("Lancer le test") { runSelftest() }.themedButton(primary: true) }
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
                Button("Annuler") { plan = nil }.themedButton().keyboardShortcut(.cancelAction).disabled(merging)
                Button(trash.isEmpty ? "Fusionner" : "Fusionner et mettre \(trash.count) session\(trash.count > 1 ? "s" : "") à la corbeille", role: .destructive) {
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
        model.mergeStep = "préparation"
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
            Label("Session fusionnée : \(r["session"]?.stringValue?.prefix(8) ?? "?")", systemImage: "checkmark.circle").font(Typo.body.weight(.semibold))
                .foregroundStyle(theme.ok)
            if let n = r["trashed"]?.stringArray, !n.isEmpty {
                Text("\(n.count) session\(n.count > 1 ? "s" : "") à la corbeille.").font(Typo.secondary).foregroundStyle(theme.muted)
            }
            ForEach(r["notes"]?.stringArray ?? [], id: \.self) { Text("· \($0)").font(Typo.secondary).foregroundStyle(theme.muted) }
            if let v = r["verification"]?.stringValue {
                SectionHeader(text: "Vérification (haiku, reprise sans écriture)")
                ScrollView { MarkdownText(markdown: v) }.frame(maxHeight: 220)
                Text("Vérifier que la réponse couvre chaque source ; sinon reprendre la session et la corriger.").font(Typo.secondary).foregroundStyle(theme.muted)
            }
            HStack {
                Button("Ouvrir la fiche") {
                    if let id = r["session"]?.stringValue {
                        model.showDuplicates = false
                        model.scope = .all
                        model.selection = [id]
                        model.detailTab = .fiche
                    }
                }.themedButton(primary: true)
                Button("Copier la commande de reprise") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(r["resume_command"]?.stringValue ?? "", forType: .string)
                }.themedButton()
                Button("Retour aux groupes") { merged = nil }.themedButton()
            }
        }
    }
}
