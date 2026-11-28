import AgtCore
import SwiftUI

/// Color tokens (UX document §8). The only file where a color is built: views
/// only use `@Environment(\.theme)`.
struct Theme: Equatable {
    let name: String
    /// `faint`: third text level (repeated prefixes, counters), at least 4.5:1 on `bg`.
    /// `accentFill`: fill of primary buttons, read with `accentInk`; `accent` stays the color of text and icons.
    let bg, side, panel, raise, line, text, muted, faint, accent, accentFill, accentInk, ok, warn, bad: Color

    // Dark themes (UX document §6): content background at the level macOS gives its own tables
    // (#1E1E1E), so that the table header, the selected row and native controls blend into the theme;
    // frame one step darker; text at 13:1 and secondary text at Lc 60 (APCA) on the background.
    static let graphite = Theme(
        name: "Carbone",
        bg: .hex(0x1E1E1E), side: .hex(0x181818), panel: .hex(0x272727), raise: .hex(0x313131),
        line: .hex(0x383838), text: .hex(0xE2E2E2), muted: .hex(0xB4B4B4), faint: .hex(0x8A8A8A), accent: .hex(0x62AEFF),
        accentFill: .hex(0x2472E4), accentInk: .hex(0xFFFFFF), ok: .hex(0x56C271), warn: .hex(0xE0A93A), bad: .hex(0xFF7B70))

    static let ember = Theme(
        name: "Braise",
        bg: .hex(0x1F1D1B), side: .hex(0x191715), panel: .hex(0x292624), raise: .hex(0x33302D),
        line: .hex(0x3B3734), text: .hex(0xE6E1DB), muted: .hex(0xB9B3AB), faint: .hex(0x8F8880), accent: .hex(0xF0A565),
        accentFill: .hex(0xB8530F), accentInk: .hex(0xFFFFFF), ok: .hex(0x62C27A), warn: .hex(0xE6BC4B), bad: .hex(0xFF7B70))

    static let light = Theme(
        name: "Clair",
        bg: .hex(0xF6F7F9), side: .hex(0xECEEF2), panel: .hex(0xFFFFFF), raise: .hex(0xF1F3F6),
        line: .hex(0xDDE1E7), text: .hex(0x16181C), muted: .hex(0x5B6472), faint: .hex(0x666E7B), accent: .hex(0x1F5FD1),
        accentFill: .hex(0x1F5FD1), accentInk: .hex(0xFFFFFF), ok: .hex(0x17804F), warn: .hex(0x8A5800), bad: .hex(0xB3261E))

    var isDark: Bool { name != Theme.light.name }

    /// Outline of a card on the background. In dark mode, the `panel` fill is enough to set it apart: a `line`
    /// outline, lighter than the card, added a stroke per card. In light mode, the white card keeps its hairline.
    var cardLine: Color { isDark ? .clear : line }

    /// Line between two areas of the window (under the toolbar, under a banner across the content): the color
    /// macOS gives its column separators, so they join without changing tone. Black in dark mode
    /// (measured), very close to `line` in light mode. `line`, lighter than dark surfaces, stays for the inside
    /// of an area: under the toolbar, it read as a white bar.
    var paneLine: Color { isDark ? .black : line }

    /// Color of a badge or state tone.
    func color(_ tone: Chip.Tone) -> Color {
        switch tone {
        case .neutral: muted
        case .accent: accent
        case .ok: ok
        case .warn: warn
        case .bad: bad
        }
    }

    /// Increased contrast: hairlines switch to `muted` (UX document §6).
    func increasedContrast(_ on: Bool) -> Theme {
        guard on else { return self }
        return Theme(name: name, bg: bg, side: side, panel: panel, raise: raise, line: muted, text: text,
                     muted: muted, faint: muted, accent: accent, accentFill: accentFill, accentInk: accentInk,
                     ok: ok, warn: warn, bad: bad)
    }
}

enum ThemeChoice: String, CaseIterable, Identifiable {
    case system = "systeme", graphite, ember = "braise", light = "clair"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .system: return L("System")
        case .graphite: return "Carbone"
        case .ember: return "Braise"
        case .light: return L("Light")
        }
    }

    func resolve(colorScheme: ColorScheme, darkPreference: ThemeChoice) -> Theme {
        switch self {
        case .graphite: return .graphite
        case .ember: return .ember
        case .light: return .light
        case .system:
            if colorScheme == .light { return .light }
            return darkPreference == .ember ? .ember : .graphite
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

/// Typography (UX document §8): SF Pro for text, SF Mono with tabular figures for the rest.
enum Typo {
    static let viewTitle = Font.system(size: 17, weight: .semibold)
    static let sessionTitle = Font.system(size: 20, weight: .semibold)
    static let body = Font.system(size: 13)
    static let secondary = Font.system(size: 12)
    static let section = Font.system(size: 11, weight: .semibold)
    static let mono = Font.system(size: 12, design: .monospaced).monospacedDigit()
    /// Text made of digits and words ("il y a 3 min", "hier 18:02"): SF Pro with tabular figures. The
    /// columns stay aligned without the typewriter look of SF Mono on words.
    static let numbers = Font.system(size: 12).monospacedDigit()
    static let monoSmall = Font.system(size: 11, design: .monospaced).monospacedDigit()
    static let chip = Font.system(size: 11)
}
