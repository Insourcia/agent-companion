import AgtCore
import AgtQuota
import AppKit
import SwiftUI

/// Menu bar icon window, modeled on Agent Burn: header, one tab per profile with what is left
/// of the week, the profile card (verdict, 5 h, week, chart), live sessions, then the buttons.
/// Replaces the former text menu (grey rows, no hierarchy). First version: the content is expected to
/// evolve.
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
                        Label("The daemon is not responding", systemImage: "bolt.horizontal.circle")
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(theme.bad)
                    }
                    // What awaits an action comes before quotas: a forgotten permission blocks a session.
                    if !waiting.isEmpty { waitingSection(waiting) }
                    if model.outdatedSessions > 0 {
                        Button { model.showRestart = true; AppActivation.bringToFront(openWindow) } label: {
                            Label(model.outdatedSessions == 1 ? L("1 session runs an older Claude Code: restart it")
                                  : L(format: "%lld sessions run an older Claude Code: restart them", model.outdatedSessions),
                                  systemImage: "arrow.clockwise.circle")
                                .font(.system(size: 12, weight: .medium)).foregroundStyle(theme.accent)
                        }
                        .buttonStyle(.plain)
                    }
                    PopoverCacheRow(store: model.cacheCountdown)
                    if !model.quotaCards.isEmpty { CurrentSetupView(compact: true) }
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
            // On open, macOS puts keyboard focus on the first control (the profile tabs) and rings it, which reads
            // as a selected state. The popover is driven by the mouse: no focus ring anywhere in it.
            .focusEffectDisabled()
            .frame(maxHeight: 640)
            .fixedSize(horizontal: false, vertical: true)
            Rectangle().fill(theme.line).frame(height: 1)
            footer.padding(.horizontal, 14).padding(.vertical, 12)
        }
        .frame(width: Self.width)
        // Theme background, not a material: the menu bar window follows the menu bar's appearance (dark
        // on a dark wallpaper) rather than the chosen theme, and light-theme text became unreadable there.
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
        let asleep = model.count(.asleep)
        return HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high)
                .frame(width: 28, height: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Agent Companion").font(.system(size: 13, weight: .semibold))
                Text("\(l.count) live · \(asleep) asleep · \(Format.bytes(ram))")
                    .font(.system(size: 11)).foregroundStyle(theme.muted).monospacedDigit()
            }
            Spacer()
            // Threads waiting for a reply, like the menu bar bubble: a click opens the one quiet the longest.
            let awaiting = model.busAwaiting.count
            if awaiting > 0 {
                Button { model.openNextAwaitingThread(); AppActivation.bringToFront(openWindow) } label: {
                    Label("\(awaiting)", systemImage: "bubble.left.and.bubble.right")
                        .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(theme.accent)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(theme.accent.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                // First focusable element of the window: without it, macOS draws the focus ring around it on open.
                .focusEffectDisabled()
                .help(awaiting > 1 ? L(format: "%lld bus threads waiting for your reply", awaiting) : L("1 bus thread waiting for your reply"))
            }
            Circle().fill(model.daemonConnected ? theme.ok : theme.bad).frame(width: 7, height: 7)
                .help(model.daemonConnected ? L("Daemon running") : L("Daemon unreachable"))
                .accessibilityLabel(model.daemonConnected ? L("Daemon running") : L("Daemon unreachable"))
            Menu {
                Button(model.outdatedSessions > 0 ? L(format: "Restart open sessions (%lld outdated)…", model.outdatedSessions)
                       : L("Restart open sessions…")) { model.showRestart = true; AppActivation.bringToFront(openWindow) }
                Divider()
                MenuBarQuotaMenu()
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 14))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("Options").accessibilityLabel("Options")
        }
    }

    /// Sessions waiting for a permission or an answer: a click brings up their tab.
    func waitingSection(_ w: [SessionSummary]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Image(systemName: "hand.raised.fill").font(.system(size: 10)).accessibilityHidden(true)
                Text(w.count == 1 ? "Waiting for your reply" : "Waiting for your replies")
                    .font(.system(size: 11, weight: .semibold)).textCase(.uppercase).tracking(0.5)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if w.count > Self.shownWaiting {
                    Button("See all (\(w.count))") { show(.sessions) }
                        .buttonStyle(.plain).font(.system(size: 11, weight: .medium))
                }
            }
            .foregroundStyle(theme.warn)
            .padding(.horizontal, 8).padding(.top, 2).padding(.bottom, 4)
            ForEach(w.prefix(Self.shownWaiting)) { s in
                Button { model.open(s) } label: {
                    HStack(spacing: 8) {
                        SessionStateIcon(s)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(s.title).font(.system(size: 12.5, weight: .medium)).lineLimit(1).truncationMode(.tail)
                            Text(Waiting.label(s.waitingFor ?? "", since: s.statusSince))
                                .font(.system(size: 10.5)).foregroundStyle(theme.warn).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        if let c = model.promptCaches[s.id] { CacheTimer(cache: c) }
                        Text(s.projectName).font(.system(size: 11)).foregroundStyle(theme.muted).lineLimit(1)
                    }
                }
                .buttonStyle(PopoverRowStyle())
                .help("Go to tab")
                if let ask = model.permissionAsks[s.id] {
                    HStack(spacing: 8) {
                        PermissionAskLine(ask: ask, size: 11)
                        Spacer(minLength: 6)
                        PermissionButtons(ask: ask, compact: true)
                    }
                    .padding(.leading, 34).padding(.trailing, 8).padding(.bottom, 4)
                }
            }
        }
        .padding(6)
        .background(theme.warn.opacity(theme.isDark ? 0.12 : 0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.warn.opacity(0.35)))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder func sessions(_ all: [SessionSummary]) -> some View {
        // Waiting ones have their box above: the list shows the others.
        let l = all.filter { !$0.isWaiting }
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Live sessions").font(.system(size: 11, weight: .semibold)).textCase(.uppercase).tracking(0.5)
                    .foregroundStyle(theme.muted)
                Spacer()
                if all.count > Self.shownSessions {
                    Button("See all (\(all.count))") { show(.sessions) }
                        .buttonStyle(.plain).font(.system(size: 11, weight: .medium)).foregroundStyle(theme.accent)
                }
            }
            .padding(.horizontal, 8).padding(.bottom, 4)
            if all.isEmpty {
                Text("No open session.").font(.system(size: 12)).foregroundStyle(theme.muted).padding(.horizontal, 8)
            }
            ForEach(l.prefix(Self.shownSessions)) { s in
                Button { model.open(s) } label: {
                    HStack(spacing: 8) {
                        SessionStateIcon(s)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(s.title).font(.system(size: 12.5)).lineLimit(1).truncationMode(.tail)
                            Text(s.projectName).font(.system(size: 10.5)).foregroundStyle(theme.muted).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        if s.isStalled, let since = s.noOutputSince {
                            Text(StallDetector.short(since: since)).font(.system(size: 11)).foregroundStyle(theme.warn).monospacedDigit()
                                .help(StallDetector.label(since: since))
                        } else {
                            Text(Format.ago(s.lastMessageAt)).font(.system(size: 11)).foregroundStyle(theme.muted).monospacedDigit()
                        }
                    }
                }
                .buttonStyle(PopoverRowStyle())
                .help("Go to tab")
            }
        }
    }

    var footer: some View {
        HStack(spacing: 8) {
            Button { AppActivation.bringToFront(openWindow) } label: {
                Label("Open Agent Companion", systemImage: "macwindow").frame(maxWidth: .infinity)
            }
            .buttonStyle(PopoverPillStyle()).keyboardShortcut("o")
            SettingsLink { Image(systemName: "gearshape") }
                .buttonStyle(PopoverPillStyle(square: true)).keyboardShortcut(",")
                .help("Settings…").accessibilityLabel("Settings…")
            Button { NSApp.terminate(nil) } label: { Label("Quit", systemImage: "power") }
                .buttonStyle(PopoverPillStyle()).keyboardShortcut("q")
        }
    }

    func show(_ pane: Pane) {
        model.pane = pane
        AppActivation.bringToFront(openWindow)
    }
}

