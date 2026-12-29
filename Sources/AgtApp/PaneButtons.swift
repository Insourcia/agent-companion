import SwiftUI

/// Buttons that collapse and reopen the detail pane and the session info, inside the panes themselves rather than in
/// the toolbar. Each pane collapses from its header; the button that reopens a collapsed pane sits at the edge of
/// the last visible pane before it. The list never collapses: there is always a place to reopen from.
/// A pane keeps the same icon to collapse and to reopen, like the macOS sidebar button.
struct PaneButton: View {
    @Environment(\.theme) private var theme
    let symbol: String
    let label: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 13)) }
            .buttonStyle(.borderless)
            .foregroundStyle(theme.muted)
            .help(label)
            .accessibilityLabel(label)
    }

    static let detailSymbol = "rectangle.righthalf.inset.filled"
    static let inspectorSymbol = "sidebar.right"

    static func detail(_ model: AppModel) -> PaneButton {
        PaneButton(symbol: detailSymbol, label: model.showDetail ? "Collapse overview (⌥⌘F)" : "Show overview (⌥⌘F)") {
            model.showDetail.toggle()
        }
    }

    static func inspector(_ model: AppModel) -> PaneButton {
        PaneButton(symbol: inspectorSymbol, label: model.showInspector ? "Hide session info (⌥⌘I)" : "Show session info (⌥⌘I)") {
            model.showInspector.toggle()
        }
    }
}
