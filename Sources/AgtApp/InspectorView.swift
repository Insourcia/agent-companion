import AgtCore
import AgtQuota
import GRDB
import SwiftUI

/// "Infos session" inspector (⌥⌘I, UX document §4.4).
@MainActor
final class InspectorLoader: ObservableObject {
    @Published var counts = Queries.RoleCounts()
    @Published var models: [(String, Int64)] = []
    @Published var copies: [CopyInfo] = []
    /// Cost computed response by response, for sessions whose cost Claude Code has not written yet (in progress).
    @Published var apiCost: (cost: Double, unpriced: Int)?
    @Published var cache: PromptCache?

    func load(_ model: AppModel, _ id: String) {
        guard let db = model.openDB() else { return }
        Task {
            let r = try? await db.read { db -> (Queries.RoleCounts, [(String, Int64)], [CopyInfo], (cost: Double, unpriced: Int)?, PromptCache?) in
                let rows = try Row.fetchAll(db, sql: """
                    SELECT model, min(ts) AS a FROM messages WHERE session_id=? AND subagent_id IS NULL AND role='assistant'
                      AND model IS NOT NULL AND model NOT LIKE '<%' GROUP BY model ORDER BY a
                    """, arguments: [id])
                let d = try Queries.detail(db, id: id)
                return (try Queries.roleCounts(db, sessionID: id), rows.map { ($0["model"] as String, $0["a"] as Int64? ?? 0) }, d?.copies ?? [],
                        try UsageLedger.sessionCost(db, sessionID: id), try PromptCache.load(db, sessionID: id))
            }
            guard let r else { return }
            counts = r.0; models = r.1; copies = r.2; apiCost = r.3; cache = r.4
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
                    group("Estimated cost") {
                        if let cost = s.costUSD ?? loader.apiCost.flatMap({ $0.cost > 0 ? $0.cost : nil }) {
                            row("at API prices", Format.dollars(cost))
                            Text("The subscription covers the session; this amount is for comparison.").font(Typo.secondary).foregroundStyle(theme.muted)
                            if s.costUSD == nil, let n = loader.apiCost?.unpriced, n > 0 {
                                Text(n == 1 ? "1 reply with no known price is not counted." : "\(n) replies with no known price are not counted.")
                                    .font(Typo.secondary).foregroundStyle(theme.muted)
                            }
                        } else {
                            Text("No known price for this session's models.").font(Typo.secondary).foregroundStyle(theme.muted)
                        }
                    }
                    if let c = loader.cache { PromptCacheGroup(cache: c, state: s.state) }
                    group("Tokens") {
                        row("input", Format.number(s.tokensIn))
                        row("output", Format.number(s.tokensOut))
                        row("total", Format.number(s.tokensIn + s.tokensOut))
                    }
                    group("Model and duration") {
                        row("model", s.model.map { Format.modelName($0) } ?? "—")
                        row("duration", Format.duration(from: s.startedAt, to: s.lastMessageAt))
                    }
                    group("Turns") {
                        row("you", Format.number(Int64(loader.counts.user)))
                        row("agent", Format.number(Int64(loader.counts.agent)))
                        row("tools", Format.number(Int64(loader.counts.tools)))
                        row("errors", Format.number(Int64(loader.counts.errors)))
                    }
                    group("Copies") {
                        ForEach(loader.copies.filter { !$0.isSubagent }, id: \.path) { c in
                            HStack { Chip(text: c.profile); CopyStateBadge(state: c.state) }
                        }
                    }
                    group("History") {
                        row("started", Format.date(s.startedAt))
                        ForEach(loader.models, id: \.0) { m in row(verbatim: Format.modelName(m.0).replacingOccurrences(of: "claude-", with: ""), Format.date(m.1)) }
                        row("activity", Format.date(s.lastMessageAt))
                        if let e = s.endedAt { row("ended", Format.date(e)) }
                        if let a = s.archivedAt { row("archived", Format.date(a)) }
                    }
                }
                .padding(14)
                .onAppear { loader.load(model, s.id) }
                .onChange(of: s.id) { _, id in loader.load(model, id) }
                .onChange(of: model.lastDataAt) { _, _ in loader.load(model, s.id) }
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    title
                    Text(model.selectedSessions.isEmpty ? "No session selected" : "\(model.selectedSessions.count) sessions")
                        .font(Typo.secondary).foregroundStyle(theme.muted)
                }
                .padding(14)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.side)
    }

    /// Pane title and its button to hide it; it reopens from the sheet, or from the list.
    var title: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Session info").font(Typo.viewTitle).foregroundStyle(theme.text)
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

    /// "label → value" row. The label is a key of the translation table: passed as a `String`, `Text` showed it
    /// as is and the inspector stayed half in French in the English interface.
    func row(_ k: LocalizedStringKey, _ v: String) -> some View { row(Text(k), v) }

    /// Variant for a label that must not be translated (model name).
    func row(verbatim k: String, _ v: String) -> some View { row(Text(k), v) }

    private func row(_ label: Text, _ v: String) -> some View {
        HStack {
            // The label keeps its width: the value, longer and readable on hover, is the one that truncates.
            label.font(Typo.secondary).foregroundStyle(theme.muted).lineLimit(1).fixedSize()
            Spacer(minLength: 8)
            Text(v).font(Typo.mono).foregroundStyle(theme.text).lineLimit(1).truncationMode(.middle).help(v)
        }
        .accessibilityElement(children: .combine)
    }
}

