import AgtCore
import AgtQuota
import AppKit
import SwiftUI

/// Quotas in the menu bar, taken from Agent Burn Custom (a fork of Agent Burn): instead of
/// the icon, what is left of the week for one or two profiles, each preceded by a dot that follows the profile
/// card's verdict: green when both limits last until their reset at this pace, orange when it is tight, red when one runs out before,
/// grey when the reading is more than an hour old. Two profiles stack on two lines to stay narrow.
///
/// `menubar.quotas` setting (bar menu › Menu bar): empty = automatic (one profile per account,
/// those with a reading), `icone` = the icon alone, otherwise the identifiers of the chosen profiles, top to bottom
/// (`MenuBarSelection`).
enum MenuBarQuota {
    static let limit = MenuBarSelection.limit
    static let settingKey = "menubar.quotas"
    static let iconOnly = MenuBarSelection.iconOnly

    struct Reading: Equatable {
        var label: String
        /// What is left of the week, in percent.
        var remaining: Double?
        /// The card's verdict: a limit runs out, it is tight, or both last; nil without a forecast.
        var level: QuotaVerdict.Level?
        var stale: Bool
    }

    /// Displayed profiles, top to bottom, in the chosen order.
    static func displayed(_ cards: [QuotaCardData], saved: String) -> [QuotaCardData] {
        let ids = MenuBarSelection.displayed(available: cards.map(\.profileID), saved: saved) { automatic(cards).map(\.profileID) }
        return ids.compactMap { id in cards.first { $0.profileID == id } }
    }

    /// Automatic: one profile per account (two profiles of the same account have the same quotas), among those with a
    /// reading, in the order of the Quotas view tabs.
    static func automatic(_ cards: [QuotaCardData]) -> [QuotaCardData] {
        var kept: [QuotaCardData] = []
        for c in cards where !c.windows.isEmpty {
            if kept.contains(where: { k in c.sameAccountAs.contains(k.label) || (k.accountEmail != nil && k.accountEmail == c.accountEmail) }) { continue }
            kept.append(c)
        }
        return kept
    }

    static func reading(_ c: QuotaCardData, now: Date) -> Reading {
        let stale = c.isOld(now: now)
        guard let w = c.win("seven_day") else { return Reading(label: c.label, remaining: nil, level: nil, stale: stale) }
        // Week reset since the reading: everything is available, the pace starts again from zero.
        if let r = w.resetsAt, Date(ms: r) <= now { return Reading(label: c.label, remaining: 100, level: .ok, stale: stale) }
        let f = c.forecast("seven_day")
        // On an old reading, the only verdict left is a limit used up until a reset still to come.
        let verdict = c.verdict(now: now)
        return Reading(label: c.label, remaining: f?.remaining ?? max(0, min(100, 100 - w.utilization)), level: verdict?.level, stale: stale && verdict?.level != .risk)
    }

    static func accessibility(_ rs: [Reading], waiting: Int = 0, awaiting: Int = 0, countdown: CacheCountdown? = nil) -> String {
        var parts: [String] = []
        if let c = countdown {
            let left = CacheUrgency.clock(TimeInterval(c.seconds))
            parts.append(c.compaction ? L(format: "%@ is compacted in %@", c.title, left) : L(format: "prompt cache of %@ expires in %@", c.title, left))
        }
        if waiting == 1 { parts.append(L("1 session is waiting for your reply")) }
        if waiting > 1 { parts.append(L(format: "%lld sessions are waiting for your reply", waiting)) }
        if awaiting == 1 { parts.append(L("1 bus thread waiting for your reply")) }
        if awaiting > 1 { parts.append(L(format: "%lld bus threads waiting for your reply", awaiting)) }
        parts += rs.map { r in
            let left = r.remaining.map { L(format: "%lld percent left this week", Int($0.rounded())) } ?? L("no reading")
            let pace = r.stale ? L(", old reading") : r.level == .risk ? L(", at risk") : r.level == .tight ? L(", tight") : r.level == .ok ? L(", on track") : ""
            return L(format: "%@: %@%@", r.label, left, pace)
        }
        return parts.isEmpty ? "Agent Companion" : "Agent Companion, " + parts.joined(separator: " ; ")
    }
}

