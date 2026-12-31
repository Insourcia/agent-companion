import AgtCore
import AgtQuota
import Charts
import GRDB
import SwiftUI

// Quotas view (spec §9, gap 74) redone on Agent Burn's philosophy (MIT, see THIRD_PARTY_NOTICES.md):
// what remains shown large rather than what is consumed, a one-sentence pace verdict, the session and the
// week side by side with their curve up to the reset, then model advice and the value at API pricing
// compared with the subscription price. On top of that, what Agent Companion adds: switching between
// profiles, the sessions consuming the most with "Déplacer vers", cost per project and the app's Tasks.

struct QuotaCardData: Identifiable, Hashable {
    var id: Int64 { profileID }
    var profileID: Int64
    var label: String
    var configDir: String
    var source: String?
    var readAt: Int64?
    var error: String?
    var advice: String?
    var windows: [Win]
    var statusline: Bool
    /// Direct sampling (token + endpoint) active; otherwise the statusline is the only source.
    var direct: Bool = true
    var plan: String?
    var pricePerMonth: Double?
    /// Claude account of the folder, and the other profiles of the same account (same quotas).
    var accountEmail: String? = nil
    var sameAccountAs: [String] = []
    /// Profile of the same account whose sample was reused (this profile's token expired or missing).
    var sharedFrom: String? = nil
    /// Points of the week used in the last 24 hours.
    var weekUsed24h: Double = 0
    /// Deadline of the free limit reset the user noted for this profile (`LimitResetReminder`).
    var limitResetExpiresAt: Int64? = nil
    /// Opening of the 5-hour window as soon as it is free (`WindowOpener`); nil for an account without that window.
    var openWindow: OpenWindow? = nil

    struct OpenWindow: Hashable {
        var enabled: Bool; var counter: String?; var error: String?
        init?(_ o: JSONValue?) {
            guard let o else { return nil }
            enabled = o["enabled"]?.boolValue == true
            counter = WindowOpener.Summary(opened: Int(o["opened"]?.intValue ?? 0), used: Int(o["used"]?.intValue ?? 0), gainedMs: o["gained_ms"]?.intValue ?? 0).text
            error = o["error"]?.stringValue
        }
    }

    /// "compte x@y · même compte que claude-1", for the card and the tab.
    var accountLine: String? {
        let twins = sameAccountAs.isEmpty ? nil : L(format: "same account as %@", sameAccountAs.joined(separator: ", "))
        let parts = [accountEmail, twins].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// One window of the latest sample; `cycleStart` (early reset) and `rhythm` (points per hour, from 0 h
    /// to 23 h) come from the history, computed by the daemon.
    struct Win: Hashable {
        var window: String; var utilization: Double; var resetsAt: Int64?
        var cycleStart: Int64? = nil; var rhythm: [Double]? = nil
        /// Uncertainty measured on this profile's past weeks, in points; nil until enough weeks are recorded.
        var margin: Double? = nil
    }

    static func windowLabel(_ w: String) -> String {
        switch w {
        case "five_hour": return "5 h"
        case "seven_day": return L("Week")
        default: return L(format: "Week %@", w.replacingOccurrences(of: "seven_day:", with: ""))
        }
    }

    func win(_ name: String) -> Win? { windows.first { $0.window == name } }

    func forecast(_ name: String) -> QuotaForecast? {
        guard let at = readAt, let w = win(name) else { return nil }
        return QuotaForecast(window: name, utilization: w.utilization, resetsAt: w.resetsAt, readAt: at, cycleStart: w.cycleStart, rhythm: w.rhythm,
                             margin: w.margin)
    }

    /// Max and Ultra plans have no 5 h window: the sample then carries no session.
    var hasSessionLimit: Bool { win("five_hour") != nil }
    var scoped: [Win] { windows.filter { $0.window.hasPrefix("seven_day:") } }
    var title: String { "Claude \(plan ?? "")".trimmingCharacters(in: .whitespaces) }
    var weeklyLeft: Double? { win("seven_day").map { max(0, min(100, 100 - $0.utilization)) } }

    /// The current session, or nil if its window is closed (it restarts with the next request).
    func session(now: Date) -> QuotaForecast? { forecast("five_hour").flatMap { $0.reset > now ? $0 : nil } }

    /// Colour of the percentage next to a profile: the card's verdict, so the badge never says red while the
    /// card says "On track". Grey when the last reading is over an hour old.
    func tone(_ theme: Theme, now: Date = Date()) -> Color {
        if let v = verdict(now: now) { return theme.tone(v.level) }
        return isOld(now: now) ? theme.muted : theme.ok
    }

    /// Last reading over an hour old, or none.
    func isOld(now: Date) -> Bool { readAt.map { now.timeIntervalSince(Date(ms: $0)) > QuotaForecast.oldAfter } ?? true }

    func verdict(now: Date) -> QuotaVerdict? {
        QuotaVerdicts.verdict(session: session(now: now), weekly: forecast("seven_day"), now: now, reason: error)
    }
}

extension AppModel {
    /// Week left on this Mac's profile that used the most of its week in the last 24 hours (sidebar badge): the
    /// figure that moves. A profile left at rest says little, however low it is. Colleagues' quotas are left out.
    var lowestWeekLeft: (card: QuotaCardData, label: String, left: Double)? {
        quotaCards.filter { $0.sharedFrom == nil }
            .compactMap { c in c.weeklyLeft.map { (card: c, left: $0) } }
            .max { $0.card.weekUsed24h < $1.card.weekUsed24h }
            .map { (card: $0.card, label: $0.card.label, left: $0.left) }
    }

