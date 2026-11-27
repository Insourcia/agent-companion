import AgtCore
import AgtQuota
import AppKit
import SwiftUI

/// Fenêtre de l'icône de barre des menus, sur le modèle d'Agent Burn : en-tête, un onglet par profil avec ce qui
/// reste de la semaine, la carte du profil (verdict, 5 h, semaine, courbe), les sessions vivantes, puis les boutons.
/// Remplace le menu texte d'avant (lignes grises, sans hiérarchie). Première version : le contenu est appelé à
/// évoluer.
struct MenuBarPopover: View {
    @Environment(\.theme) private var theme
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject var model: AppModel
    @ObservedObject private var store = QuotasStore.shared
    @AppStorage("quotas.profile") private var selectedRaw = 0

    static let width: CGFloat = 400
    static let shownSessions = 6

    var live: [SessionSummary] {
        model.sessions.filter { $0.state.isLive }.sorted { ($0.lastMessageAt ?? 0) > ($1.lastMessageAt ?? 0) }
    }

    static let shownWaiting = 4

    var selected: QuotaCardData? {
        model.quotaCards.first { $0.profileID == Int64(selectedRaw) }
            ?? model.quotaCards.first { !$0.windows.isEmpty } ?? model.quotaCards.first
    }

    var body: some View {
        let l = live
        let waiting = model.waitingSessions
        VStack(spacing: 0) {
            header(l)
                .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !model.daemonConnected {
                        Label("Le démon ne répond pas", systemImage: "bolt.horizontal.circle")
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(theme.bad)
                    }
                    // Ce qui attend un geste passe avant les quotas : une permission oubliée bloque une session.
                    if !waiting.isEmpty { waitingSection(waiting) }
                    if model.quotaCards.count > 1 {
                        PopoverProfileTabs(cards: model.quotaCards, selected: selected?.profileID) { selectedRaw = Int($0) }
                    }
                    if let card = selected {
                        TimelineView(.periodic(from: .now, by: 30)) { ctx in
                            PopoverQuotaCard(card: card, readings: store.readings[card.profileID] ?? [:], now: ctx.date)
                        }
                    }
                    sessions(l)
                }
                .padding(.horizontal, 14).padding(.bottom, 14)
            }
            .scrollIndicators(.never)
            .frame(maxHeight: 640)
            .fixedSize(horizontal: false, vertical: true)
            Rectangle().fill(theme.line).frame(height: 1)
            footer.padding(.horizontal, 14).padding(.vertical, 12)
        }
        .frame(width: Self.width)
        // Fond du thème, pas un matériau : la fenêtre de la barre des menus suit l'apparence de la barre (sombre
        // sur un fond d'écran sombre) et non le thème choisi, et un texte de thème clair y devenait illisible.
        .background(theme.bg)
        .environment(\.colorScheme, theme.isDark ? .dark : .light)
        .foregroundStyle(theme.text)
        .tint(theme.accent)
        .task {
            model.refreshQuotas()
            if let db = model.openDB() { await store.reloadReadings(db) }
        }
    }

    func header(_ l: [SessionSummary]) -> some View {
        let ram = l.reduce(Int64(0)) { $0 + ($1.rssBytes ?? 0) }
        let asleep = model.sessions.filter { $0.state == .endormie }.count
        return HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high)
                .frame(width: 28, height: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Agent Companion").font(.system(size: 13, weight: .semibold))
                Text("\(l.count) vivantes · \(asleep) endormies · \(Format.bytes(ram))")
                    .font(.system(size: 11)).foregroundStyle(theme.muted).monospacedDigit()
            }
            Spacer()
            if model.busUnread > 0 {
                Button { show(.fils) } label: {
                    Label("\(model.busUnread)", systemImage: "bubble.left.and.bubble.right")
                        .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(theme.accent)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(theme.accent.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                // Premier élément focalisable de la fenêtre : sans ça, macOS l'entoure de l'anneau de focus à l'ouverture.
                .focusEffectDisabled()
                .help(model.busUnread > 1 ? "\(model.busUnread) messages du bus non lus" : "1 message du bus non lu")
            }
            Circle().fill(model.daemonConnected ? theme.ok : theme.bad).frame(width: 7, height: 7)
                .help(model.daemonConnected ? L("Démon actif") : L("Démon injoignable"))
                .accessibilityLabel(model.daemonConnected ? L("Démon actif") : L("Démon injoignable"))
            Menu {
                MenuBarQuotaMenu()
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 14))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("Options").accessibilityLabel("Options")
        }
    }

    /// Sessions qui attendent une permission ou une réponse : un clic amène leur onglet.
    func waitingSection(_ w: [SessionSummary]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Image(systemName: "hand.raised.fill").font(.system(size: 10)).accessibilityHidden(true)
                Text(w.count == 1 ? "Attend ta réponse" : "Attendent ta réponse")
                    .font(.system(size: 11, weight: .semibold)).textCase(.uppercase).tracking(0.5)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if w.count > Self.shownWaiting {
                    Button("Tout voir (\(w.count))") { show(.sessions) }
                        .buttonStyle(.plain).font(.system(size: 11, weight: .medium))
                }
            }
            .foregroundStyle(theme.warn)
            .padding(.horizontal, 8).padding(.top, 2).padding(.bottom, 4)
            ForEach(w.prefix(Self.shownWaiting)) { s in
                Button { model.open(s) } label: {
                    HStack(spacing: 8) {
                        SessionStateIcon(state: s.state, lastMessageAt: s.lastMessageAt, waitingFor: s.waitingFor, statusSince: s.statusSince)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(s.title).font(.system(size: 12.5, weight: .medium)).lineLimit(1).truncationMode(.tail)
                            Text(Waiting.label(s.waitingFor ?? "", since: s.statusSince))
                                .font(.system(size: 10.5)).foregroundStyle(theme.warn).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Text(s.projectName).font(.system(size: 11)).foregroundStyle(theme.muted).lineLimit(1)
                    }
                }
                .buttonStyle(PopoverRowStyle())
                .help("Aller à l'onglet")
            }
        }
        .padding(6)
        .background(theme.warn.opacity(theme.isDark ? 0.12 : 0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.warn.opacity(0.35)))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder func sessions(_ all: [SessionSummary]) -> some View {
        // Celles qui attendent ont leur encadré au-dessus : la liste montre les autres.
        let l = all.filter { !$0.isWaiting }
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Sessions vivantes").font(.system(size: 11, weight: .semibold)).textCase(.uppercase).tracking(0.5)
                    .foregroundStyle(theme.muted)
                Spacer()
                if all.count > Self.shownSessions {
                    Button("Tout voir (\(all.count))") { show(.sessions) }
                        .buttonStyle(.plain).font(.system(size: 11, weight: .medium)).foregroundStyle(theme.accent)
                }
            }
            .padding(.horizontal, 8).padding(.bottom, 4)
            if all.isEmpty {
                Text("Aucune session ouverte.").font(.system(size: 12)).foregroundStyle(theme.muted).padding(.horizontal, 8)
            }
            ForEach(l.prefix(Self.shownSessions)) { s in
                Button { model.open(s) } label: {
                    HStack(spacing: 8) {
                        SessionStateIcon(state: s.state, lastMessageAt: s.lastMessageAt, waitingFor: s.waitingFor, statusSince: s.statusSince)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(s.title).font(.system(size: 12.5)).lineLimit(1).truncationMode(.tail)
                            Text(s.projectName).font(.system(size: 10.5)).foregroundStyle(theme.muted).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Text(Format.ago(s.lastMessageAt)).font(.system(size: 11)).foregroundStyle(theme.muted).monospacedDigit()
                    }
                }
                .buttonStyle(PopoverRowStyle())
                .help("Aller à l'onglet")
            }
        }
    }

    var footer: some View {
        HStack(spacing: 8) {
            Button { AppActivation.bringToFront(openWindow) } label: {
                Label("Ouvrir Agent Companion", systemImage: "macwindow").frame(maxWidth: .infinity)
            }
            .buttonStyle(PopoverPillStyle()).keyboardShortcut("o")
            SettingsLink { Image(systemName: "gearshape") }
                .buttonStyle(PopoverPillStyle(square: true)).keyboardShortcut(",")
                .help("Réglages…").accessibilityLabel("Réglages…")
            Button { NSApp.terminate(nil) } label: { Label("Quitter", systemImage: "power") }
                .buttonStyle(PopoverPillStyle()).keyboardShortcut("q")
        }
    }

    func show(_ pane: Pane) {
        model.pane = pane
        AppActivation.bringToFront(openWindow)
    }
}

