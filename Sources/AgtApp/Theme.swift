import AgtCore
import SwiftUI

/// Jetons de couleur (document UX §8). Seul fichier où une couleur est construite : les vues
/// n'utilisent que `@Environment(\.theme)`.
struct Theme: Equatable {
    let name: String
    /// `faint` : troisième niveau de texte (préfixes répétés, compteurs), au moins 4,5:1 sur `bg`.
    /// `accentFill` : aplat des boutons principaux, lu avec `accentInk` ; `accent` reste la couleur du texte et des icônes.
    let bg, side, panel, raise, line, text, muted, faint, accent, accentFill, accentInk, ok, warn, bad: Color

    // Thèmes sombres (document UX §6) : fond de contenu au niveau de celui que macOS donne à ses propres tableaux
    // (#1E1E1E), pour que l'en-tête de tableau, la ligne choisie et les contrôles natifs se fondent dans le thème ;
    // cadre un cran plus sombre ; texte à 13:1 et texte secondaire à Lc 60 (APCA) sur le fond.
    static let graphite = Theme(
        name: "Carbone",
        bg: .hex(0x1E1E1E), side: .hex(0x181818), panel: .hex(0x272727), raise: .hex(0x313131),
        line: .hex(0x383838), text: .hex(0xE2E2E2), muted: .hex(0xB4B4B4), faint: .hex(0x8A8A8A), accent: .hex(0x62AEFF),
        accentFill: .hex(0x2472E4), accentInk: .hex(0xFFFFFF), ok: .hex(0x56C271), warn: .hex(0xE0A93A), bad: .hex(0xFF7B70))

    static let braise = Theme(
        name: "Braise",
        bg: .hex(0x1F1D1B), side: .hex(0x191715), panel: .hex(0x292624), raise: .hex(0x33302D),
        line: .hex(0x3B3734), text: .hex(0xE6E1DB), muted: .hex(0xB9B3AB), faint: .hex(0x8F8880), accent: .hex(0xF0A565),
        accentFill: .hex(0xB8530F), accentInk: .hex(0xFFFFFF), ok: .hex(0x62C27A), warn: .hex(0xE6BC4B), bad: .hex(0xFF7B70))

    static let clair = Theme(
        name: "Clair",
        bg: .hex(0xF6F7F9), side: .hex(0xECEEF2), panel: .hex(0xFFFFFF), raise: .hex(0xF1F3F6),
        line: .hex(0xDDE1E7), text: .hex(0x16181C), muted: .hex(0x5B6472), faint: .hex(0x666E7B), accent: .hex(0x1F5FD1),
        accentFill: .hex(0x1F5FD1), accentInk: .hex(0xFFFFFF), ok: .hex(0x17804F), warn: .hex(0x8A5800), bad: .hex(0xB3261E))

    var isDark: Bool { name != Theme.clair.name }

    /// Contour d'une carte posée sur le fond. En sombre, l'aplat `panel` suffit à la détacher : un contour `line`, plus
    /// clair que la carte, ajoutait un trait par carte. En clair, la carte blanche garde son filet.
    var cardLine: Color { isDark ? .clear : line }

    /// Trait entre deux zones de la fenêtre (sous la barre d'outils, sous un bandeau en travers du contenu) : la couleur
    /// que macOS donne à ses séparateurs de colonnes, pour qu'ils se rejoignent sans changer de ton. Noir en sombre
    /// (mesuré), très proche de `line` en clair. `line`, plus clair que les surfaces sombres, reste pour l'intérieur
    /// d'une zone : sous la barre d'outils, il se lisait comme une barre blanche.
    var paneLine: Color { isDark ? .black : line }

    /// Couleur d'un ton de puce ou d'état.
    func color(_ tone: Chip.Tone) -> Color {
        switch tone {
        case .neutral: muted
        case .accent: accent
        case .ok: ok
        case .warn: warn
        case .bad: bad
        }
    }

    /// Contraste accru : les filets passent à `muted` (document UX §6).
    func increasedContrast(_ on: Bool) -> Theme {
        guard on else { return self }
        return Theme(name: name, bg: bg, side: side, panel: panel, raise: raise, line: muted, text: text,
                     muted: muted, faint: muted, accent: accent, accentFill: accentFill, accentInk: accentInk,
                     ok: ok, warn: warn, bad: bad)
    }
}

enum ThemeChoice: String, CaseIterable, Identifiable {
    case systeme, graphite, braise, clair
    var id: String { rawValue }
    var label: String {
        switch self {
        case .systeme: return L("Système")
        case .graphite: return "Carbone"
        case .braise: return "Braise"
        case .clair: return L("Clair")
        }
    }

    func resolve(colorScheme: ColorScheme, darkPreference: ThemeChoice) -> Theme {
        switch self {
        case .graphite: return .graphite
        case .braise: return .braise
        case .clair: return .clair
        case .systeme:
            if colorScheme == .light { return .clair }
            return darkPreference == .braise ? .braise : .graphite
        }
    }
}

private extension Color {
    static func hex(_ v: UInt32) -> Color {
        Color(.sRGB, red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255,
              blue: Double(v & 0xFF) / 255, opacity: 1)
    }
}

private struct ThemeKey: EnvironmentKey {
    static let defaultValue = Theme.graphite
}

extension EnvironmentValues {
    var theme: Theme {
        get { self[ThemeKey.self] }
        set { self[ThemeKey.self] = newValue }
    }
}

/// Typographie (document UX §8) : SF Pro pour le texte, SF Mono à chiffres tabulaires pour le reste.
enum Typo {
    static let viewTitle = Font.system(size: 17, weight: .semibold)
    static let sessionTitle = Font.system(size: 20, weight: .semibold)
    static let body = Font.system(size: 13)
    static let secondary = Font.system(size: 12)
    static let section = Font.system(size: 11, weight: .semibold)
    static let mono = Font.system(size: 12, design: .monospaced).monospacedDigit()
    /// Texte fait de chiffres et de mots (« il y a 3 min », « hier 18:02 ») : SF Pro à chiffres tabulaires. Les
    /// colonnes restent alignées sans l'allure de machine à écrire du SF Mono sur des mots.
    static let numbers = Font.system(size: 12).monospacedDigit()
    static let monoSmall = Font.system(size: 11, design: .monospaced).monospacedDigit()
    static let chip = Font.system(size: 11)
}