    func refreshQuotas(force: Bool = false, profile: Int64? = nil) {
        refreshSetup()
        Task {
            var params: [String: JSONValue] = [:]
            if let profile { params["profile"] = .int(profile) }
            guard let r = try? await client.call(force ? "quota.refresh" : "quota.status", .object(params)) else { return }
            quotaCards = (r.arrayValue ?? []).map { p in
                QuotaCardData(profileID: p["profile_id"]?.intValue ?? 0, label: p["label"]?.stringValue ?? "?", configDir: p["config_dir"]?.stringValue ?? "",
                              source: p["source"]?.stringValue, readAt: p["read_at"]?.intValue, error: p["error"]?.stringValue,
                              advice: p["advice"]?.stringValue,
                              windows: (p["windows"]?.arrayValue ?? []).map { w in
                                  .init(window: w["window"]?.stringValue ?? "", utilization: w["utilization"]?.doubleValue ?? 0, resetsAt: w["resets_at"]?.intValue,
                                        cycleStart: w["cycle_start"]?.intValue, rhythm: w["rhythm"]?.arrayValue?.compactMap(\.doubleValue),
                                        margin: w["margin"]?.doubleValue)
                              }.sorted { order($0.window) < order($1.window) },
                              statusline: p["statusline_installed"]?.boolValue == true,
                              direct: p["direct"]?.boolValue ?? true,
                              plan: p["plan"]?.stringValue, pricePerMonth: p["price_per_month"]?.doubleValue,
                              accountEmail: p["account_email"]?.stringValue,
                              sameAccountAs: (p["same_account_as"]?.arrayValue ?? []).compactMap(\.stringValue),
                              sharedFrom: p["shared_from"]?.stringValue, weekUsed24h: p["week_used_24h"]?.doubleValue ?? 0,
                              limitResetExpiresAt: p["limit_reset_expires_at"]?.intValue,
                              openWindow: .init(p["open_window"]))
            }
        }
    }

    private func order(_ w: String) -> Int { w == "five_hour" ? 0 : w == "seven_day" ? 1 : 2 }
}

struct QuotasView: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @AppStorage("quotas.profile") private var selectedRaw = 0
    @ObservedObject private var store = QuotasStore.shared
    @State private var refreshing = false
    var readings: [Int64: [String: [QuotaReading]]] { store.readings }

    struct TopSession: Identifiable, Hashable { var id: String; var title: String; var tokens: Int64 }

    var selected: QuotaCardData? {
        model.quotaCards.first { $0.profileID == Int64(selectedRaw) }
            ?? model.quotaCards.first { !$0.windows.isEmpty } ?? model.quotaCards.first
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if model.quotaCards.isEmpty {
                    EmptyState(symbol: "gauge.with.dots.needle.33percent", title: "No profile followed",
                               message: "Quotas are read for each followed Claude Code profile. Choose the profiles to follow in Settings.") {
                        Button("Open Settings › Profiles") { model.settingsRequest = SettingsPane.profiles.rawValue }.themedButton(primary: true)
                    }
                    .padding(.top, 40)
                }
                if !model.quotaCards.isEmpty { CurrentSetupView() }
                if model.quotaCards.count > 1 {
                    ProfileTabs(cards: model.quotaCards, readings: readings, selected: selected?.profileID) { selectedRaw = Int($0) }
                }
                if let card = selected {
                    TimelineView(.periodic(from: .now, by: 30)) { ctx in
                        let now = ctx.date
                        let history = readings[card.profileID] ?? [:]
                        VStack(alignment: .leading, spacing: 16) {
                            ProfileQuotaCard(card: card, readings: history, now: now, refreshing: refreshing, refresh: { refresh(card.profileID) },
                                             onSwitch: model.quotaCards.contains { ProfileSwitchSheet.isTarget($0, for: card) } ? { model.switchRequest = .init(card: card, mode: .move) } : nil,
                                             onEffort: { model.switchRequest = .init(card: card, mode: .effort) })
                            let advice = adviceFor(card, now: now)
                            if !advice.isEmpty { AdviceCard(advice: advice) }
                        }
                    }
                    if let t = store.top[card.profileID], !t.isEmpty { TopSessionsCard(card: card, top: t) }
                    if let l = store.ledgers[card.profileID] {
                        EconomicsSection(card: card, mix: l.value.mix(days: 30))
                    }
                }
                if !model.teamQuotas.isEmpty { TeamQuotasCard(teams: model.teamQuotas) }
                ProjectCostsSection()
                AppTasksSection()
            }
            .padding(18)
        }
        // Coming back to the view shows the last kept state (`QuotasStore`) right away, then completes it.
        .onAppear { model.refreshQuotas(); model.refreshTeamQuotas(); load(force: false) }
        .onChange(of: model.lastDataAt) { _, _ in load(force: false) }
        .onChange(of: selectedRaw) { _, _ in load(force: false) }
        // The view title is the window title; the alert setting goes in the toolbar.
        .toolbar { ToolbarItem(placement: .primaryAction) { QuotaAlertsToggle() } }
    }

    func refresh(_ profile: Int64) {
        refreshing = true
        model.refreshQuotas(force: true, profile: profile)
        Task { try? await Task.sleep(for: .seconds(3)); refreshing = false; load(force: false) }
    }

    func adviceFor(_ card: QuotaCardData, now: Date) -> [QuotaAdvice] {
        let scoped = card.scoped.compactMap { card.forecast($0.window) }
        let mix = store.ledgers[card.profileID]?.value.mix(days: 7, now: now)
        return QuotaAdvisor.advice(weekly: card.forecast("seven_day"), session: card.session(now: now), scoped: scoped, mix: mix, now: now)
    }

    /// Samples of the past week for all profiles (badges and curves) on every new data point:
    /// a few milliseconds. Top-consuming sessions and consumption at API pricing for the chosen profile
    /// (30 days of responses) at most once a minute, and never two reads at the same time: they go
    /// through the same queue as the rest of the app.
    func load(force: Bool) {
        guard let db = model.openDB() else { return }
        let fiveHoursAgo = nowMs() - 5 * 3_600_000
        let profile = selected?.profileID
        let stale: (Date?) -> Bool = { at in force || at.map { Date().timeIntervalSince($0) > 60 } ?? true }
        let reloadTop = !store.topLoading && stale(store.topAt)
        let reloadLedger = !store.ledgerLoading && profile != nil && stale(profile.flatMap { store.ledgers[$0]?.at })
        if reloadTop { store.topLoading = true }
        if reloadLedger { store.ledgerLoading = true }
        Task {
            await store.reloadReadings(db)
            if reloadTop {
                // Top-consuming sessions over the last 5 hours, per profile of the copy (E8, P9).
                // `tokens_in IS NOT NULL`: the covering consumption index answers on its own.
                let tops: [Row] = (try? await db.read { db in
                    try Row.fetchAll(db, sql: """
                        SELECT c.profile_id, m.session_id, sum(m.tokens_in + coalesce(m.tokens_out,0)) AS t
                        FROM messages m JOIN session_copies c ON c.id=m.copy_id JOIN sessions s ON s.id=m.session_id
                        WHERE m.ts >= ? AND m.tokens_in IS NOT NULL AND s.deleted_at IS NULL
                        GROUP BY c.profile_id, m.session_id ORDER BY t DESC
                        """, arguments: [fiveHoursAgo])
                }) ?? []
                var best: [Int64: [TopSession]] = [:]
                for r in tops {
                    let pid: Int64 = r["profile_id"]
                    guard (best[pid]?.count ?? 0) < 3, let sid: String = r["session_id"] else { continue }
                    let title = model.session(sid)?.title ?? String(sid.prefix(8))
                    best[pid, default: []].append(TopSession(id: sid, title: title, tokens: r["t"] ?? 0))
                }
                store.top = best
                store.topAt = Date()
                store.topLoading = false
            }
            if reloadLedger, let profile {
                if let l = try? await db.read({ try UsageLedger.load($0, profileID: profile, days: 30) }) {
                    store.ledgers[profile] = (Date(), l)
                }
                store.ledgerLoading = false
            }
        }
    }
}

