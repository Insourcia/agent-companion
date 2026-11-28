import AgtCore
import GRDB
import SwiftUI

/// Team, "observe" stage: team space (Settings › Team), discreet
/// session (a session's menu) and weekly summary (Tools view). No matching is shown anywhere else.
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

/// Repo rules of a space: the ones kept, free input, and the groups of the user's recent sessions
/// to check (with the number of their repos in each). Checking a group replaces the rules it covers.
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
            Text(L("No rule yet: tick a group below, or type a rule."))
                .font(Typo.secondary).foregroundStyle(.secondary)
        }
        ForEach(rules, id: \.self) { r in
            HStack {
                Text(r).font(Typo.mono)
                let n = known.filter { TeamRules.matches($0, rule: r) }.count
                if n > 0 {
                    Text(n == 1 ? L("1 repository from your sessions") : L(format: "%lld repositories from your sessions", n))
                        .font(Typo.secondary).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("Remove")) { rules.removeAll { $0 == r } }.buttonStyle(.link)
            }
        }
        HStack {
            TextField(L("Rule"), text: $newRule, prompt: Text(L("gitlab.com/group")))
                .onSubmit { add() }
            Button(L("Add")) { add() }.disabled(newRule.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        if let error { Text(error).font(Typo.secondary).foregroundStyle(.orange) }
        if !proposals.isEmpty {
            Text(L("Groups from your recent sessions")).font(Typo.secondary.weight(.semibold))
            ForEach(hosts, id: \.self) { host in
                Text(host).font(Typo.secondary).foregroundStyle(.secondary)
                ForEach(proposals.filter { $0.host == host }) { p in
                    Toggle(isOn: binding(p.rule)) {
                        HStack(spacing: 8) {
                            Text(p.path).font(Typo.mono)
                            Text(p.repos.count == 1 ? L("1 repository") : L(format: "%lld repositories", p.repos.count))
                                .font(Typo.secondary).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.leading, CGFloat(p.depth - 1) * 18)
                    .disabled(coveredByAnother(p.rule))
                    .help(p.repos.joined(separator: "\n"))
                }
            }
        }
        Text(L("A group follows all its repositories, subgroups included; a URL follows only that repository. Only the team's repositories, never personal projects."))
            .font(Typo.secondary).foregroundStyle(.secondary)
    }

    /// Checked: the rule, or a broader rule that covers it. Checking a group removes the rules it covers.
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
        guard let n = TeamRules.normalize(newRule) else { error = L("Unreadable rule: expected host/group or a repository URL."); return }
        error = nil
        newRule = ""
        if !rules.contains(where: { $0.lowercased() == n.lowercased() }) { rules.append(n) }
    }
}

/// Default bucket name, on the app side (the app does not depend on AgtBus).
enum TeamServiceInfo {
    static let defaultBucket = "agco-equipe"
}

/// Tools view: summary of the week's matches, with the user's feedback on each pair.
struct TeamReportSection: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @State private var report: TeamReport?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Team: same topic").font(Typo.section).foregroundStyle(theme.muted)
            if let r = report, r.pairs > 0 {
                Text(L(format: "%lld pairs over 7 days: %@. Feedback: %lld true duplicates, %lld false.", r.pairs,
                       TeamReport.kindOrder.compactMap { k in r.byKind[k].map { "\(Self.kindLabel(k)) \($0)" } }.joined(separator: ", "),
                       r.verdicts["true"] ?? 0, r.verdicts["false"] ?? 0))
                    .font(Typo.secondary).foregroundStyle(theme.text)
                ForEach(r.items.prefix(30)) { i in row(i) }
            } else {
                Text(model.teamEnabled ? "No match this week." : "Off: Settings › Team.")
                    .font(Typo.secondary).foregroundStyle(theme.muted)
            }
        }
        .onAppear { load() }
    }

    func row(_ i: TeamReport.Item) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Chip(text: Self.kindLabel(i.kind))
                Text(i.myTitle ?? L("(untitled)")).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text).lineLimit(1)
                Text("↔").foregroundStyle(theme.muted)
                Text(L(format: "%@: %@", i.otherName ?? i.otherPerson, i.otherTitle ?? L("(untitled)"))).font(Typo.body).foregroundStyle(theme.text).lineLimit(1)
                Spacer()
                Button("True duplicate") { verdict(i, i.verdict == "true" ? "none" : "true") }
                    .buttonStyle(.link).font(Typo.secondary).fontWeight(i.verdict == "true" ? .bold : .regular)
                Button("Not the same topic") { verdict(i, i.verdict == "false" ? "none" : "false") }
                    .buttonStyle(.link).font(Typo.secondary).fontWeight(i.verdict == "false" ? .bold : .regular)
            }
            if let e = i.evidence, !e.isEmpty {
                Text(e).font(Typo.monoSmall).foregroundStyle(theme.muted).lineLimit(2).textSelection(.enabled)
            }
            Text(L(format: "%@ · seen %@", i.repo ?? "", Format.ago(i.lastSeen))).font(Typo.secondary).foregroundStyle(theme.muted)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(theme.panel))
        .accessibilityElement(children: .combine)
    }

    static func kindLabel(_ k: String) -> String {
        switch k {
        case "ticket": return L("ticket")
        case "branch": return L("branch")
        case "files": return L("files")
        case "words": return L("words")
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
