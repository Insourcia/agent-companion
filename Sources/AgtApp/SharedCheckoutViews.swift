import AgtCore
import SwiftUI

extension SharedCheckout {
    static let symbol = "arrow.triangle.merge"

    /// "agent-companion · feature/x".
    var place: String { [(root as NSString).lastPathComponent, branch].compactMap { $0 }.joined(separator: " · ") }

    /// Names of the other sessions, in quotes: "“A” and “B”".
    @MainActor func otherNames(than session: String, in model: AppModel) -> String {
        let names = others(than: session).map { "“" + (model.session($0.session)?.title ?? String($0.session.prefix(8))) + "”" }
        return names.count > 1 ? L(format: "%@ and %@", names.dropLast().joined(separator: ", "), names.last ?? "") : names.joined()
    }

    /// "3 uncommitted files", "1 uncommitted file", "no uncommitted file".
    static func pendingLabel(_ n: Int) -> String {
        n == 0 ? L("everything committed") : n == 1 ? L("1 uncommitted file") : L(format: "%lld uncommitted files", Int64(n))
    }
}

/// Sessions list: the session shares its checkout with other live sessions that edited files there.
struct SharedCheckoutBadge: View {
    @EnvironmentObject var model: AppModel
    let checkout: SharedCheckout
    let session: String

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: SharedCheckout.symbol).font(.system(size: 9, weight: .semibold))
            Text("\(checkout.members.count)").font(.system(size: 10, weight: .semibold).monospacedDigit())
        }
        .cellForeground(tone: .warn)
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(help)
    }

    var help: String {
        L(format: "Same checkout as %@ (%@): a commit or a stash from one can take the other's uncommitted changes.",
          checkout.otherNames(than: session, in: model), checkout.place)
    }
}

/// Session card: who else edits this checkout, what each one has left uncommitted, and how to keep commits apart.
struct SharedCheckoutBanner: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let checkout: SharedCheckout
    let session: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: SharedCheckout.symbol).foregroundStyle(theme.warn).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L(format: "Same checkout as %@", checkout.otherNames(than: session, in: model)))
                        .font(Typo.body.weight(.semibold)).foregroundStyle(theme.text).fixedSize(horizontal: false, vertical: true)
                    // The card header already shows the session's folder and branch: only a different checkout is spelled out.
                    if checkout.root != model.session(session)?.project {
                        Text(Format.path(checkout.root) + (checkout.branch.map { " · " + $0 } ?? ""))
                            .font(Typo.monoSmall).foregroundStyle(theme.muted).lineLimit(1).truncationMode(.head)
                            .help(checkout.root).textSelection(.enabled)
                    }
                }
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(ordered, id: \.session) { m in member(m) }
            }
            Text("Commit by path (git add <files>) rather than git add -A or git commit -a, and avoid git stash, or give one of them its own worktree.")
                .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(theme.warn.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// This session first, then the others by last edit.
    var ordered: [SharedCheckout.Member] { checkout.members.filter { $0.session == session } + checkout.others(than: session) }

    func member(_ m: SharedCheckout.Member) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if m.session == session {
                Text("This session").font(Typo.secondary.weight(.semibold)).foregroundStyle(theme.text)
            } else {
                Button(model.session(m.session)?.title ?? String(m.session.prefix(8))) { show(m.session) }
                    .buttonStyle(.link).font(Typo.secondary.weight(.semibold)).lineLimit(1).truncationMode(.tail)
                    .help("Show this session")
            }
            HStack(spacing: 0) {
                Text(SharedCheckout.pendingLabel(m.pendingCount)).foregroundStyle(m.pendingCount > 0 ? theme.warn : theme.muted)
                Text(" · " + L(format: "last edit %@", Format.ago(m.lastEditAt))).foregroundStyle(theme.muted)
            }
            .font(Typo.secondary).lineLimit(1)
            if !m.pending.isEmpty {
                Text(files(m)).font(Typo.monoSmall).foregroundStyle(theme.muted).lineLimit(1).truncationMode(.tail)
                    .help(m.pending.joined(separator: "\n")).textSelection(.enabled)
            }
        }
    }

    /// "AddressForm.tsx · postcode.ts · +3": file names, the paths are in the tooltip.
    func files(_ m: SharedCheckout.Member) -> String {
        let shown = m.pending.prefix(4).map { ($0 as NSString).lastPathComponent }
        let rest = m.pendingCount - shown.count
        return (shown + (rest > 0 ? ["+\(rest)"] : [])).joined(separator: " · ")
    }

    func show(_ id: String) {
        model.scope = .all
        model.filterText = ""
        model.selection = [id]
        model.detailTab = .card
    }
}