/// Quotas view data kept between visits: the view is recreated on every view change, and without
/// it the curve and the consumption started over from zero on every return.
@MainActor final class QuotasStore: ObservableObject {
    static let shared = QuotasStore()
    @Published var readings: [Int64: [String: [QuotaReading]]] = [:]
    @Published var ledgers: [Int64: (at: Date, value: UsageLedger)] = [:]
    @Published var top: [Int64: [QuotasView.TopSession]] = [:]
    var topAt: Date?
    var topLoading = false
    var ledgerLoading = false

    /// Samples of the last 8 days for all profiles (badges and curves): a few milliseconds. Used by
    /// the Quotas view and the menu bar window.
    func reloadReadings(_ db: DatabaseQueue) async {
        readings = (try? await db.read { try QuotaQueries.history($0, days: 8) }) ?? [:]
    }
}

// MARK: - Profile switching and tabs

/// One tab per profile, with what remains of the week: green, orange under 35 %, red under 15 % or behind
/// the pace, gray if the sample is more than an hour old (Agent Burn's sidebar).
struct ProfileTabs: View {
    @Environment(\.theme) private var theme
    let cards: [QuotaCardData]
    let readings: [Int64: [String: [QuotaReading]]]
    let selected: Int64?
    let pick: (Int64) -> Void

