import AgtCore
import SwiftUI

/// Reads the recap again when the session writes something new. Owned by the card: a view with nothing to show
/// never appears, so it could not start its own load.
@MainActor
final class TurnRecapLoader: ObservableObject {
    @Published var recap: TurnRecap?
    private var key = ""

    func load(_ model: AppModel, _ id: String, lastMessageAt: Int64?) {
        let k = "\(id)-\(lastMessageAt ?? 0)"
        guard k != key, let db = model.openDB() else { return }
        key = k
        Task {
            let r = (try? await db.read { try TurnRecap.load($0, sessionID: id) }) ?? nil
            if r != recap { recap = r }
        }
    }
}

/// "Since your message": what a waiting session did during its turn, read from the transcript (`TurnRecap`).
/// On the card, above the journal: the summary to read before going back to the tab.
struct TurnRecapSection: View {
    @Environment(\.theme) private var theme
    let recap: TurnRecap

    var body: some View { content(recap) }

    private func content(_ r: TurnRecap) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                SectionHeader(text: "Since your message")
                Text(verbatim: "· " + Self.span(r.duration)).font(Typo.secondary).foregroundStyle(theme.muted)
            }
            VStack(alignment: .leading, spacing: 9) {
                Text(verbatim: r.prompt).font(Typo.secondary).italic().foregroundStyle(theme.muted).lineLimit(1)
                    .help(r.prompt)
                chips(r)
                if !r.files.isEmpty { files(r.files) }
                if !r.commands.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(r.commands.enumerated()), id: \.offset) { _, c in
                            HStack(alignment: .firstTextBaseline, spacing: 5) {
                                Text(verbatim: "$").font(Typo.monoSmall).foregroundStyle(theme.faint)
                                Text(verbatim: c).font(Typo.monoSmall).foregroundStyle(theme.text).lineLimit(1).truncationMode(.middle)
                                    .help(c)
                            }
                        }
                    }
                }
                if let reply = r.reply {
                    Divider().overlay(theme.line)
                    Text(verbatim: reply).font(Typo.secondary).foregroundStyle(theme.text).lineLimit(4)
                        .textSelection(.enabled)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.panel, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(theme.line))
        }
        .accessibilityElement(children: .contain)
    }

    private func chips(_ r: TurnRecap) -> some View {
        HStack(spacing: 6) {
            chip(L(format: "%lld tool calls", Int64(r.toolCalls)), "wrench.and.screwdriver", theme.muted)
            if !r.files.isEmpty { chip(L(format: "%lld files changed", Int64(r.files.count)), "doc.badge.ellipsis", theme.accent) }
            if r.commandCount > 0 { chip(L(format: "%lld commands", Int64(r.commandCount)), "terminal", theme.muted) }
            if r.agents > 0 { chip(L(format: "%lld agents", Int64(r.agents)), "person.2", theme.muted) }
            if r.errors > 0 { chip(L(format: "%lld errors", Int64(r.errors)), "exclamationmark.triangle", theme.bad) }
        }
    }

    private func chip(_ text: String, _ symbol: String, _ color: Color) -> some View {
        Label { Text(verbatim: text) } icon: { Image(systemName: symbol) }
            .font(.system(size: 11, weight: .medium)).foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
    }

    private func files(_ paths: [String]) -> some View {
        let shown = paths.prefix(4)
        return HStack(spacing: 6) {
            ForEach(Array(shown.enumerated()), id: \.offset) { i, p in
                if i > 0 { Text(verbatim: "·").font(Typo.monoSmall).foregroundStyle(theme.faint) }
                Text(verbatim: (p as NSString).lastPathComponent).font(Typo.monoSmall).foregroundStyle(theme.text)
                    .lineLimit(1).truncationMode(.middle).help(p)
            }
            if paths.count > shown.count {
                Text(verbatim: "+\(paths.count - shown.count)").font(Typo.monoSmall).foregroundStyle(theme.muted)
                    .help(paths.dropFirst(shown.count).joined(separator: "\n"))
            }
        }
    }

    static func span(_ t: TimeInterval) -> String {
        if t < 60 { return L("under a minute") }
        if t < 3600 { return L(format: "%lld min", Int64(t / 60)) }
        return L(format: "%lld h %02lld", Int64(t / 3600), Int64(t.truncatingRemainder(dividingBy: 3600) / 60))
    }
}