/// Un onglet par profil, en pastille comme Agent Burn, avec ce qui reste de la semaine.
private struct PopoverProfileTabs: View {
    @Environment(\.theme) private var theme
    @Namespace private var pill
    let cards: [QuotaCardData]
    let selected: Int64?
    let pick: (Int64) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(cards) { c in
                let on = c.profileID == selected
                Button { withAnimation(.snappy(duration: 0.25)) { pick(c.profileID) } } label: {
                    HStack(spacing: 6) {
                        Text(c.label).lineLimit(1).truncationMode(.tail)
                        if let left = c.weeklyLeft {
                            Text(QuotaText.percent(left.rounded())).monospacedDigit().foregroundStyle(tone(c, left))
                        }
                    }
                    .font(.system(size: 12, weight: on ? .semibold : .medium))
                    .foregroundStyle(on ? theme.text : theme.muted)
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
                    .background {
                        if on {
                            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(theme.panel)
                                .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                                .matchedGeometryEffect(id: "pill", in: pill)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(theme.raise.opacity(0.8), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    func tone(_ c: QuotaCardData, _ left: Double) -> Color {
        let old = c.readAt.map { nowMs() - $0 > 3_600_000 } ?? true
        let behind = c.forecast("seven_day")?.behindPace ?? false
        return old ? theme.muted : left < 15 || behind ? theme.bad : left < 35 ? theme.warn : theme.ok
    }
}

/// Carte du profil choisi : offre, verdict, les deux limites côte à côte et la courbe de la semaine.
private struct PopoverQuotaCard: View {
    @Environment(\.theme) private var theme
    let card: QuotaCardData
    let readings: [String: [QuotaReading]]
    let now: Date

    var weekly: QuotaForecast? { card.forecast("seven_day") }
    var session: QuotaForecast? { card.session(now: now) }

    func samples(_ f: QuotaForecast) -> [QuotaSample] { QuotaCurve.samples(readings[f.window] ?? [], forecast: f) }
    func earlier(_ f: QuotaForecast) -> [QuotaSample] { QuotaCurve.earlier(readings[f.window] ?? [], forecast: f) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(card.title).font(.system(size: 13, weight: .semibold))
                Text(card.label).font(.system(size: 11, weight: .medium)).foregroundStyle(theme.muted)
                    .padding(.horizontal, 7).padding(.vertical, 2).background(theme.raise, in: Capsule())
                Spacer()
                if let at = card.readAt {
                    HStack(spacing: 5) {
                        Circle().fill(card.error == nil && nowMs() - at < 15 * 60_000 ? theme.ok : theme.warn).frame(width: 6, height: 6)
                        Text(QuotaText.format(Date(ms: at), "HH:mm")).font(.system(size: 11)).foregroundStyle(theme.muted).monospacedDigit()
                    }
                    .help(card.error ?? L("Heure du dernier relevé"))
                }
            }
            if let v = QuotaVerdicts.verdict(session: session, weekly: weekly, now: now) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: v.atRisk ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 11)).foregroundStyle(v.atRisk ? theme.bad : theme.ok).accessibilityHidden(true)
                    (Text(v.headline).fontWeight(.semibold).foregroundStyle(v.atRisk ? theme.bad : theme.text)
                        + Text(" " + v.detail).foregroundStyle(theme.muted))
                        .font(.system(size: 12)).monospacedDigit().fixedSize(horizontal: false, vertical: true)
                }
            }
            if card.windows.isEmpty {
                Text(card.error.map { "Pas de relevé : \($0)" } ?? "Pas encore de relevé. Le démon relève toutes les 5 minutes.")
                    .font(.system(size: 12)).foregroundStyle(theme.muted)
            } else {
                HStack(spacing: 8) {
                    if card.hasSessionLimit {
                        PopoverLimit(title: "5 heures", forecast: session, used: card.win("five_hour")?.utilization,
                                     resetsAt: card.win("five_hour")?.resetsAt.map { Date(ms: $0) }, now: now)
                    }
                    PopoverLimit(title: "Semaine", forecast: weekly, used: card.win("seven_day")?.utilization,
                                 resetsAt: card.win("seven_day")?.resetsAt.map { Date(ms: $0) }, now: now)
                }
                if let weekly {
                    QuotaChartView(forecast: weekly, samples: samples(weekly), earlier: earlier(weekly), tint: theme.accent, now: now, height: 84, compact: true)
                }
            }
            if let a = card.advice {
                Label(LocalizedStringKey(a), systemImage: "arrow.left.arrow.right")
                    .font(.system(size: 11.5)).foregroundStyle(theme.warn).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .background(theme.panel.opacity(0.55), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.cardLine))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Quotas du profil \(card.label)")
    }
}

