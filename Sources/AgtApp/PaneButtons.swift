import SwiftUI

/// Boutons qui replient et rouvrent la fiche et les infos session, dans les zones elles-mêmes plutôt que dans la
/// barre d'outils. Chaque zone se replie depuis son en-tête ; le bouton qui rouvre une zone repliée se met au bord
/// de la dernière zone visible avant elle. La liste ne se replie jamais : il reste toujours un endroit d'où rouvrir.
/// Une zone garde la même icône pour se replier et se rouvrir, comme le bouton de barre latérale de macOS.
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
        PaneButton(symbol: detailSymbol, label: model.showDetail ? "Replier la fiche (⌥⌘F)" : "Afficher la fiche (⌥⌘F)") {
            model.showDetail.toggle()
        }
    }

    static func inspector(_ model: AppModel) -> PaneButton {
        PaneButton(symbol: inspectorSymbol, label: model.showInspector ? "Masquer les infos session (⌥⌘I)" : "Afficher les infos session (⌥⌘I)") {
            model.showInspector.toggle()
        }
    }
}
