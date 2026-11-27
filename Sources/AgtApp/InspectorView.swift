import AgtCore
import AgtQuota
import GRDB
import SwiftUI

/// Inspecteur « Infos session » (⌥⌘I, document UX §4.4).
@MainActor
final class InspectorLoader: ObservableObject {
    @Published var counts = Queries.RoleCounts()
    @Published var models: [(String, Int64)] = []
    @Published var copies: [CopyInfo] = []
    /// Coût calculé réponse par réponse, pour les sessions dont Claude Code n'a pas encore écrit le coût (en cours).
    @Published var apiCost: (cost: Double, unpriced: Int)?

    func load(_ model: AppModel, _ id: String) {
        guard let db = model.openDB() else { return }
        Task {
            let r = try? await db.read { db -> (Queries.RoleCounts, [(String, Int64)], [CopyInfo], (cost: Double, unpriced: Int)?) in
                let rows = try Row.fetchAll(db, sql: """
                    SELECT model, min(ts) AS a FROM messages WHERE session_id=? AND subagent_id IS NULL AND role='assistant'
                      AND model IS NOT NULL AND model NOT LIKE '<%' GROUP BY model ORDER BY a
                    """, arguments: [id])
                let d = try Queries.detail(db, id: id)
                return (try Queries.roleCounts(db, sessionID: id), rows.map { ($0["model"] as String, $0["a"] as Int64? ?? 0) }, d?.copies ?? [],
                        try UsageLedger.sessionCost(db, sessionID: id))
            }
            guard let r else { return }
            counts = r.0; models = r.1; copies = r.2; apiCost = r.3
        }
    }
}

struct SessionInspector: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @StateObject private var loader = InspectorLoader()

    var body: some View {
        ScrollView {
            if let s = model.selectedSessions.first, model.selectedSessions.count == 1 {
                VStack(alignment: .leading, spacing: 16) {
                    title
                    group("Coût estimé") {
                        if let cost = s.costUSD ?? loader.apiCost.flatMap({ $0.cost > 0 ? $0.cost : nil }) {
                            row("au tarif API", Format.dollars(cost))
                            Text("L'abonnement couvre la session ; ce montant sert à comparer.").font(Typo.secondary).foregroundStyle(theme.muted)
                            if s.costUSD == nil, let n = loader.apiCost?.unpriced, n > 0 {
                                Text(n == 1 ? "1 réponse sans tarif connu n'est pas comptée." : "\(n) réponses sans tarif connu ne sont pas comptées.")
                                    .font(Typo.secondary).foregroundStyle(theme.muted)
                            }
                        } else {
                            Text("Pas de tarif connu pour les modèles de cette session.").font(Typo.secondary).foregroundStyle(theme.muted)
                        }
                    }
                    group("Tokens") {
                        row("entrée", Format.number(s.tokensIn))
                        row("sortie", Format.number(s.tokensOut))
                        row("total", Format.number(s.tokensIn + s.tokensOut))
                    }
                    group("Modèle et durée") {
                        row("modèle", s.model.map { Format.modelName($0) } ?? "—")
                        row("durée", Format.duration(from: s.startedAt, to: s.lastMessageAt))
                    }
                    group("Tours") {
                        row("toi", Format.number(Int64(loader.counts.user)))
                        row("agent", Format.number(Int64(loader.counts.agent)))
                        row("outils", Format.number(Int64(loader.counts.tools)))
                        row("erreurs", Format.number(Int64(loader.counts.errors)))
                    }
                    group("Copies") {
                        ForEach(loader.copies.filter { !$0.isSubagent }, id: \.path) { c in
                            HStack { Chip(text: c.profile); CopyStateBadge(state: c.state) }
                        }
                    }
                    group("Historique") {
                        row("début", Format.date(s.startedAt))
                        ForEach(loader.models, id: \.0) { m in row(verbatim: Format.modelName(m.0).replacingOccurrences(of: "claude-", with: ""), Format.date(m.1)) }
                        row("activité", Format.date(s.lastMessageAt))
                    }
                }
                .padding(14)
                .onAppear { loader.load(model, s.id) }
                .onChange(of: s.id) { _, id in loader.load(model, id) }
                .onChange(of: model.lastDataAt) { _, _ in loader.load(model, s.id) }
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    title
                    Text(model.selectedSessions.isEmpty ? "Aucune session choisie" : "\(model.selectedSessions.count) sessions")
                        .font(Typo.secondary).foregroundStyle(theme.muted)
                }
                .padding(14)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.side)
    }

    /// Titre de la zone et son bouton pour la masquer ; elle se rouvre depuis la fiche, ou depuis la liste.
    var title: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Infos session").font(Typo.viewTitle).foregroundStyle(theme.text)
            Spacer()
            PaneButton.inspector(model)
        }
    }

    func group<C: View>(_ title: LocalizedStringKey, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionHeader(text: title)
            content()
        }
    }

    /// Ligne « libellé → valeur ». Le libellé est une clé de la table de traduction : passé en `String`, `Text` l'affichait
    /// tel quel et l'inspecteur restait à moitié en français dans l'interface anglaise.
    func row(_ k: LocalizedStringKey, _ v: String) -> some View { row(Text(k), v) }

    /// Variante pour un libellé qui n'est pas à traduire (nom de modèle).
    func row(verbatim k: String, _ v: String) -> some View { row(Text(verbatim: k), v) }

    private func row(_ label: Text, _ v: String) -> some View {
        HStack {
            // Le libellé garde sa largeur : c'est la valeur, plus longue et lisible au survol, qui se tronque.
            label.font(Typo.secondary).foregroundStyle(theme.muted).lineLimit(1).fixedSize()
            Spacer(minLength: 8)
            Text(v).font(Typo.mono).foregroundStyle(theme.text).lineLimit(1).truncationMode(.middle).help(v)
        }
        .accessibilityElement(children: .combine)
    }
}
