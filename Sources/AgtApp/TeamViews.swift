import AgtCore
import GRDB
import SwiftUI

/// Équipe, étape « observer » : espace d'équipe (Réglages › Équipe), session
/// discrète (menu d'une session) et bilan de la semaine (vue Outils). Aucun rapprochement n'est montré ailleurs.
extension AppModel {
    func refreshTeam() {
        Task {
            guard let st = try? await client.call("team.status") else { return }
            teamEnabled = st["settings"]?["enabled"]?.boolValue == true
            teamDiscreet = Set(st["settings"]?["discreet"]?.stringArray ?? [])
        }
    }

    func setDiscreet(_ s: SessionSummary, _ on: Bool) {
        Task {
            if await act("team.discreet", ["session": .string(s.id), "discreet": .bool(on)]) != nil {
                if on { teamDiscreet.insert(s.id) } else { teamDiscreet.remove(s.id) }
            }
        }
    }
}

/// Règles de dépôts d'un espace : celles retenues, une saisie libre, et les groupes des sessions récentes de
/// l'utilisateur à cocher (avec le nombre de ses dépôts dans chacun). Cocher un groupe remplace les règles qu'il couvre.
struct TeamRulesEditor: View {
    @Binding var rules: [String]
    let known: [String]
    @State private var newRule = ""
    @State private var error: String?

    var proposals: [TeamRules.Proposal] { TeamRules.proposals(known) }
    var hosts: [String] {
        var out: [String] = []
        for p in proposals where !out.contains(p.host) { out.append(p.host) }
        return out
    }

    var body: some View {
        if rules.isEmpty {
            Text(L("Aucune règle pour l'instant : coche un groupe ci-dessous, ou saisis une règle."))
                .font(Typo.secondary).foregroundStyle(.secondary)
        }
        ForEach(rules, id: \.self) { r in
            HStack {
                Text(r).font(Typo.mono)
                let n = known.filter { TeamRules.matches($0, rule: r) }.count
                if n > 0 {
                    Text(n == 1 ? L("1 dépôt de tes sessions") : L(format: "%lld dépôts de tes sessions", n))
                        .font(Typo.secondary).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("Retirer")) { rules.removeAll { $0 == r } }.buttonStyle(.link)
            }
        }
        HStack {
            TextField(L("Règle"), text: $newRule, prompt: Text(L("gitlab.com/groupe")))
                .onSubmit { add() }
            Button(L("Ajouter")) { add() }.disabled(newRule.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        if let error { Text(error).font(Typo.secondary).foregroundStyle(.orange) }
        if !proposals.isEmpty {
            Text(L("Groupes de tes sessions récentes")).font(Typo.secondary.weight(.semibold))
            ForEach(hosts, id: \.self) { host in
                Text(host).font(Typo.secondary).foregroundStyle(.secondary)
                ForEach(proposals.filter { $0.host == host }) { p in
                    Toggle(isOn: binding(p.rule)) {
                        HStack(spacing: 8) {
                            Text(p.path).font(Typo.mono)
                            Text(p.repos.count == 1 ? L("1 dépôt") : L(format: "%lld dépôts", p.repos.count))
                                .font(Typo.secondary).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.leading, CGFloat(p.depth - 1) * 18)
                    .disabled(coveredByAnother(p.rule))
                    .help(p.repos.joined(separator: "\n"))
                }
            }
        }
        Text(L("Un groupe suit tous ses dépôts, sous-groupes compris ; une URL ne suit que ce dépôt. Seulement les dépôts de l'équipe, jamais les projets perso."))
            .font(Typo.secondary).foregroundStyle(.secondary)
    }

    /// Coché : la règle, ou une règle plus large qui la couvre. Cocher un groupe retire les règles qu'il couvre.
    func binding(_ rule: String) -> Binding<Bool> {
        Binding(get: { rules.contains(rule) || coveredByAnother(rule) }, set: { on in
            if on {
                rules.removeAll { TeamRules.matches($0, rule: rule) }
                rules.append(rule)
            } else {
                rules.removeAll { $0 == rule }
            }
        })
    }

    func coveredByAnother(_ rule: String) -> Bool { rules.contains { $0 != rule && TeamRules.matches(rule, rule: $0) } }

    func add() {
        guard let n = TeamRules.normalize(newRule) else { error = L("Règle illisible : hôte/groupe ou URL de dépôt attendu."); return }
        error = nil
        newRule = ""
        if !rules.contains(where: { $0.lowercased() == n.lowercased() }) { rules.append(n) }
    }
}

/// Nom du seau par défaut, côté app (l'app ne dépend pas d'AgtBus).
enum TeamServiceInfo {
    static let defaultBucket = "agco-equipe"
}

/// Vue Outils : bilan des rapprochements de la semaine, avec l'avis de l'utilisateur sur chaque paire.
struct TeamReportSection: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @State private var report: TeamReport?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Équipe : même sujet").font(Typo.section).foregroundStyle(theme.muted)
            if let r = report, r.pairs > 0 {
                Text(L(format: "%lld paires sur 7 jours : %@. Avis : %lld vrais doublons, %lld faux.", r.pairs,
                       TeamReport.kindOrder.compactMap { k in r.byKind[k].map { "\(Self.kindLabel(k)) \($0)" } }.joined(separator: ", "),
                       r.verdicts["vrai"] ?? 0, r.verdicts["faux"] ?? 0))
                    .font(Typo.secondary).foregroundStyle(theme.text)
                ForEach(r.items.prefix(30)) { i in row(i) }
            } else {
                Text(model.teamEnabled ? "Aucun rapprochement cette semaine." : "Désactivé : Réglages › Équipe.")
                    .font(Typo.secondary).foregroundStyle(theme.muted)
            }
        }
        .onAppear { load() }
    }

