import AgtCore
import AgtQuota
import AppKit
import SwiftUI

/// Quotas dans la barre de menus, repris d'Agent Burn Custom (un fork d'Agent Burn) : à la place de
/// l'icône, ce qui reste de la semaine pour un ou deux profils, chacun précédé d'un point de rythme, vert en
/// avance sur un rythme régulier jusqu'à la réinitialisation, rouge en retard, gris quand le relevé a plus d'une
/// heure. Deux profils s'empilent sur deux lignes pour rester étroits.
///
/// Réglage `menubar.quotas` (menu de la barre › Barre de menus) : vide = automatique (un profil par compte,
/// ceux qui ont un relevé), `icone` = l'icône seule, sinon les identifiants des profils choisis, de haut en bas
/// (`MenuBarSelection`).
enum MenuBarQuota {
    static let limit = MenuBarSelection.limit
    static let settingKey = "menubar.quotas"
    static let iconOnly = MenuBarSelection.iconOnly

    struct Reading: Equatable {
        var label: String
        /// Ce qui reste de la semaine, en pour cent.
        var remaining: Double?
        /// Ce qui reste moins un rythme régulier, en points : négatif en retard.
        var pace: Double?
        var stale: Bool
        var behind: Bool? { pace.map { $0 < -0.05 } }
    }

    /// Profils affichés, de haut en bas, dans l'ordre choisi.
    static func displayed(_ cards: [QuotaCardData], saved: String) -> [QuotaCardData] {
        let ids = MenuBarSelection.displayed(available: cards.map(\.profileID), saved: saved) { automatic(cards).map(\.profileID) }
        return ids.compactMap { id in cards.first { $0.profileID == id } }
    }

    /// Automatique : un profil par compte (deux profils du même compte ont les mêmes quotas), parmi ceux qui ont un
    /// relevé, dans l'ordre des onglets de la vue Quotas.
    static func automatic(_ cards: [QuotaCardData]) -> [QuotaCardData] {
        var kept: [QuotaCardData] = []
        for c in cards where !c.windows.isEmpty {
            if kept.contains(where: { k in c.sameAccountAs.contains(k.label) || (k.accountEmail != nil && k.accountEmail == c.accountEmail) }) { continue }
            kept.append(c)
        }
        return kept
    }

    static func reading(_ c: QuotaCardData, now: Date) -> Reading {
        let stale = c.readAt.map { now.timeIntervalSince(Date(ms: $0)) > 3_600 } ?? true
        guard let w = c.win("seven_day") else { return Reading(label: c.label, remaining: nil, pace: nil, stale: stale) }
        // Semaine réinitialisée depuis le relevé : tout est disponible, le rythme repart de zéro.
        if let r = w.resetsAt, Date(ms: r) <= now { return Reading(label: c.label, remaining: 100, pace: nil, stale: stale) }
        let f = c.forecast("seven_day")
        return Reading(label: c.label, remaining: f?.remaining ?? max(0, min(100, 100 - w.utilization)), pace: f?.paceDelta, stale: stale)
    }

    static func accessibility(_ rs: [Reading], waiting: Int = 0) -> String {
        var parts: [String] = []
        if waiting == 1 { parts.append(L("1 session attend ta réponse")) }
        if waiting > 1 { parts.append(L(format: "%lld sessions attendent ta réponse", waiting)) }
        parts += rs.map { r in
            let left = r.remaining.map { L(format: "%lld pour cent restants sur la semaine", Int($0.rounded())) } ?? L("pas de relevé")
            let pace = r.stale ? L(", relevé ancien") : r.behind == true ? L(", en retard sur le rythme") : r.behind == false ? L(", en avance sur le rythme") : ""
            return L(format: "%@ : %@%@", r.label, left, pace)
        }
        return parts.isEmpty ? "Agent Companion" : "Agent Companion, " + parts.joined(separator: " ; ")
    }
}