    var body: some View {
        HStack(spacing: 8) {
            ForEach(cards) { c in
                let on = c.profileID == selected
                Button { pick(c.profileID) } label: {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(c.label).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text)
                            Text((c.plan.map { "Claude \($0)" } ?? (c.windows.isEmpty ? L("no reading") : "Claude"))
                                 + (c.sameAccountAs.isEmpty ? "" : " · = \(c.sameAccountAs.joined(separator: ", "))"))
                                .font(Typo.chip).foregroundStyle(theme.muted)
                        }
                        badge(c)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(on ? theme.raise : .clear, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(on ? theme.accent.opacity(0.6) : theme.line))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(c.weeklyLeft.map { L(format: "Profile %@, %lld percent left this week", c.label, Int($0.rounded())) }
                                    ?? L(format: "Profile %@", c.label))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder func badge(_ c: QuotaCardData) -> some View {
        if let left = c.weeklyLeft {
            let tone = c.tone(theme)
            Text(QuotaText.percent(left.rounded()))
                .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                .foregroundStyle(tone)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(tone.opacity(0.14), in: Capsule())
                .help("Left this week, read \(Format.ago(c.readAt))")
        }
    }
}

// MARK: - Free limit reset

/// Free limit reset noted by the user: its deadline, the page where it is used, and its removal. Without one, a
/// button to note it.
struct LimitResetRow: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let card: QuotaCardData
    let now: Date
    @State private var editing = false
    @State private var expires = Date()

    var body: some View {
        HStack(spacing: 10) {
            if let at = card.limitResetExpiresAt.map({ Date(ms: $0) }), at > now {
                Label(L(format: "Free limit reset, expires %@", QuotaText.format(at, "EEE d MMM HH:mm")), systemImage: "gift")
                    .font(Typo.secondary).foregroundStyle(at.timeIntervalSince(now) < 86_400 ? theme.warn : theme.text)
                Button("Open usage page") { if let u = URL(string: LimitResetReminder.usageURL) { NSWorkspace.shared.open(u) } }
                    .help("The reset is used on claude.ai, signed in to this account.")
                Button("Remove") { save(nil) }.buttonStyle(.borderless).help("Once used, or to stop the reminder.")
            } else {
                Button { expires = now.addingTimeInterval(86_400); editing = true } label: {
                    Label("Note a free limit reset…", systemImage: "gift")
                }
                .buttonStyle(.borderless).font(Typo.secondary)
                .help("Anthropic shows free resets in Claude, Settings › Usage, but not to other apps. Copy the expiry date here to be reminded.")
                .popover(isPresented: $editing, arrowEdge: .bottom) { editor }
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Copy the expiry date shown in Claude, Settings › Usage. You are reminded 24 hours and 3 hours before.")
                .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
            DatePicker("Expires", selection: $expires, in: now..., displayedComponents: [.date, .hourAndMinute])
            HStack {
                Button("Open usage page") { if let u = URL(string: LimitResetReminder.usageURL) { NSWorkspace.shared.open(u) } }
                Spacer()
                Button("Save") { save(expires); editing = false }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16).frame(width: 340)
    }

    private func save(_ date: Date?) {
        var p: [String: JSONValue] = ["profile": .int(card.profileID)]
        if let date { p["expires_at"] = .int(Int64(date.timeIntervalSince1970 * 1000)) }
        Task { _ = await model.act("quota.limit_reset", p); model.refreshQuotas() }
    }
}

/// "Open the 5-hour window as soon as it is free", with what it has brought so far.
struct OpenWindowRow: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let card: QuotaCardData
    let state: QuotaCardData.OpenWindow

    var body: some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(get: { state.enabled }, set: save)) {
                Text("Open the 5-hour window as soon as it is free").font(Typo.secondary).foregroundStyle(theme.text)
            }
            .toggleStyle(.switch).controlSize(.mini)
            .help("After each reset, sends one word to Haiku if you have sent nothing, day and night while the Mac is awake. It uses a little of the quota and leaves no session. Nothing is sent once 95% of the week is used.")
            if state.enabled, let e = state.error {
                Text("Last attempt failed: \(e)").foregroundStyle(theme.warn).font(.system(size: 11)).lineLimit(1).help(e)
            } else if let c = state.counter {
                Text(c).foregroundStyle(theme.muted).font(.system(size: 11)).monospacedDigit()
                    .help("Gained: the time between the opening and your first message in that window, over the last 60 days.")
            }
        }
    }

    private func save(_ on: Bool) {
        Task { _ = await model.act("quota.open_window", ["profile": .int(card.profileID), "enabled": .bool(on)]); model.refreshQuotas() }
    }
}

// MARK: - Profile card (Split Deck)

struct ProfileQuotaCard: View {
    @Environment(\.theme) private var theme
    let card: QuotaCardData
    let readings: [String: [QuotaReading]]
    let now: Date
    let refreshing: Bool
    let refresh: () -> Void
    /// "Move recent sessions…" in the header, when another account has room (`ProfileSwitchSheet`).
    var onSwitch: (() -> Void)? = nil
    var onEffort: (() -> Void)? = nil

    var weekly: QuotaForecast? { card.forecast("seven_day") }
    var session: QuotaForecast? { card.session(now: now) }
    var verdict: QuotaVerdict? { card.verdict(now: now) }

    func samples(_ f: QuotaForecast?) -> [QuotaSample] {
        guard let f else { return [] }
        return QuotaCurve.samples(readings[f.window] ?? [], forecast: f)
    }

