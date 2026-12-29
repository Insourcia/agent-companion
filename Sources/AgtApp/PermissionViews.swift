import AgtCore
import SwiftUI

/// What a waiting session asks permission for: the tool, then its command, file or address, on one line.
struct PermissionAskLine: View {
    @Environment(\.theme) private var theme
    let ask: PermissionAsk
    var size: CGFloat = 11.5

    var body: some View {
        HStack(spacing: 6) {
            Text(verbatim: ask.tool)
                .font(.system(size: size - 1.5, weight: .semibold))
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(theme.warn.opacity(0.18), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .foregroundStyle(theme.warn)
            Text(verbatim: ask.summary)
                .font(.system(size: size, design: .monospaced)).foregroundStyle(theme.text)
                .lineLimit(1).truncationMode(.middle)
                .help(ask.summary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Deny and Allow. The terminal's dialog stays open meanwhile: whichever answers first wins.
struct PermissionButtons: View {
    @EnvironmentObject var model: AppModel
    let ask: PermissionAsk
    var compact = false

    var body: some View {
        HStack(spacing: 6) {
            Button { model.decidePermission(ask, allow: false) } label: { ActionLabel(title: "Deny", symbol: "xmark", compact: compact) }
                .themedButton()
                .help("Deny: Claude is told you refused")
            Button { model.decidePermission(ask, allow: true) } label: { ActionLabel(title: "Allow", symbol: "checkmark", compact: compact) }
                .themedButton(primary: true)
                .help("Allow this once, as “Yes” in the terminal")
        }
        .disabled(!model.daemonConnected)
    }
}
