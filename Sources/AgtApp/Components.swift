import AgtCore
import SwiftUI

/// State symbol (UX document §7): never color alone, always a VoiceOver label.
struct SessionStateIcon: View {
    @Environment(\.theme) private var theme
    let state: SessionState
    var lastMessageAt: Int64? = nil
    /// Live session waiting for the user (permission, question): takes precedence over the state.
    var waitingFor: String? = nil
    var statusSince: Int64? = nil
    /// Put aside by the user: says so instead of its state, which it keeps.
    var archived = false

    init(_ s: SessionSummary) {
        state = s.state; lastMessageAt = s.lastMessageAt; waitingFor = s.waitingFor; statusSince = s.statusSince; archived = s.isArchived
    }

    var waiting: Bool { waitingFor != nil && state.isLive }

    var symbol: String {
        if archived { return "archivebox" }
        if waiting { return "hand.raised.fill" }
        switch state {
        case .live: return "circle.fill"
        case .inactive: return "pause.circle"
        case .asleep: return "moon.zzz"
        case .stopped: return "stop.circle"
        case .readOnly: return "eye"
        }
    }

    var color: Color {
        if waiting { return theme.warn }
        switch state {
        case .live: return theme.ok
        case .inactive: return theme.warn
        default: return theme.muted
        }
    }

    static func label(_ s: SessionSummary) -> String {
        s.isArchived ? L("Archived") : label(s.state, lastMessageAt: s.lastMessageAt)
    }

    static func label(_ state: SessionState, lastMessageAt: Int64?) -> String {
        if state == .inactive, let l = lastMessageAt {
            let h = Int((Date().timeIntervalSince1970 * 1000 - Double(l)) / 3_600_000)
            return h >= 48 ? L(format: "Idle for %lld d", h / 24) : L(format: "Idle for %lld h", h)
        }
        return state.label
    }

    var text: String {
        if archived { return L("Archived") }
        if waiting, let w = waitingFor { return Waiting.label(w, since: statusSince) }
        return Self.label(state, lastMessageAt: lastMessageAt)
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: state == .live && !waiting ? 8 : 12))
            .foregroundStyle(color)
            .frame(width: 16)
            .accessibilityLabel(text)
            .help(text)
    }
}

/// 11 pt chip on a tinted fill (profile, model, agent type).
struct Chip: View {
    @Environment(\.theme) private var theme
    @Environment(\.backgroundProminence) private var prominence
    let text: String
    var tone: Tone = .neutral
    enum Tone { case neutral, accent, ok, warn, bad }

    var color: Color {
        // Selected table row (accented background): the tone color would vanish on the blue.
        if prominence == .increased { return .white }
        switch tone {
        case .neutral: return theme.muted
        case .accent: return theme.accent
        case .ok: return theme.ok
        case .warn: return theme.warn
        case .bad: return theme.bad
        }
    }

    var body: some View {
        Text(text)
            .font(Typo.chip)
            .lineLimit(1)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .foregroundStyle(color)
            // Tinted fill without border (Primer, Linear): a column of chips no longer draws a grid of boxes.
            .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(prominence == .increased ? 0.22 : theme.isDark ? 0.15 : 0.11)))
    }
}

struct ModelChip: View {
    let model: String
    var short: String {
        let m = model.lowercased()
        for k in ["opus", "sonnet", "haiku", "fable"] where m.contains(k) { return k }
        return model.replacingOccurrences(of: "claude-", with: "")
    }
    var body: some View {
        // Neutral chip: color is reserved for states (live, waiting, error), the model reads by its name.
        if model.isEmpty { Text("—").font(Typo.chip) } else { Chip(text: short).accessibilityLabel("model \(model)") }
    }
}

struct ProfileBadges: View {
    let profiles: [String]
    var body: some View {
        HStack(spacing: 3) { ForEach(profiles, id: \.self) { Chip(text: $0) } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("profiles \(profiles.joined(separator: ", "))")
    }
}

struct CopyStateBadge: View {
    let state: String
    var label: String {
        switch state {
        case "identical": return L("identical")
        case "behind": return L("behind")
        case "diverged": return L("diverged")
        case "gone": return L("transcript missing")
        default: return state
        }
    }
    var tone: Chip.Tone {
        switch state { case "identical": return .ok; case "behind": return .warn; case "diverged": return .bad; default: return .neutral }
    }
    var body: some View { Chip(text: label, tone: tone) }
}

/// Banner: restore, daemon unreachable, undo (info / warning / error levels).
struct Banner<Actions: View>: View {
    @Environment(\.theme) private var theme
    enum Level { case info, warn, error }
    let level: Level
    /// Text translated through the table (`Text("…")`); text coming from the daemon goes through `LocalizedStringKey(…)`.
    let text: LocalizedStringKey
    @ViewBuilder var actions: () -> Actions