/// One tab per profile, as a pill like Agent Burn, with what is left of the week.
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
                            Text(QuotaText.percent(left.rounded())).monospacedDigit().foregroundStyle(c.tone(theme))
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

}

/// Card of the chosen profile: plan, verdict, both limits side by side and the week's chart.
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
                        Text(QuotaText.readDate(Date(ms: at), now: now)).font(.system(size: 11)).foregroundStyle(theme.muted).monospacedDigit()
                    }
                    .help(card.error ?? L("Time of the last reading"))
                }
            }
            if let v = card.verdict(now: now) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: v.symbol)
                        .font(.system(size: 11)).foregroundStyle(theme.tone(v.level)).accessibilityHidden(true)
                    (Text(v.headline).fontWeight(.semibold).foregroundStyle(v.plainHeadline ? theme.text : theme.tone(v.level))
                        + Text(" " + v.detail).foregroundStyle(theme.muted))
                        .font(.system(size: 12)).monospacedDigit().fixedSize(horizontal: false, vertical: true)
                }
            }
            if card.windows.isEmpty {
                Text(card.error.map { "No reading: \($0)" } ?? "No reading yet. The daemon reads every 5 minutes.")
                    .font(.system(size: 12)).foregroundStyle(theme.muted)
            } else {
                HStack(spacing: 8) {
                    if card.hasSessionLimit {
                        PopoverLimit(title: "5 hours", forecast: session, used: card.win("five_hour")?.utilization,
                                     resetsAt: card.win("five_hour")?.resetsAt.map { Date(ms: $0) }, now: now, cardIsOld: card.isOld(now: now))
                    }
                    PopoverLimit(title: "Week", forecast: weekly, used: card.win("seven_day")?.utilization,
                                 resetsAt: card.win("seven_day")?.resetsAt.map { Date(ms: $0) }, now: now, cardIsOld: card.isOld(now: now))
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
        .accessibilityLabel("Quotas for profile \(card.label)")
    }
}