/// Whether the terminal is the active application, kept up to date by macOS on each application change.
@MainActor
final class TerminalInFront: ObservableObject {
    static let shared = TerminalInFront()
    /// Hides the hand and the flame while the terminal is in front: its toolbelt panel already shows the waiting
    /// sessions and the cache countdowns. Off by default, for those who do not have this panel open.
    static let settingKey = "menubar.hideAlertsInTerminal"

    @Published private(set) var value: Bool

    private init() {
        value = TerminalApps.contains(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let inFront = TerminalApps.contains(app?.bundleIdentifier)
            // Published only when it changes: each publication redraws the bar item.
            MainActor.assumeIsolated { if let self, self.value != inFront { self.value = inFront } }
        }
    }
}

/// Menu bar icon label: the quotas, or the icon when there is nothing to show.
struct MenuBarLabel: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var countdownStore: CacheCountdownStore
    @ObservedObject private var terminal = TerminalInFront.shared

    init(model: AppModel) {
        self.model = model
        countdownStore = model.cacheCountdown
    }
    @AppStorage(MenuBarQuota.settingKey) private var saved = ""
    @AppStorage(TerminalInFront.settingKey) private var hideInTerminal = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // No TimelineView: in a MenuBarExtra label, it invalidates the bar item continuously
        // (seen in Agent Burn). The label follows the readings, refreshed by the daemon every 5 min.
        let readings = MenuBarQuota.displayed(model.quotaCards, saved: saved).map { MenuBarQuota.reading($0, now: Date()) }
        // A session waiting for a permission or an answer shows up as an orange hand and their count,
        // before the quotas: it is the only signal in the bar that calls for an action.
        let quiet = hideInTerminal && terminal.value
        let waiting = quiet ? 0 : model.waitingSessions.count
        // A bus message waiting for a reply shows as a blue chat bubble after the hand, without a count. It stays after
        // the thread is read, until a reply or "Close without replying" (`AppModel.busAwaiting`): a reminder that a
        // message is still to be dealt with. Never hidden: the terminal's panel does not show the bus.
        let awaiting = model.busAwaiting.count
        // The last minutes of an open session's prompt cache, waiting for a reply or done with its turn: a flame and
        // the time left, after the hand. A message before it runs out reads the context from the cache instead of
        // writing it all again.
        let countdown = quiet ? nil : countdownStore.value
        if readings.isEmpty && waiting == 0 && awaiting == 0 && countdown == nil {
            Image(nsImage: Self.lantern).accessibilityLabel("Agent Companion")
        } else {
            Image(nsImage: render(readings, waiting: waiting, awaiting: awaiting, countdown: countdown))
                .accessibilityLabel(MenuBarQuota.accessibility(readings, waiting: waiting, awaiting: awaiting, countdown: countdown))
        }
    }

    /// Menu bar glyph: the icon's lantern, as a monochrome template (macOS picks its color), with
    /// the glass filled. Never the scaled-down icon: its colors do not hold at 18 points.
    static let lantern: NSImage = {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            NSColor.black.setStroke(); NSColor.black.setFill()
            let handle = NSBezierPath()
            handle.appendArc(withCenter: NSPoint(x: 9, y: 4.6), radius: 2.3, startAngle: 180, endAngle: 0, clockwise: false)
            handle.lineWidth = 1.3; handle.lineCapStyle = .round; handle.stroke()
            NSBezierPath(roundedRect: NSRect(x: 5.4, y: 4.4, width: 7.2, height: 1.7), xRadius: 0.6, yRadius: 0.6).fill()
            NSBezierPath(roundedRect: NSRect(x: 5, y: 6.6, width: 8, height: 7.6), xRadius: 1.6, yRadius: 1.6).fill()
            NSBezierPath(roundedRect: NSRect(x: 4.4, y: 14.6, width: 9.2, height: 1.8), xRadius: 0.8, yRadius: 0.8).fill()
            return true
        }
        img.isTemplate = true
        return img
    }()

    /// The menu bar renders a label's text as a monochrome template: an image is drawn to keep the dots in color.
    @MainActor private func render(_ readings: [MenuBarQuota.Reading], waiting: Int, awaiting: Int, countdown: CacheCountdown?) -> NSImage {
        let renderer = ImageRenderer(content: MenuBarValues(readings: readings, waiting: waiting, awaiting: awaiting, countdown: countdown, scheme: scheme))
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        let image = renderer.nsImage ?? NSImage()
        image.isTemplate = false
        return image
    }
}