    func earlier(_ f: QuotaForecast?) -> [QuotaSample] {
        guard let f else { return [] }
        return QuotaCurve.earlier(readings[f.window] ?? [], forecast: f)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "gauge.with.dots.needle.33percent").foregroundStyle(theme.accent).accessibilityHidden(true)
                Text(card.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(theme.text)
                Text(card.label).font(Typo.secondary).foregroundStyle(theme.muted)
                Spacer()
                // The switch advice lives on this button (highlighted, text in the tooltip) rather than in a banner
                // above every profile: the card already says when the limit runs out.
                if let onSwitch {
                    Button(action: onSwitch) {
                        Label("Move recent sessions…", systemImage: "arrow.left.arrow.right")
                    }
                    .themedButton(primary: card.advice != nil)
                    .help(card.advice ?? L("Move the sessions of this profile active recently to another account."))
                }
                if let onEffort {
                    Button(action: onEffort) { Label("Effort…", systemImage: "slider.horizontal.3") }
                        .themedButton()
                        .help("Change the effort of the open sessions of this profile, to spare its quota.")
                }
                if let price = card.pricePerMonth {
                    Text("\(Format.dollars(price)) / month").font(Typo.secondary).foregroundStyle(theme.muted).monospacedDigit()
                }
                if let at = card.readAt { freshness(at) }
                if card.direct {
                    Button(action: refresh) { RefreshIcon(spinning: refreshing) }
                        .buttonStyle(.borderless).disabled(refreshing)
                        .help(refreshing ? "Reading…" : "Read now")
                        .accessibilityLabel(refreshing ? "Reading…" : "Read now")
                }
            }
            if let line = card.accountLine {
                Text(card.sharedFrom.map { L(format: "%@ · reading taken from %@", line, $0) } ?? line)
                    .font(Typo.secondary).foregroundStyle(theme.muted).padding(.top, -10)
            }
            if let verdict { VerdictBanner(verdict: verdict) }
            LimitResetRow(card: card, now: now)
            if let o = card.openWindow { OpenWindowRow(card: card, state: o) }
            if !card.windows.isEmpty {
                HStack(alignment: .top, spacing: 14) {
                    if card.hasSessionLimit {
                        LimitPanel(title: L("5-hour session"), forecast: session, samples: samples(session), now: now, tint: theme.accent,
                                   used: card.win("five_hour")?.utilization,
                                   resetsAt: card.win("five_hour")?.resetsAt.map { Date(ms: $0) }, cardIsOld: card.isOld(now: now))
                    }
                    // Alone (plans without a 5 h window), the week curve takes the full width: taller.
                    LimitPanel(title: L("Week"), forecast: weekly, samples: samples(weekly), earlier: earlier(weekly), now: now, tint: theme.accent,
                               used: card.win("seven_day")?.utilization, resetsAt: card.win("seven_day")?.resetsAt.map { Date(ms: $0) },
                               chartHeight: card.hasSessionLimit ? 150 : 240, cardIsOld: card.isOld(now: now))
                }
            }
            if !card.scoped.isEmpty {
                Divider()
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 28, alignment: .top), count: min(2, card.scoped.count)),
                          alignment: .leading, spacing: 14) {
                    ForEach(card.scoped, id: \.window) { w in
                        MeterRow(title: L(format: "%@ · week", w.window.replacingOccurrences(of: "seven_day:", with: "")), used: w.utilization, tint: theme.accent)
                    }
                }
            }
            if card.windows.isEmpty && !card.direct {
                if card.statusline {
                    Text("No reading yet: it comes with Claude Code's next reply in this profile.")
                        .font(Typo.secondary).foregroundStyle(theme.muted)
                } else {
                    StatuslineRow(card: card)
                }
            } else if card.windows.isEmpty {
                Text(card.error.map { "No reading: \($0)" } ?? "No reading yet. The daemon reads every 5 minutes.")
                    .font(Typo.secondary).foregroundStyle(theme.muted)
            } else if let e = card.error, verdict?.level != .old {
                Label("Last reading kept: \(e)", systemImage: "exclamationmark.triangle").font(Typo.secondary).foregroundStyle(theme.warn)
            }
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.cardLine))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Quotas for profile \(card.label)")
    }

    func freshness(_ at: Int64) -> some View {
        let fresh = (weekly ?? session)?.isFresh(at: now) ?? (nowMs() - at < 15 * 60_000)
        let ok = fresh && card.error == nil
        return HStack(spacing: 6) {
            Circle().fill(ok ? theme.ok : theme.warn).frame(width: 7, height: 7)
            Text(QuotaText.readDate(Date(ms: at), now: now)).font(Typo.secondary).foregroundStyle(theme.muted).monospacedDigit()
        }
        .help(ok ? (card.source == "statusline" ? L("Read by the statusline, at each Claude Code reply") : L("Read directly, every 5 minutes"))
                 : card.error ?? L("Last known reading, update pending."))
        .accessibilityElement(children: .combine)
    }
}

struct VerdictBanner: View {
    @Environment(\.theme) private var theme
    let verdict: QuotaVerdict