    func row(_ i: TeamReport.Item) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Chip(text: Self.kindLabel(i.kind))
                Text(i.myTitle ?? L("(sans titre)")).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text).lineLimit(1)
                Text("↔").foregroundStyle(theme.muted)
                Text(L(format: "%@ : %@", i.otherName ?? i.otherPerson, i.otherTitle ?? L("(sans titre)"))).font(Typo.body).foregroundStyle(theme.text).lineLimit(1)
                Spacer()
                Button("Vrai doublon") { verdict(i, i.verdict == "vrai" ? "aucun" : "vrai") }
                    .buttonStyle(.link).font(Typo.secondary).fontWeight(i.verdict == "vrai" ? .bold : .regular)
                Button("Pas le même sujet") { verdict(i, i.verdict == "faux" ? "aucun" : "faux") }
                    .buttonStyle(.link).font(Typo.secondary).fontWeight(i.verdict == "faux" ? .bold : .regular)
            }
            if let e = i.evidence, !e.isEmpty {
                Text(e).font(Typo.monoSmall).foregroundStyle(theme.muted).lineLimit(2).textSelection(.enabled)
            }
            Text(L(format: "%@ · vu %@", i.repo ?? "", Format.ago(i.lastSeen))).font(Typo.secondary).foregroundStyle(theme.muted)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(theme.panel))
        .accessibilityElement(children: .combine)
    }

    static func kindLabel(_ k: String) -> String {
        switch k {
        case "ticket": return L("ticket")
        case "branche": return L("branche")
        case "fichiers": return L("fichiers")
        case "mots": return L("mots")
        default: return k
        }
    }

    func load() {
        guard let db = model.openDB() else { return }
        Task {
            report = try? await db.read { try TeamReport.load($0, days: 7) }
        }
    }

    func verdict(_ i: TeamReport.Item, _ v: String) {
        Task {
            _ = await model.act("team.verdict", ["id": .int(i.id), "verdict": .string(v)])
            load()
        }
    }
}