private struct MenuBarValues: View {
    let readings: [MenuBarQuota.Reading]
    var waiting = 0
    var awaiting = 0
    var countdown: CacheCountdown?
    let scheme: ColorScheme
    private var neutral: Color { scheme == .dark ? .white : .black }
    /// System orange, readable on a light bar as well as a dark one.
    private var attention: Color { scheme == .dark ? Color(red: 1, green: 0.62, blue: 0.04) : Color(red: 0.93, green: 0.5, blue: 0) }
    /// System blue, distinct from the orange hand.
    private var message: Color { scheme == .dark ? Color(red: 0.25, green: 0.6, blue: 1) : Color(red: 0, green: 0.48, blue: 1) }
    /// System red, for the last 30 seconds of a cache.
    private var urgent: Color { scheme == .dark ? Color(red: 1, green: 0.27, blue: 0.23) : Color(red: 0.86, green: 0.15, blue: 0.1) }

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
            if let c = countdown {
                HStack(spacing: 2) {
                    Image(systemName: "flame.fill").font(.system(size: 10.5, weight: .semibold))
                    Text(verbatim: CacheUrgency.clock(TimeInterval(c.seconds))).font(.system(size: 12, weight: .semibold)).monospacedDigit()
                }
                .foregroundStyle(c.urgency == .last ? urgent : attention)
            }
            // The bubble alone: it says a message waits for a reply, the count is in the window's sidebar.
            if awaiting > 0 {
                Image(systemName: "bubble.left.fill").font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(message)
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
            : r.level == .risk ? Color(red: 1, green: 0.3, blue: 0.28)
            : r.level == .tight ? Color(red: 1, green: 0.66, blue: 0.2)
            : r.level == .ok ? Color(red: 0.25, green: 0.82, blue: 0.4) : .clear
        return HStack(spacing: 3) {
            Circle().fill(dot).frame(width: size * 0.55, height: size * 0.55)
            Text(r.remaining.map { "\(Int($0.rounded()))%" } ?? "–")
                .font(.system(size: size, weight: .regular)).monospacedDigit()
                .foregroundStyle(neutral)
        }
    }
}

/// Menu bar choice, in the icon's menu: automatic, the icon alone, or one or two profiles, and their
/// order. A checked profile is added at the bottom; "Inverser l'ordre" swaps the two lines in one click (Agent Burn
/// Custom, 3727b20 then dd954cc).
struct MenuBarQuotaMenu: View {
    @EnvironmentObject var model: AppModel
    @AppStorage(MenuBarQuota.settingKey) private var saved = ""
    @AppStorage(CacheCountdown.settingKey) private var countdown = true
    @AppStorage(TerminalInFront.settingKey) private var hideInTerminal = false

    var body: some View {
        let shown = MenuBarQuota.displayed(model.quotaCards, saved: saved).map(\.profileID)
        Menu("Menu bar") {
            Toggle("Prompt cache countdown", isOn: Binding(get: { countdown }, set: { countdown = $0; model.updateCacheCountdown() }))
            Toggle("Hide session alerts while the terminal is in front", isOn: $hideInTerminal)
            Divider()
            Toggle("Automatic (one profile per account)", isOn: Binding(get: { saved.isEmpty }, set: { if $0 { saved = "" } }))
            Toggle("Icon only", isOn: Binding(get: { saved == MenuBarQuota.iconOnly }, set: { saved = $0 ? MenuBarQuota.iconOnly : "" }))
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
                Button("Swap the order") { saved = swapped }
            }
        }
    }

    /// Profile name and its plan, then its line when two values stack: in the bar, they carry
    /// no name.
    func label(_ c: QuotaCardData, shown: [Int64]) -> String {
        let name = c.label + (c.plan.map { " (Claude \($0))" } ?? "")
        guard shown.count == 2, let row = shown.firstIndex(of: c.profileID) else { return name }
        return name + " · " + (row == 0 ? L("top") : L("bottom"))
    }
}