    var body: some View {
        let tone = theme.tone(verdict.level)
        HStack(spacing: 10) {
            Image(systemName: verdict.symbol)
                .font(.system(size: 14)).foregroundStyle(tone).accessibilityHidden(true)
            (Text(verdict.headline).fontWeight(.semibold).foregroundStyle(verdict.plainHeadline ? theme.text : tone)
                + Text(" " + verdict.detail).foregroundStyle(theme.muted))
                .font(.system(size: 13)).monospacedDigit()
                .lineLimit(verdict.level == .old ? 4 : 2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(tone.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// One limit: what remains, the gap to the pace, the countdown and the curve up to the reset.
/// Without a usable sample, the account's value and a plain bar.
struct LimitPanel: View {
    @Environment(\.theme) private var theme
    /// Already localized by the caller.
    let title: String
    let forecast: QuotaForecast?
    let samples: [QuotaSample]
    var earlier: [QuotaSample] = []
    let now: Date
    let tint: Color
    var used: Double?
    var resetsAt: Date?
    var chartHeight: CGFloat = 150

    var reset: Date? { forecast?.reset ?? resetsAt }
    var hasReset: Bool { reset.map { $0 <= now } ?? false }
    /// nil when the window closed after an old reading: another one may have opened since.
    var remaining: Double? {
        if old, hasReset { return nil }
        if let forecast { return forecast.remaining }
        if hasReset { return 100 }
        return used.map { max(0, min(100, 100 - $0)) }
    }
    var paceDelta: Double? { forecast?.paceDelta }
    /// The card's reading, for a window without a forecast (closed since).
    var cardIsOld = false
    var old: Bool { forecast?.isOld(at: now) ?? cardIsOld }
    var behind: Bool { !old && (forecast?.runsOut ?? false) }
    var atRisk: Bool { behind }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text(title.uppercased()).font(.system(size: 11, weight: .semibold)).tracking(0.6).foregroundStyle(theme.muted)
                    if let f = forecast, !f.isFresh(at: now) {
                        Image(systemName: "clock.badge.exclamationmark").font(.system(size: 11)).foregroundStyle(theme.warn)
                            .help("Last known reading, update pending.")
                            .accessibilityLabel("Last known reading, update pending")
                    }
                    Spacer(minLength: 8)
                    resetText
                }
                HStack(alignment: .center, spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(remaining.map(QuotaText.percent) ?? "—")
                            .font(.system(size: 40, weight: .semibold, design: .rounded)).monospacedDigit()
                            .foregroundStyle(old ? theme.muted : behind ? theme.bad : theme.text)
                            .contentTransition(.numericText())
                        Text("left").font(.system(size: 14)).foregroundStyle(theme.muted)
                    }
                    .lineLimit(1).minimumScaleFactor(0.7)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(remaining.map { L(format: "%@: %lld percent left", title, Int($0.rounded())) }
                                        ?? L(format: "%@: no reading", title))
                    Spacer(minLength: 8)
                    if let forecast, !old { LimitBadge(forecast: forecast) }
                }
            }
            if let forecast {
                QuotaChartView(forecast: forecast, samples: samples, earlier: earlier, tint: tint, now: now, height: chartHeight)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Spacer(minLength: 0)
                    if let remaining {
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Capsule().fill(theme.raise)
                                Capsule().fill(tint).frame(width: max(2, g.size.width * remaining / 100))
                            }
                        }
                        .frame(height: 6)
                    }
                    Text(old && hasReset ? "This window closed after the last reading."
                         : hasReset || resetsAt == nil ? "Window closed: the next request opens a new one." : "The curve appears at the next reading.")
                        .font(.system(size: 11)).foregroundStyle(theme.muted)
                    Spacer(minLength: 0)
                }
                .frame(height: 150)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(theme.bg.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(atRisk ? theme.bad.opacity(0.35) : theme.line))
    }

    @ViewBuilder var resetText: some View {
        if let reset {
            Group {
                if hasReset {
                    Text("Already reset")
                } else {
                    Text("Resets in ") + Text(QuotaText.duration(reset.timeIntervalSince(now))).fontWeight(.semibold).foregroundStyle(theme.text)
                }
            }
            .font(.system(size: 12)).foregroundStyle(theme.muted).monospacedDigit()
            .lineLimit(1).fixedSize()
            .help("Resets \(QuotaText.resetDate(reset, now: now))")
        }
    }
}

/// "+10 pts d'avance" / "−18 pts de retard": what remains minus the steady pace.
/// Verdict of one limit in one short phrase, coloured like the card's headline: green when it lasts, orange when
/// it is tight, red when it runs out before its reset at this pace. The phrase says what happens at the reset
/// (what is left, or when it would run out); the projection's margin and the gap to a steady pace stay in the tooltip.
struct LimitBadge: View {
    @Environment(\.theme) private var theme
    let forecast: QuotaForecast

    /// The signed gap to a steady pace: stable, and comparable across limits and accounts.
    private var text: String {
        forecast.remaining <= 0 ? L("Reached") : QuotaText.pace(forecast.paceDelta)
    }

    /// The run-out projection, noisier than the gap: kept for the tooltip and the card's headline.
    private var outlookText: String {
        let f = forecast
        let atReset = QuotaText.percent(f.projectedRemaining.rounded())
        switch f.outlook {
        case .runsOut: return f.remaining <= 0 ? L("Reached") : L(format: "Runs out %@", QuotaText.runOut(f))
        case .tight: return f.projectedEnd < f.reset ? L(format: "Might run out %@", QuotaText.runOut(f))
                                                     : L(format: "Just enough: ~%@ at reset", atReset)
        case .lasts: return L(format: "~%@ left at reset", atReset)
        }
    }

    var body: some View {
        let outlook = forecast.outlook
        let tone = outlook == .runsOut ? theme.bad : outlook == .tight ? theme.warn : theme.ok
        Text(text)
            .font(.system(size: 12, weight: .semibold)).monospacedDigit()
            .foregroundStyle(tone)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(tone.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .fixedSize()
            .help(L(format: "Gap to a steady pace until the reset. At the current pace: %@, give or take %@ pts.",
                    outlookText, QuotaText.number(forecast.uncertainty.rounded())))
    }
}

extension Theme {
    /// Colour of a verdict: green when the limits last, orange when it is tight, red when one runs out, grey when the
    /// reading is too old to tell.
    func tone(_ level: QuotaVerdict.Level) -> Color {
        switch level { case .ok: ok; case .tight: warn; case .risk: bad; case .old: muted }
    }
}

extension QuotaVerdict {
    var symbol: String {
        switch level { case .ok: "checkmark.circle.fill"; case .tight, .risk: "exclamationmark.triangle.fill"; case .old: "clock.badge.exclamationmark" }
    }
    /// The headline takes the text colour rather than the verdict's.
    var plainHeadline: Bool { level == .ok || level == .old }
}

struct PaceBadge: View {
    @Environment(\.theme) private var theme
    let delta: Double