/// Libellé de l'icône de barre des menus : les quotas, ou l'icône quand il n'y a rien à montrer.
struct MenuBarLabel: View {
    @ObservedObject var model: AppModel
    @AppStorage(MenuBarQuota.settingKey) private var saved = ""
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // Pas de TimelineView : dans un libellé de MenuBarExtra, elle invalide l'élément de barre en continu
        // (constaté dans Agent Burn). Le libellé suit les relevés, rafraîchis par le démon toutes les 5 min.
        let readings = MenuBarQuota.displayed(model.quotaCards, saved: saved).map { MenuBarQuota.reading($0, now: Date()) }
        // Une session qui attend une permission ou une réponse se signale par une main orange et leur nombre,
        // devant les quotas : c'est le seul signal de la barre qui appelle un geste.
        let waiting = model.waitingSessions.count
        if readings.isEmpty && waiting == 0 {
            Image(nsImage: Self.lantern).accessibilityLabel("Agent Companion")
        } else {
            Image(nsImage: render(readings, waiting: waiting)).accessibilityLabel(MenuBarQuota.accessibility(readings, waiting: waiting))
        }
    }

    /// Glyphe de la barre des menus : la lanterne de l'icône, en gabarit monochrome (macOS choisit sa couleur), avec
    /// l'invite découpée dans le verre. Jamais l'icône réduite : ses couleurs ne tiennent pas à 18 points.
    static let lantern: NSImage = {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            NSColor.black.setStroke(); NSColor.black.setFill()
            let handle = NSBezierPath()
            handle.appendArc(withCenter: NSPoint(x: 9, y: 4.6), radius: 2.3, startAngle: 180, endAngle: 0, clockwise: false)
            handle.lineWidth = 1.3; handle.lineCapStyle = .round; handle.stroke()
            NSBezierPath(roundedRect: NSRect(x: 5.4, y: 4.4, width: 7.2, height: 1.7), xRadius: 0.6, yRadius: 0.6).fill()
            NSBezierPath(roundedRect: NSRect(x: 5, y: 6.6, width: 8, height: 7.6), xRadius: 1.6, yRadius: 1.6).fill()
            NSBezierPath(roundedRect: NSRect(x: 4.4, y: 14.6, width: 9.2, height: 1.8), xRadius: 0.8, yRadius: 0.8).fill()
            NSGraphicsContext.current?.compositingOperation = .clear
            let prompt = NSBezierPath()
            prompt.move(to: NSPoint(x: 6.9, y: 8.5)); prompt.line(to: NSPoint(x: 8.9, y: 10.2)); prompt.line(to: NSPoint(x: 6.9, y: 11.9))
            prompt.move(to: NSPoint(x: 9.9, y: 11.9)); prompt.line(to: NSPoint(x: 11.3, y: 11.9))
            prompt.lineWidth = 1.25; prompt.lineCapStyle = .round; prompt.lineJoinStyle = .round; prompt.stroke()
            return true
        }
        img.isTemplate = true
        return img
    }()

    /// La barre des menus rend le texte d'un libellé en gabarit monochrome : on dessine une image pour garder les points en couleur.
    @MainActor private func render(_ readings: [MenuBarQuota.Reading], waiting: Int) -> NSImage {
        let renderer = ImageRenderer(content: MenuBarValues(readings: readings, waiting: waiting, scheme: scheme))
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        let image = renderer.nsImage ?? NSImage()
        image.isTemplate = false
        return image
    }
}

private struct MenuBarValues: View {
    let readings: [MenuBarQuota.Reading]
    var waiting = 0
    let scheme: ColorScheme
    private var neutral: Color { scheme == .dark ? .white : .black }
    /// Orange système, lisible sur une barre claire comme sombre.
    private var attention: Color { scheme == .dark ? Color(red: 1, green: 0.62, blue: 0.04) : Color(red: 0.93, green: 0.5, blue: 0) }

    var body: some View {
        let stacked = readings.count > 1
        HStack(spacing: 5) {
            if waiting > 0 {
                HStack(spacing: 2) {
                    Image(systemName: "hand.raised.fill").font(.system(size: 11, weight: .semibold))
                    Text("\(waiting)").font(.system(size: 12, weight: .semibold)).monospacedDigit()
                }
                .foregroundStyle(attention)
            }
            if !readings.isEmpty {
                VStack(alignment: .trailing, spacing: -1) {
                    ForEach(readings.indices, id: \.self) { i in value(readings[i], size: stacked ? 9 : 13) }
                }
            }
        }
        .fixedSize()
        .environment(\.colorScheme, scheme)
    }

    private func value(_ r: MenuBarQuota.Reading, size: CGFloat) -> some View {
        let dot: Color = r.stale ? .gray
            : r.behind == true ? Color(red: 1, green: 0.3, blue: 0.28)
            : r.behind == false ? Color(red: 0.25, green: 0.82, blue: 0.4) : .clear
        return HStack(spacing: 3) {
            Circle().fill(dot).frame(width: size * 0.55, height: size * 0.55)
            Text(r.remaining.map { "\(Int($0.rounded()))%" } ?? "–")
                .font(.system(size: size, weight: .regular)).monospacedDigit()
                .foregroundStyle(neutral)
        }
    }
}

/// Choix de la barre de menus, dans le menu de l'icône : automatique, l'icône seule, ou un ou deux profils, et leur
/// ordre. Un profil coché s'ajoute en bas ; « Inverser l'ordre » échange les deux lignes en un clic (Agent Burn
/// Custom, 3727b20 puis dd954cc).
struct MenuBarQuotaMenu: View {
    @EnvironmentObject var model: AppModel
    @AppStorage(MenuBarQuota.settingKey) private var saved = ""

    var body: some View {
        let shown = MenuBarQuota.displayed(model.quotaCards, saved: saved).map(\.profileID)
        Menu("Barre de menus") {
            Toggle("Automatique (un profil par compte)", isOn: Binding(get: { saved.isEmpty }, set: { if $0 { saved = "" } }))
            Toggle("Icône seule", isOn: Binding(get: { saved == MenuBarQuota.iconOnly }, set: { saved = $0 ? MenuBarQuota.iconOnly : "" }))
            Divider()
            ForEach(model.quotaCards) { c in
                let on = shown.contains(c.profileID)
                Toggle(label(c, shown: shown), isOn: Binding(get: { on }, set: { want in
                    saved = MenuBarSelection.toggled(c.profileID, on: want, displayed: shown, saved: saved)
                }))
                .disabled(!on && shown.count >= MenuBarQuota.limit)
            }
            if let swapped = MenuBarSelection.swapped(displayed: shown) {
                Divider()
                Button("Inverser l'ordre") { saved = swapped }
            }
        }
    }

    /// Nom du profil et son offre, puis sa ligne quand deux valeurs s'empilent : dans la barre, elles ne portent
    /// pas de nom.
    func label(_ c: QuotaCardData, shown: [Int64]) -> String {
        let name = c.label + (c.plan.map { " (Claude \($0))" } ?? "")
        guard shown.count == 2, let row = shown.firstIndex(of: c.profileID) else { return name }
        return name + " · " + (row == 0 ? L("en haut") : L("en bas"))
    }
}
