import AgtCore
import GRDB
import SwiftUI

/// "Demander à cette session…": a question to a session without waking it up or writing to its
/// transcript (`SessionAsk`, through a copy that remembers the exchanges for an hour). The answers stay
/// in the session's sheet.
struct AskTarget: Identifiable {
    let id = UUID()
    var session: SessionSummary
}

struct AskExchange: Identifiable, Equatable {
    let id = UUID()
    var question: String
    var answer: String
    var costUSD: Double?
    var at: Int64?
}

extension AppModel {
    func askSession(_ s: SessionSummary) { askTarget = AskTarget(session: s) }

    /// Questions already asked to the session, oldest first.
    func loadAskHistory(_ id: String) async -> [AskExchange] {
        guard let db = openDB() else { return [] }
        let rows = (try? await db.read { try Queries.analyses($0, session: id, kind: "question", limit: 20) }) ?? []
        return rows.reversed().map { a in
            let q = a.data.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }?["question"] as? String
            return AskExchange(question: q ?? "?", answer: a.markdown, costUSD: a.costUSD, at: a.createdAt)
        }
    }
}

struct AskSheet: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var model: AppModel
    let target: AskTarget

    @State private var past: [AskExchange] = []
    @State private var asked: [AskExchange] = []
    @State private var question = ""
    @State private var estimate: String?
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Ask “\(target.session.title)”").font(Typo.viewTitle).lineLimit(1)
            Text("The session answers from its context, without tools. It is not woken up and nothing is written to its conversation.")
                .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
            if let estimate {
                Text(estimate).font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
            }

            if !(past + asked).isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(past + asked) { e in exchange(e).id(e.id) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                    }
                    .frame(minHeight: 160, maxHeight: 380)
                    .onChange(of: asked) { _, l in if let last = l.last { withAnimation { proxy.scrollTo(last.id, anchor: .top) } } }
                    .onAppear { if let last = (past + asked).last { proxy.scrollTo(last.id, anchor: .top) } }
                }
            }

            TextField("Your question", text: $question, axis: .vertical)
                .lineLimit(2...6).textFieldStyle(.roundedBorder)
                .disabled(busy)
            if busy {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("The session is rereading its context…").font(Typo.secondary).foregroundStyle(theme.muted)
                }
            }
            if let error { Text(error).font(Typo.secondary).foregroundStyle(theme.bad).fixedSize(horizontal: false, vertical: true) }

            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Ask") { ask() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(busy || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 600)
        .task {
            past = await model.loadAskHistory(target.session.id)
            if let e = try? await model.client.call("sessions.ask.estimate", ["id": .string(target.session.id)]) {
                let k = (e["context_tokens"]?.intValue ?? 0) / 1000
                let usd = e["estimate_usd"]?.doubleValue.map { usdText($0) }
                estimate = L(format: "Context: %lld k tokens.", k) + " " + (e["warm"]?.boolValue == true
                    ? L("The session was already asked less than an hour ago: it rereads its cache, so the question costs a few cents.")
                    : (usd.map { L(format: "First question: at most %@ at API prices; follow-ups within the hour reread the cache for a few cents.", $0) } ?? ""))
            }
        }
    }

    func exchange(_ e: AskExchange) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(e.question).font(Typo.body.weight(.semibold)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Text(LocalizedStringKey(e.answer)).font(Typo.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if let c = e.costUSD {
                Text(L(format: "%@ at API prices", usdText(c))).font(Typo.monoSmall).foregroundStyle(theme.muted)
            }
        }
    }

    func usdText(_ v: Double) -> String { TaskLabels.cost(v) ?? "" }

    func ask() {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        busy = true; error = nil
        Task {
            defer { busy = false }
            let r = await model.act("sessions.ask", ["id": .string(target.session.id), "question": .string(q)],
                                    onRefused: { error = $0 })
            guard let r, let a = r["answer"]?.stringValue else { return }
            asked.append(AskExchange(question: q, answer: a, costUSD: r["cost_usd"]?.doubleValue, at: nowMs()))
            question = ""
        }
    }
}