/// A limit in small: what is left, the gap to the pace and the time until the reset.
private struct PopoverLimit: View {
    @Environment(\.theme) private var theme
    let title: LocalizedStringKey
    let forecast: QuotaForecast?
    let used: Double?
    let resetsAt: Date?
    let now: Date
    /// The card's reading, for a window without a forecast (closed since).
    let cardIsOld: Bool

    var reset: Date? { forecast?.reset ?? resetsAt }
    var old: Bool { forecast?.isOld(at: now) ?? cardIsOld }
    /// nil when the window closed after an old reading: another one may have opened since.
    var remaining: Double? {
        let closed = reset.map { $0 <= now } ?? false
        if old, closed { return nil }
        if let forecast { return forecast.remaining }
        if closed { return 100 }
        return used.map { max(0, min(100, 100 - $0)) }
    }

    var body: some View {
        let behind = !old && (forecast?.runsOut ?? false)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(title).font(.system(size: 10, weight: .semibold)).textCase(.uppercase).tracking(0.5).foregroundStyle(theme.muted)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let reset, reset > now {
                    Text("in \(QuotaText.duration(reset.timeIntervalSince(now)))")
                        .font(.system(size: 10.5)).foregroundStyle(theme.muted).monospacedDigit().lineLimit(1).fixedSize()
                        .help("Resets \(QuotaText.resetDate(reset, now: now))")
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(remaining.map(QuotaText.percent) ?? "—")
                    .font(.system(size: 24, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(old ? theme.muted : behind ? theme.bad : theme.text)
                    .contentTransition(.numericText())
                Text("left").font(.system(size: 11)).foregroundStyle(theme.muted)
            }
            .lineLimit(1).minimumScaleFactor(0.7)
            if let forecast, !old { LimitBadge(forecast: forecast) }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.bg.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// The session the menu bar flame counts down, so the window says which one it is and a click brings up its tab.
/// Absent when that session is waiting for a reply: its row in the box above already carries the timer.
private struct PopoverCacheRow: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @ObservedObject var store: CacheCountdownStore

    var body: some View {
        if let c = store.value, let s = model.session(c.sessionID), !s.isWaiting, let cache = model.promptCaches[s.id] {
            Button { model.open(s) } label: {
                HStack(spacing: 8) {
                    SessionStateIcon(s)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(s.title).font(.system(size: 12.5, weight: .medium)).lineLimit(1).truncationMode(.tail)
                        Text(c.compaction ? "About to be compacted by Claude Code" : "Prompt cache about to expire")
                            .font(.system(size: 10.5)).foregroundStyle(theme.warn).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    CacheTimer(cache: cache)
                    Text(s.projectName).font(.system(size: 11)).foregroundStyle(theme.muted).lineLimit(1)
                }
            }
            .buttonStyle(PopoverRowStyle())
            .help("Go to tab")
            .overlay(alignment: .topTrailing) {
                Button { model.dismissCacheCountdown(s.id) } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(theme.muted)
                }
                .buttonStyle(.plain)
                .help("Dismiss this countdown")
                .accessibilityLabel("Dismiss this countdown")
                .offset(x: 10, y: -10)
            }
            .padding(6)
            .background(theme.warn.opacity(theme.isDark ? 0.12 : 0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.warn.opacity(0.35)))
        }
    }
}

/// Session row: highlighted on hover, like a menu item.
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

/// Window footer buttons, taken from Agent Burn.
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