/// Une limite en petit : ce qui reste, l'écart au rythme et le temps avant la réinitialisation.
private struct PopoverLimit: View {
    @Environment(\.theme) private var theme
    let title: LocalizedStringKey
    let forecast: QuotaForecast?
    let used: Double?
    let resetsAt: Date?
    let now: Date

    var reset: Date? { forecast?.reset ?? resetsAt }
    var remaining: Double? {
        if let forecast { return forecast.remaining }
        if reset.map({ $0 <= now }) ?? false { return 100 }
        return used.map { max(0, min(100, 100 - $0)) }
    }

    var body: some View {
        let behind = (forecast?.paceDelta ?? 0) < -0.05
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(title).font(.system(size: 10, weight: .semibold)).textCase(.uppercase).tracking(0.5).foregroundStyle(theme.muted)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let reset, reset > now {
                    Text("dans \(QuotaText.duration(reset.timeIntervalSince(now)))")
                        .font(.system(size: 10.5)).foregroundStyle(theme.muted).monospacedDigit().lineLimit(1).fixedSize()
                        .help("Réinitialisation \(QuotaText.resetDate(reset, now: now))")
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(remaining.map(QuotaText.percent) ?? "—")
                    .font(.system(size: 24, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(behind ? theme.bad : theme.text)
                    .contentTransition(.numericText())
                Text("restants").font(.system(size: 11)).foregroundStyle(theme.muted)
            }
            .lineLimit(1).minimumScaleFactor(0.7)
            if let d = forecast?.paceDelta { PaceBadge(delta: d) }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.bg.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// Ligne de session : surlignée au survol, comme une ligne de menu.
private struct PopoverRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Row(configuration: configuration) }

    struct Row: View {
        @Environment(\.theme) private var theme
        let configuration: ButtonStyle.Configuration
        @State private var hovering = false
        var body: some View {
            configuration.label
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(hovering || configuration.isPressed ? theme.raise : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

/// Boutons du pied de la fenêtre, repris d'Agent Burn.
private struct PopoverPillStyle: ButtonStyle {
    var square = false
    func makeBody(configuration: Configuration) -> some View { Pill(configuration: configuration, square: square) }

    struct Pill: View {
        @Environment(\.theme) private var theme
        let configuration: ButtonStyle.Configuration
        let square: Bool
        @State private var hovering = false
        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, square ? 0 : 12).padding(.vertical, 8)
                .frame(width: square ? 34 : nil)
                .background(hovering || configuration.isPressed ? theme.raise : theme.raise.opacity(0.55),
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(theme.line))
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
    }
}