    var tint: Color { level == .error ? theme.bad : level == .warn ? theme.warn : theme.accent }
    var symbol: String { level == .error ? "exclamationmark.octagon" : level == .warn ? "exclamationmark.triangle" : "info.circle" }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(tint).accessibilityHidden(true)
            Text(text).font(Typo.body).foregroundStyle(theme.text)
            Spacer()
            actions()
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(theme.raise)
        .overlay(alignment: .leading) { Rectangle().fill(tint).frame(width: 3) }
        .accessibilityElement(children: .contain)
    }
}

/// Empty state: a title, a sentence, an action.
struct EmptyState<Action: View>: View {
    @Environment(\.theme) private var theme
    let symbol: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    @ViewBuilder var action: () -> Action

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 28)).foregroundStyle(theme.muted).accessibilityHidden(true)
            Text(title).font(Typo.viewTitle).foregroundStyle(theme.text)
            Text(message).font(Typo.secondary).foregroundStyle(theme.muted).multilineTextAlignment(.center).frame(maxWidth: 360)
            action()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

struct SectionHeader: View {
    @Environment(\.theme) private var theme
    let text: LocalizedStringKey
    var body: some View {
        // Uppercased after translation: the key stays the text as written.
        Text(text).textCase(.uppercase).font(Typo.section).foregroundStyle(theme.muted).accessibilityAddTraits(.isHeader)
    }
}

/// Secondary button on `raise`, primary button on `accent`. The label stays on one line: in a narrow
/// panel, it never breaks in the middle of a word. When space runs out it truncates ("…") without
/// imposing its width: it is up to the bar to wrap or switch to icons (`FlowLayout`, `ViewThatFits`).
struct ThemedButtonStyle: ButtonStyle {
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var enabled
    var primary = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .lineLimit(1)
            .font(Typo.body)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .foregroundStyle(primary ? theme.accentInk : theme.text)
            .background(RoundedRectangle(cornerRadius: 6).fill(primary ? theme.accentFill : theme.raise))
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
    }
}

extension View {
    func themedButton(primary: Bool = false) -> some View { buttonStyle(ThemedButtonStyle(primary: primary)) }
}

/// Secondary text of a table cell: `muted` at rest (or a state's color), white on a selected row,
/// where the color would vanish on the accented background.
struct CellForeground: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.backgroundProminence) private var prominence
    var primary = false
    var faint = false
    var tone: Chip.Tone?
    func body(content: Content) -> some View {
        content.foregroundStyle(prominence == .increased ? (primary || tone != nil ? Color.white : Color.white.opacity(faint ? 0.7 : 0.85))
                                                          : (tone.map(theme.color) ?? (primary ? theme.text : faint ? theme.faint : theme.muted)))
    }
}

extension View {
    func cellForeground(primary: Bool = false, faint: Bool = false, tone: Chip.Tone? = nil) -> some View {
        modifier(CellForeground(primary: primary, faint: faint, tone: tone))
    }
}

/// Action label with its symbol; in compact mode, the symbol alone, the label moving to the tooltip
/// and the VoiceOver label.
struct ActionLabel: View {
    let title: LocalizedStringKey
    let symbol: String
    var compact = false
    var body: some View {
        Group {
            if compact { Image(systemName: symbol) } else { Label(title, systemImage: symbol) }
        }
        .help(title)
        .accessibilityLabel(title)
    }
}

/// Row that wraps when space runs out (action bars, process details).
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: proposal.width.map { min($0, width) } ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for i in row.items {
                let size = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    struct Row { var items: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for (i, v) in subviews.enumerated() {
            let size = v.sizeThatFits(.unspecified)
            let needed = row.items.isEmpty ? size.width : row.width + spacing + size.width
            if !row.items.isEmpty && needed > width {
                rows.append(row)
                row = Row()
            }
            row.width = row.items.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.items.append(i)
        }
        if !row.items.isEmpty { rows.append(row) }
        return rows
    }
}
