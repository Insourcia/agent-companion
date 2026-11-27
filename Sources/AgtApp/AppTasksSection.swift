import AgtCore
import GRDB
import SwiftUI

/// Tâches de l'app : coût du jour et du mois par type et par fournisseur, exécutions, échecs avec Relancer.
struct AppTasksSection: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @State private var byType: [Line] = []
    @State private var byProvider: [Line] = []
    @State private var failures: [Run] = []
    @State private var recent: [Run] = []
    @State private var expanded: String?

    struct Line: Identifiable, Hashable { var id: String { key }; var key: String; var dayCount: Int; var dayCost: Double; var monthCount: Int; var monthCost: Double }
    struct Run: Identifiable, Hashable {
        var id: Int64; var type: String; var provider: String; var model: String; var status: String
        var cost: Double?; var tokensIn: Int64; var tokensOut: Int64; var duration: Int64; var reason: String?; var at: Int64; var session: String?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Tâches de l'app").font(Typo.section).foregroundStyle(theme.muted)
            table("Par type", byType, label: { TaskLabels.label($0) })
            table("Par fournisseur", byProvider, label: { key in AppModel.providerLabels.first(where: { $0.id == key })?.label ?? key })
            if !failures.isEmpty {
                Text("En échec").font(Typo.section).foregroundStyle(theme.bad)
                ForEach(failures) { r in
                    HStack(alignment: .top) {
                        Image(systemName: "xmark.octagon").foregroundStyle(theme.bad).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(TaskLabels.label(r.type)) · \(Format.ago(r.at))").font(Typo.secondary).foregroundStyle(theme.text)
                            Text(L(r.reason ?? "échec")).font(Typo.monoSmall).foregroundStyle(theme.muted).lineLimit(3)
                        }
                        Spacer()
                        Button("Relancer") { Task { await model.act("tasks.retry", ["run": .int(r.id)]); load() } }
                            .disabled(!model.daemonConnected)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            Text("Dernières exécutions").font(Typo.section).foregroundStyle(theme.muted)
            ForEach(recent) { r in
                HStack {
                    Image(systemName: r.status == "ok" ? "checkmark.circle" : r.status == "echec" ? "xmark.octagon" : "clock")
                        .foregroundStyle(r.status == "ok" ? theme.ok : r.status == "echec" ? theme.bad : theme.muted).accessibilityHidden(true)
                    Text(TaskLabels.label(r.type)).font(Typo.secondary).frame(width: 120, alignment: .leading)
                    Text("\(r.provider) · \(r.model)").font(Typo.monoSmall).foregroundStyle(theme.muted).lineLimit(1)
                    Spacer()
                    Text("\(Format.tokens(r.tokensIn)) → \(Format.tokens(r.tokensOut))").font(Typo.monoSmall).foregroundStyle(theme.muted)
                    Text(r.cost.map { Format.dollars($0, digits: 4) } ?? "—").font(Typo.monoSmall).foregroundStyle(theme.text).frame(width: 74, alignment: .trailing)
                    Text(Format.ago(r.at)).font(Typo.monoSmall).foregroundStyle(theme.muted).frame(width: 90, alignment: .trailing)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(TaskLabels.label(r.type)), \(r.status == "ok" ? "réussie" : r.status == "echec" ? "en échec" : "en cours"), \(r.provider)")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(theme.panel))
        .onAppear(perform: load)
        .onChange(of: model.lastDataAt) { _, _ in load() }
    }

    func table(_ title: String, _ lines: [Line], label: @escaping (String) -> String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(L(title)).font(Typo.secondary.weight(.semibold)).foregroundStyle(theme.text).frame(width: 160, alignment: .leading)
                Spacer()
                Text("Aujourd'hui").font(Typo.secondary).foregroundStyle(theme.muted).frame(width: 130, alignment: .trailing)
                Text("Ce mois").font(Typo.secondary).foregroundStyle(theme.muted).frame(width: 130, alignment: .trailing)
            }
            if lines.isEmpty { Text("Aucune exécution ce mois-ci.").font(Typo.secondary).foregroundStyle(theme.muted) }
            ForEach(lines) { l in
                HStack {
                    Text(label(l.key)).font(Typo.secondary).foregroundStyle(theme.text).frame(width: 160, alignment: .leading)
                    Spacer()
                    Text("\(l.dayCount) · \(Format.dollars(l.dayCost, digits: 3))").font(Typo.monoSmall).foregroundStyle(theme.text).frame(width: 130, alignment: .trailing)
                    Text("\(l.monthCount) · \(Format.dollars(l.monthCost, digits: 3))").font(Typo.monoSmall).foregroundStyle(theme.text).frame(width: 130, alignment: .trailing)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    func load() {
        guard let db = model.openDB() else { return }
        let cal = Calendar.current
        let day = Int64(cal.startOfDay(for: Date()).timeIntervalSince1970 * 1000)
        let month = Int64((cal.date(from: cal.dateComponents([.year, .month], from: Date())) ?? Date()).timeIntervalSince1970 * 1000)
        Task {
            func lines(_ col: String) async -> [Line] {
                let rows: [Row] = (try? await db.read { db in
                    try Row.fetchAll(db, sql: """
                        SELECT \(col) AS k,
                          sum(CASE WHEN started_at >= ? THEN 1 ELSE 0 END) AS dc, sum(CASE WHEN started_at >= ? THEN coalesce(cost_usd,0) ELSE 0 END) AS dcost,
                          count(*) AS mc, sum(coalesce(cost_usd,0)) AS mcost
                        FROM llm_runs WHERE started_at >= ? AND task_type != 'import' GROUP BY \(col) ORDER BY mcost DESC, mc DESC
                        """, arguments: [day, day, month])
                }) ?? []
                return rows.map { Line(key: $0["k"] ?? "?", dayCount: $0["dc"] ?? 0, dayCost: $0["dcost"] ?? 0, monthCount: $0["mc"] ?? 0, monthCost: $0["mcost"] ?? 0) }
            }
            byType = await lines("task_type")
            byProvider = await lines("provider")
            func runs(_ sql: String) async -> [Run] {
                let rows: [Row] = (try? await db.read { db in try Row.fetchAll(db, sql: sql) }) ?? []
                return rows.map { r in
                    Run(id: r["id"], type: r["task_type"] ?? "?", provider: r["provider"] ?? "?", model: r["model"] ?? "", status: r["status"] ?? "?",
                        cost: r["cost_usd"], tokensIn: r["tokens_in"] ?? 0, tokensOut: r["tokens_out"] ?? 0, duration: r["duration_ms"] ?? 0,
                        reason: r["failure_reason"], at: r["started_at"] ?? 0, session: r["session_id"])
                }
            }
            // En échec : la dernière tentative d'une chaîne a échoué et rien ne l'a relancée depuis.
            failures = await runs("""
                SELECT * FROM llm_runs r WHERE status='echec' AND task_type != 'import'
                  AND NOT EXISTS (SELECT 1 FROM llm_runs n WHERE n.fallback_of=r.id)
                  AND NOT EXISTS (SELECT 1 FROM llm_runs o WHERE o.task_type=r.task_type AND coalesce(o.session_id,'')=coalesce(r.session_id,'')
                                  AND o.status='ok' AND o.started_at > r.started_at)
                ORDER BY started_at DESC LIMIT 10
                """)
            recent = await runs("SELECT * FROM llm_runs WHERE task_type != 'import' ORDER BY started_at DESC LIMIT 12")
        }
    }
}