    var body: some View {
        let tone = delta < -0.05 ? theme.bad : theme.ok
        Text(QuotaText.pace(delta))
            .font(.system(size: 12, weight: .semibold)).monospacedDigit()
            .foregroundStyle(tone)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(tone.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .fixedSize()
            .help("What is left now, minus what would be left at a steady pace until the reset.")
    }
}

/// Per-model limit: title, thin bar and what remains.
struct MeterRow: View {
    @Environment(\.theme) private var theme
    let title: String
    let used: Double?
    let tint: Color

    var remaining: Double? { used.map { max(0, min(100, 100 - $0)) } }

    var body: some View {
        HStack(spacing: 16) {
            Text(L(title)).font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text).lineLimit(1).fixedSize()
            Group {
                if let remaining {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(theme.raise)
                            Capsule().fill(remaining < 15 ? theme.bad : tint).frame(width: max(2, g.size.width * remaining / 100))
                        }
                    }
                    .frame(height: 6)
                } else {
                    Spacer(minLength: 0)
                }
            }
            .frame(minWidth: 48, maxWidth: .infinity)
            .layoutPriority(-1)
            (Text(remaining.map(QuotaText.percent) ?? "—").fontWeight(.semibold).foregroundStyle(theme.text)
                + Text(" left").foregroundStyle(theme.muted))
                .font(.system(size: 13)).monospacedDigit().lineLimit(1).fixedSize()
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Advice and sessions

struct AdviceCard: View {
    @Environment(\.theme) private var theme
    let advice: [QuotaAdvice]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Tips", systemImage: "lightbulb").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
            ForEach(advice) { a in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: symbol(a.kind)).font(.system(size: 13))
                        .foregroundStyle(a.kind == .headroom ? theme.ok : theme.accent).accessibilityHidden(true)
                    (Text(a.headline).fontWeight(.semibold).foregroundStyle(theme.text) + Text(" " + a.detail).foregroundStyle(theme.muted))
                        .font(.system(size: 13)).monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("Estimates: each model is assumed to weigh on the limits like its API price; Anthropic does not publish the exact weights.")
                .font(.system(size: 11)).foregroundStyle(theme.muted)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.cardLine))
    }

    func symbol(_ k: QuotaAdvice.Kind) -> String {
        switch k {
        case .switchToSonnet: return "arrow.triangle.swap"
        case .lowerEffort: return "brain"
        case .leaveScopedModel: return "exclamationmark.triangle"
        case .headroom: return "arrow.up.right"
        case .lean: return "gauge.with.dots.needle.67percent"
        }
    }
}

struct TopSessionsCard: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let card: QuotaCardData
    let top: [QuotasView.TopSession]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Using the most (last 5 hours)").font(Typo.section).foregroundStyle(theme.muted)
            ForEach(top) { t in
                HStack {
                    Text(t.title).font(Typo.secondary).foregroundStyle(theme.text).lineLimit(1)
                    Spacer()
                    Text(Format.tokens(t.tokens)).font(Typo.monoSmall).foregroundStyle(theme.muted)
                    if let s = model.session(t.id), model.enabledProfiles.count > 1 {
                        Menu("Move to") {
                            ForEach(model.enabledProfiles.filter { $0.id != card.profileID }, id: \.id) { p in
                                Button(p.displayLabel) { model.move([s], to: p) }
                            }
                        }
                        .menuStyle(.borderlessButton).fixedSize()
                        .accessibilityLabel("Move “\(t.title)” to another profile")
                    }
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.cardLine))
    }
}

// MARK: - Consumption at API pricing

/// What the profile consumed over 30 days, at API pricing: key figures, daily activity, models, tokens by
/// type, and the value compared with the subscription price.
struct EconomicsSection: View {
    @Environment(\.theme) private var theme
    let card: QuotaCardData
    let mix: UsageMix

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                stat("Value at API prices", Format.dollars(mix.totalCost), "Last 30 days")
                stat("Tokens", Format.tokens(mix.totalTokens), L(format: "%@ replies", mix.models.reduce(0) { $0 + $1.turns }.formatted(.number.locale(Format.locale))))
                stat("Tokens per dollar", mix.totalCost > 0 ? Format.tokens(Int64(Double(mix.totalTokens) / mix.totalCost)) : "—", "mostly cache")
                stat("Models", "\(mix.models.count)", mix.models.first.map { L(format: "mostly %@", short($0.model)) } ?? "")
            }
            HStack(alignment: .top, spacing: 14) {
                activity.frame(maxWidth: .infinity)
                subscription.frame(width: 260)
            }
            .fixedSize(horizontal: false, vertical: true)
            if !mix.models.isEmpty { models }
            tokens
            HStack {
                Label("Amounts are usage at API prices, not your subscription bill.", systemImage: "info.circle")
                Spacer()
                if mix.unpriced > 0 {
                    Text("\(mix.unpriced.formatted(.number.locale(Format.locale))) replies not priced (unknown model or cache not broken down)")
                }
            }
            .font(.system(size: 11)).foregroundStyle(theme.muted)
        }
    }

    func short(_ model: String) -> String {
        model.replacingOccurrences(of: "claude-", with: "").replacingOccurrences(of: "-", with: " ").capitalized
            .replacingOccurrences(of: #"(\d) (\d)"#, with: "$1.$2", options: .regularExpression)
    }

    func box<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        c()
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.panel))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.cardLine))
    }

    func stat(_ title: String, _ value: String, _ detail: String) -> some View {
        box {
            VStack(alignment: .leading, spacing: 4) {
                Text(L(title).uppercased()).font(.system(size: 10.5, weight: .semibold)).tracking(0.5).foregroundStyle(theme.muted)
                Text(value).font(.system(size: 22, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(theme.text)
                    .lineLimit(1).minimumScaleFactor(0.7)
                Text(L(detail)).font(.system(size: 11)).foregroundStyle(theme.muted).lineLimit(1)
            }
            .accessibilityElement(children: .combine)
        }
    }

    var activity: some View {
        box {
            VStack(alignment: .leading, spacing: 10) {
                Text("Activity per day").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                Chart(mix.daily) { d in
                    BarMark(x: .value("Day", d.day, unit: .day), y: .value("Value", d.cost))
                        .foregroundStyle(Calendar.current.isDateInToday(d.day) ? theme.accent : theme.accent.opacity(0.55))
                        .cornerRadius(2)
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { v in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 5])).foregroundStyle(theme.line)
                        AxisValueLabel { if let n = v.as(Double.self) { Text(Format.dollars(n)).foregroundStyle(theme.muted) } }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .stride(by: .day, count: 7)) { v in
                        AxisValueLabel { if let d = v.as(Date.self) { Text(QuotaText.format(d, "d MMM")).foregroundStyle(theme.muted) } }
                    }
                }
                .frame(height: 150)
                .accessibilityLabel("Value at API prices per day over 30 days")
            }
        }
    }

    var subscription: some View {
        box {
            VStack(alignment: .leading, spacing: 12) {
                Text("Subscription savings").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                line("Last 30 days, API prices", Format.dollars(mix.totalCost))
                line(card.plan.map { L(format: "%@ subscription", $0) } ?? L("Subscription"), card.pricePerMonth.map { L(format: "%@ / month", Format.dollars($0)) } ?? L("unknown"))
                Divider()
                if let price = card.pricePerMonth, price > 0 {
                    let multiple = mix.totalCost / price
                    HStack(alignment: .firstTextBaseline) {
                        Text("Subscription value").font(Typo.secondary).foregroundStyle(theme.muted)
                        Spacer()
                        Text(multiple.formatted(.number.precision(.fractionLength(multiple >= 10 ? 0 : 1)).locale(Format.locale)) + " ×")
                            .font(.system(size: 20, weight: .semibold, design: .rounded)).monospacedDigit()
                            .foregroundStyle(multiple >= 1 ? theme.ok : theme.warn)
                    }
                    Text(multiple >= 1 ? "At API prices, these 30 days would have cost \(Format.dollars(mix.totalCost - price)) more than the subscription."
                                       : "The subscription costs more than you get out of it at API prices.")
                        .font(.system(size: 11)).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Unknown plan: Claude Code's account file doesn't give it.")
                        .font(.system(size: 11)).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    func line(_ title: String, _ value: String) -> some View {
        HStack {
            Text(L(title)).font(Typo.secondary).foregroundStyle(theme.muted)
            Spacer()
            Text(value).font(Typo.secondary.weight(.semibold)).foregroundStyle(theme.text).monospacedDigit()
        }
    }

    var models: some View {
        box {
            VStack(alignment: .leading, spacing: 8) {
                Text("Models").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                HStack {
                    Text("Model").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Tokens").frame(width: 90, alignment: .trailing)
                    Text("Value").frame(width: 90, alignment: .trailing)
                    Text("Share").frame(width: 150, alignment: .trailing)
                }
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(theme.muted)
                ForEach(mix.models) { m in
                    let share = mix.totalCost > 0 ? m.cost / mix.totalCost : 0
                    HStack {
                        Text(short(m.model)).foregroundStyle(theme.text).frame(maxWidth: .infinity, alignment: .leading)
                        Text(Format.tokens(m.tokens)).foregroundStyle(theme.muted).frame(width: 90, alignment: .trailing)
                        Text(Format.dollars(m.cost)).foregroundStyle(theme.text).frame(width: 90, alignment: .trailing)
                        HStack(spacing: 8) {
                            GeometryReader { g in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(theme.raise)
                                    Capsule().fill(theme.accent).frame(width: max(2, g.size.width * share))
                                }
                            }
                            .frame(height: 5)
                            Text(QuotaText.percent((share * 100).rounded())).foregroundStyle(theme.muted).frame(width: 44, alignment: .trailing)
                        }
                        .frame(width: 150)
                    }
                    .font(.system(size: 12)).monospacedDigit()
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    var tokens: some View {
        let total = max(1, mix.totalTokens)
        let parts: [(String, Int64)] = [("Input", mix.input), ("Output", mix.output), ("Cache write", mix.cacheWrite), ("Cache read", mix.cacheRead)]
        return box {
            VStack(alignment: .leading, spacing: 10) {
                Text("Tokens by type").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                HStack(spacing: 18) {
                    ForEach(parts, id: \.0) { p in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L(p.0)).font(.system(size: 11)).foregroundStyle(theme.muted)
                            Text(Format.tokens(p.1)).font(.system(size: 15, weight: .semibold)).monospacedDigit().foregroundStyle(theme.text)
                            Text(QuotaText.percent((Double(p.1) / Double(total) * 1000).rounded() / 10)).font(.system(size: 11)).monospacedDigit().foregroundStyle(theme.muted)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }
}

/// Circular arrow of the "Read now" button: it turns while the reading runs (macOS 15 and later; still on 14).
struct RefreshIcon: View {
    let spinning: Bool

    var body: some View {
        if #available(macOS 15, *) {
            Image(systemName: "arrow.clockwise").symbolEffect(.rotate, options: .repeat(.continuous), isActive: spinning)
        } else {
            Image(systemName: "arrow.clockwise")
        }
    }
}
