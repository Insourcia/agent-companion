import AgtCore
import AgtQuota
import Charts
import GRDB
import SwiftUI

// Vue Quotas (spec §9, écart 74) refaite sur la philosophie d'Agent Burn (MIT, voir THIRD_PARTY_NOTICES.md) :
// ce qui reste en grand plutôt que ce qui est consommé, un verdict de rythme en une phrase, la session et la
// semaine côte à côte avec leur courbe jusqu'à la réinitialisation, puis les conseils de modèle et la valeur au
// tarif API rapportée au prix de l'abonnement. S'y ajoutent ce qu'Agent Companion fait en plus : la bascule entre
// profils, les sessions qui consomment le plus avec « Déplacer vers », le coût par projet et les Tâches de l'app.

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
    /// Relevé direct (jeton + endpoint) actif ; sinon, la statusline est la seule source.
    var direct: Bool = true
    var plan: String?
    var pricePerMonth: Double?
    /// Compte Claude du dossier, et les autres profils du même compte (mêmes quotas).
    var accountEmail: String? = nil
    var sameAccountAs: [String] = []
    /// Profil du même compte dont le relevé a été repris (jeton de ce profil expiré ou absent).
    var sharedFrom: String? = nil

    /// « compte x@y · même compte que claude-1 », pour la carte et l'onglet.
    var accountLine: String? {
        let twins = sameAccountAs.isEmpty ? nil : "même compte que \(sameAccountAs.joined(separator: ", "))"
        let parts = [accountEmail, twins].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Une fenêtre du dernier relevé ; `cycleStart` (remise à zéro anticipée) et `rhythm` (points par heure, de 0 h
    /// à 23 h) viennent de l'historique, calculés par le démon.
    struct Win: Hashable {
        var window: String; var utilization: Double; var resetsAt: Int64?
        var cycleStart: Int64? = nil; var rhythm: [Double]? = nil
    }

    static func windowLabel(_ w: String) -> String {
        switch w {
        case "five_hour": return "5 h"
        case "seven_day": return L("Semaine")
        default: return L(format: "Semaine %@", w.replacingOccurrences(of: "seven_day:", with: ""))
        }
    }

    func win(_ name: String) -> Win? { windows.first { $0.window == name } }

    func forecast(_ name: String) -> QuotaForecast? {
        guard let at = readAt, let w = win(name) else { return nil }
        return QuotaForecast(window: name, utilization: w.utilization, resetsAt: w.resetsAt, readAt: at, cycleStart: w.cycleStart, rhythm: w.rhythm)
    }

    /// Les offres Max et Ultra n'ont pas de fenêtre de 5 h : le relevé ne porte alors pas de session.
    var hasSessionLimit: Bool { win("five_hour") != nil }
    var scoped: [Win] { windows.filter { $0.window.hasPrefix("seven_day:") } }
    var title: String { "Claude \(plan ?? "")".trimmingCharacters(in: .whitespaces) }
    var weeklyLeft: Double? { win("seven_day").map { max(0, min(100, 100 - $0.utilization)) } }

    /// La session en cours, ou nil si sa fenêtre est close (elle repart à la prochaine requête).
    func session(now: Date) -> QuotaForecast? { forecast("five_hour").flatMap { $0.reset > now ? $0 : nil } }
}

extension AppModel {
    func refreshQuotas(force: Bool = false, profile: Int64? = nil) {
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
                                        cycleStart: w["cycle_start"]?.intValue, rhythm: w["rhythm"]?.arrayValue?.compactMap(\.doubleValue))
                              }.sorted { order($0.window) < order($1.window) },
                              statusline: p["statusline_installed"]?.boolValue == true,
                              direct: p["direct"]?.boolValue ?? true,
                              plan: p["plan"]?.stringValue, pricePerMonth: p["price_per_month"]?.doubleValue,
                              accountEmail: p["account_email"]?.stringValue,
                              sameAccountAs: (p["same_account_as"]?.arrayValue ?? []).compactMap(\.stringValue),
                              sharedFrom: p["shared_from"]?.stringValue)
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
                    EmptyState(symbol: "gauge.with.dots.needle.33percent", title: "Aucun profil suivi",
                               message: "Les quotas se lisent par profil Claude Code suivi. Choisis les profils à suivre dans les Réglages.") {
                        Button("Ouvrir Réglages › Profils") { model.settingsRequest = SettingsPane.profils.rawValue }.themedButton(primary: true)
                    }
                    .padding(.top, 40)
                }
                ForEach(model.quotaCards.filter { $0.advice != nil }) { c in
                    SwitchBanner(text: c.advice ?? "")
                }
                if model.quotaCards.count > 1 {
                    ProfileTabs(cards: model.quotaCards, readings: readings, selected: selected?.profileID) { selectedRaw = Int($0) }
                }
                if let card = selected {
                    TimelineView(.periodic(from: .now, by: 30)) { ctx in
                        let now = ctx.date
                        let history = readings[card.profileID] ?? [:]
                        VStack(alignment: .leading, spacing: 16) {
                            ProfileQuotaCard(card: card, readings: history, now: now, refreshing: refreshing) { refresh(card.profileID) }
                            let advice = adviceFor(card, now: now)
                            if !advice.isEmpty { AdviceCard(advice: advice) }
                        }
                    }
                    if let t = store.top[card.profileID], !t.isEmpty { TopSessionsCard(card: card, top: t) }
                    if let l = store.ledgers[card.profileID] {
                        EconomicsSection(card: card, mix: l.value.mix(days: 30))
                    }
                }
                ProjectCostsSection()
                AppTasksSection()
            }
            .padding(18)
        }
        // Revenir sur la vue montre aussitôt le dernier état gardé (`QuotasStore`), puis le complète.
        .onAppear { model.refreshQuotas(); load(force: false) }
        .onChange(of: model.lastDataAt) { _, _ in load(force: false) }
        .onChange(of: selectedRaw) { _, _ in load(force: false) }
        // Le titre de la vue est celui de la fenêtre ; le réglage des alertes va dans la barre d'outils.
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

    /// Relevés de la semaine écoulée pour tous les profils (les badges et les courbes) à chaque nouvelle donnée :
    /// quelques millisecondes. Sessions qui consomment le plus et consommation au tarif API du profil choisi
    /// (30 jours de réponses) au plus une fois par minute, et jamais deux lectures en même temps : elles passent
    /// par la même file que le reste de l'app.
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
                // Sessions qui consomment le plus sur les 5 dernières heures, par profil de la copie (E8, P9).
                // `tokens_in IS NOT NULL` : l'index couvrant de la consommation répond seul.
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

/// Données de la vue Quotas gardées entre deux visites : la vue est recréée à chaque changement de vue, et sans
/// elles la courbe et la consommation repartaient de zéro à chaque retour.
@MainActor final class QuotasStore: ObservableObject {
    static let shared = QuotasStore()
    @Published var readings: [Int64: [String: [QuotaReading]]] = [:]
    @Published var ledgers: [Int64: (at: Date, value: UsageLedger)] = [:]
    @Published var top: [Int64: [QuotasView.TopSession]] = [:]
    var topAt: Date?
    var topLoading = false
    var ledgerLoading = false

    /// Relevés des 8 derniers jours pour tous les profils (badges et courbes) : quelques millisecondes. Servent à
    /// la vue Quotas et à la fenêtre de la barre des menus.
    func reloadReadings(_ db: DatabaseQueue) async {
        readings = (try? await db.read { try QuotaQueries.history($0, days: 8) }) ?? [:]
    }
}

// MARK: - Bascule entre profils et onglets

struct SwitchBanner: View {
    @Environment(\.theme) private var theme
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.left.arrow.right").foregroundStyle(theme.warn).accessibilityHidden(true)
            Text(text).font(Typo.body).foregroundStyle(theme.text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(theme.warn.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// Un onglet par profil, avec ce qui reste de la semaine : vert, orange sous 35 %, rouge sous 15 % ou en retard
/// sur le rythme, gris si le relevé a plus d'une heure (la barre latérale d'Agent Burn).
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
                            Text((c.plan.map { "Claude \($0)" } ?? (c.windows.isEmpty ? "pas de relevé" : "Claude"))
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
                .accessibilityLabel(c.weeklyLeft.map { L(format: "Profil %@, %lld pour cent restants sur la semaine", c.label, Int($0.rounded())) }
                                    ?? L(format: "Profil %@", c.label))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder func badge(_ c: QuotaCardData) -> some View {
        if let left = c.weeklyLeft {
            let old = c.readAt.map { nowMs() - $0 > 3_600_000 } ?? true
            let behind = c.forecast("seven_day")?.behindPace ?? false
            let tone = old ? theme.muted : left < 15 || behind ? theme.bad : left < 35 ? theme.warn : theme.ok
            Text(QuotaText.percent(left.rounded()))
                .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                .foregroundStyle(tone)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(tone.opacity(0.14), in: Capsule())
                .help("Reste de la semaine, relevé \(Format.ago(c.readAt))")
        }
    }
}

// MARK: - Carte du profil (Split Deck)

struct ProfileQuotaCard: View {
    @Environment(\.theme) private var theme
    let card: QuotaCardData
    let readings: [String: [QuotaReading]]
    let now: Date
    let refreshing: Bool
    let refresh: () -> Void

    var weekly: QuotaForecast? { card.forecast("seven_day") }
    var session: QuotaForecast? { card.session(now: now) }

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
                if let price = card.pricePerMonth {
                    Text("\(Format.dollars(price)) / mois").font(Typo.secondary).foregroundStyle(theme.muted).monospacedDigit()
                }
                if let at = card.readAt { freshness(at) }
                if card.direct {
                    Button(refreshing ? "Relevé…" : "Relever maintenant", action: refresh).disabled(refreshing).controlSize(.small)
                }
            }
            if let line = card.accountLine {
                Text(card.sharedFrom.map { "\(line) · relevé repris de \($0)" } ?? line)
                    .font(Typo.secondary).foregroundStyle(theme.muted).padding(.top, -10)
            }
            if let v = QuotaVerdicts.verdict(session: session, weekly: weekly, now: now) { VerdictBanner(verdict: v) }
            if !card.windows.isEmpty {
                HStack(alignment: .top, spacing: 14) {
                    if card.hasSessionLimit {
                        LimitPanel(title: L("Session de 5 h"), forecast: session, samples: samples(session), now: now, tint: theme.accent,
                                   used: card.win("five_hour")?.utilization,
                                   resetsAt: card.win("five_hour")?.resetsAt.map { Date(ms: $0) })
                    }
                    // Seule (offres sans fenêtre de 5 h), la courbe de la semaine prend toute la largeur : plus haute.
                    LimitPanel(title: L("Semaine"), forecast: weekly, samples: samples(weekly), earlier: earlier(weekly), now: now, tint: theme.accent,
                               used: card.win("seven_day")?.utilization, resetsAt: card.win("seven_day")?.resetsAt.map { Date(ms: $0) },
                               chartHeight: card.hasSessionLimit ? 150 : 240)
                }
            }
            if !card.scoped.isEmpty {
                Divider()
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 28, alignment: .top), count: min(2, card.scoped.count)),
                          alignment: .leading, spacing: 14) {
                    ForEach(card.scoped, id: \.window) { w in
                        MeterRow(title: L(format: "%@ · semaine", w.window.replacingOccurrences(of: "seven_day:", with: "")), used: w.utilization, tint: theme.accent)
                    }
                }
            }
            if card.windows.isEmpty && !card.direct {
                if card.statusline {
                    Text("Pas encore de relevé : il arrive avec la prochaine réponse de Claude Code dans ce profil.")
                        .font(Typo.secondary).foregroundStyle(theme.muted)
                } else {
                    StatuslineRow(card: card)
                }
            } else if card.windows.isEmpty {
                Text(card.error.map { "Pas de relevé : \($0)" } ?? "Pas encore de relevé. Le démon relève toutes les 5 minutes.")
                    .font(Typo.secondary).foregroundStyle(theme.muted)
            } else if let e = card.error {
                Label("Dernier relevé gardé : \(e)", systemImage: "exclamationmark.triangle").font(Typo.secondary).foregroundStyle(theme.warn)
            }
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.cardLine))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Quotas du profil \(card.label)")
    }

    func freshness(_ at: Int64) -> some View {
        let fresh = (weekly ?? session)?.isFresh(at: now) ?? (nowMs() - at < 15 * 60_000)
        let ok = fresh && card.error == nil
        return HStack(spacing: 6) {
            Circle().fill(ok ? theme.ok : theme.warn).frame(width: 7, height: 7)
            Text(QuotaText.format(Date(ms: at), "HH:mm")).font(Typo.secondary).foregroundStyle(theme.muted).monospacedDigit()
        }
        .help(ok ? (card.source == "statusline" ? "Relevé par la statusline, à chaque réponse de Claude Code" : "Relevé direct, toutes les 5 minutes")
                 : card.error ?? "Dernier relevé connu, mise à jour en attente.")
        .accessibilityElement(children: .combine)
    }
}

struct VerdictBanner: View {
    @Environment(\.theme) private var theme
    let verdict: QuotaVerdict

    var body: some View {
        let tone = verdict.atRisk ? theme.bad : theme.ok
        HStack(spacing: 10) {
            Image(systemName: verdict.atRisk ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 14)).foregroundStyle(tone).accessibilityHidden(true)
            (Text(verdict.headline).fontWeight(.semibold).foregroundStyle(verdict.atRisk ? tone : theme.text)
                + Text(" " + verdict.detail).foregroundStyle(theme.muted))
                .font(.system(size: 13)).monospacedDigit()
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(tone.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// Une limite : ce qui reste, l'écart au rythme, le compte à rebours et la courbe jusqu'à la réinitialisation.
/// Sans relevé exploitable, la valeur du compte et une barre simple.
struct LimitPanel: View {
    @Environment(\.theme) private var theme
    /// Déjà traduit par l'appelant.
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
    var remaining: Double? {
        if let forecast { return forecast.remaining }
        if hasReset { return 100 }
        return used.map { max(0, min(100, 100 - $0)) }
    }
    var paceDelta: Double? { forecast?.paceDelta }
    var behind: Bool { (paceDelta ?? 0) < -0.05 }
    var atRisk: Bool { forecast?.runsOut ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text(title.uppercased()).font(.system(size: 11, weight: .semibold)).tracking(0.6).foregroundStyle(theme.muted)
                    if let f = forecast, !f.isFresh(at: now) {
                        Image(systemName: "clock.badge.exclamationmark").font(.system(size: 11)).foregroundStyle(theme.warn)
                            .help("Dernier relevé connu, mise à jour en attente.")
                            .accessibilityLabel("Dernier relevé connu, mise à jour en attente")
                    }
                    Spacer(minLength: 8)
                    resetText
                }
                HStack(alignment: .center, spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(remaining.map(QuotaText.percent) ?? "—")
                            .font(.system(size: 40, weight: .semibold, design: .rounded)).monospacedDigit()
                            .foregroundStyle(behind ? theme.bad : theme.text)
                            .contentTransition(.numericText())
                        Text("restants").font(.system(size: 14)).foregroundStyle(theme.muted)
                    }
                    .lineLimit(1).minimumScaleFactor(0.7)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(remaining.map { L(format: "%@ : %lld pour cent restants", title, Int($0.rounded())) }
                                        ?? L(format: "%@ : relevé inconnu", title))
                    Spacer(minLength: 8)
                    if let paceDelta { PaceBadge(delta: paceDelta) }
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
                    Text(hasReset || resetsAt == nil ? "Fenêtre close : la prochaine requête en ouvre une nouvelle." : "La courbe apparaît au prochain relevé.")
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
                    Text("Réinitialisée")
                } else {
                    Text("Réinitialisation dans ") + Text(QuotaText.duration(reset.timeIntervalSince(now))).fontWeight(.semibold).foregroundStyle(theme.text)
                }
            }
            .font(.system(size: 12)).foregroundStyle(theme.muted).monospacedDigit()
            .lineLimit(1).fixedSize()
            .help("Réinitialisation \(QuotaText.resetDate(reset, now: now))")
        }
    }
}

/// « +10 pts d'avance » / « −18 pts de retard » : ce qui reste moins le rythme régulier.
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
            .help("Ce qui reste maintenant, moins ce qu'il resterait à rythme régulier jusqu'à la réinitialisation.")
    }
}

/// Limite par modèle : titre, barre fine et ce qui reste.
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
                + Text(" restants").foregroundStyle(theme.muted))
                .font(.system(size: 13)).monospacedDigit().lineLimit(1).fixedSize()
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Conseils et sessions

struct AdviceCard: View {
    @Environment(\.theme) private var theme
    let advice: [QuotaAdvice]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Conseils", systemImage: "lightbulb").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
            ForEach(advice) { a in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: symbol(a.kind)).font(.system(size: 13))
                        .foregroundStyle(a.kind == .headroom ? theme.ok : theme.accent).accessibilityHidden(true)
                    (Text(a.headline).fontWeight(.semibold).foregroundStyle(theme.text) + Text(" " + a.detail).foregroundStyle(theme.muted))
                        .font(.system(size: 13)).monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("Estimations : chaque modèle est supposé peser sur les limites comme son tarif API ; Anthropic ne publie pas les poids exacts.")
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
            Text("Consomment le plus (5 dernières heures)").font(Typo.section).foregroundStyle(theme.muted)
            ForEach(top) { t in
                HStack {
                    Text(t.title).font(Typo.secondary).foregroundStyle(theme.text).lineLimit(1)
                    Spacer()
                    Text(Format.tokens(t.tokens)).font(Typo.monoSmall).foregroundStyle(theme.muted)
                    if let s = model.session(t.id), model.enabledProfiles.count > 1 {
                        Menu("Déplacer vers") {
                            ForEach(model.enabledProfiles.filter { $0.id != card.profileID }, id: \.id) { p in
                                Button(p.displayLabel) { model.move([s], to: p) }
                            }
                        }
                        .menuStyle(.borderlessButton).fixedSize()
                        .accessibilityLabel("Déplacer « \(t.title) » vers un autre profil")
                    }
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.cardLine))
    }
}

// MARK: - Consommation au tarif API

/// Ce que le profil a consommé sur 30 jours, au tarif API : chiffres clés, activité par jour, modèles, jetons par
/// type, et la valeur rapportée au prix de l'abonnement.
struct EconomicsSection: View {
    @Environment(\.theme) private var theme
    let card: QuotaCardData
    let mix: UsageMix

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                stat("Valeur au tarif API", Format.dollars(mix.totalCost), "30 derniers jours")
                stat("Jetons", Format.tokens(mix.totalTokens), L(format: "%@ réponses", mix.models.reduce(0) { $0 + $1.turns }.formatted(.number.locale(Format.locale))))
                stat("Jetons par dollar", mix.totalCost > 0 ? Format.tokens(Int64(Double(mix.totalTokens) / mix.totalCost)) : "—", "le cache en fait l'essentiel")
                stat("Modèles", "\(mix.models.count)", mix.models.first.map { L(format: "surtout %@", short($0.model)) } ?? "")
            }
            HStack(alignment: .top, spacing: 14) {
                activity.frame(maxWidth: .infinity)
                subscription.frame(width: 260)
            }
            .fixedSize(horizontal: false, vertical: true)
            if !mix.models.isEmpty { models }
            tokens
            HStack {
                Label("Les montants sont la consommation au tarif API, pas ta facture d'abonnement.", systemImage: "info.circle")
                Spacer()
                if mix.unpriced > 0 {
                    Text("\(mix.unpriced.formatted(.number.locale(Format.locale))) réponses non chiffrées (modèle inconnu ou cache non ventilé)")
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
                Text("Activité par jour").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                Chart(mix.daily) { d in
                    BarMark(x: .value("Jour", d.day, unit: .day), y: .value("Valeur", d.cost))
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
                .accessibilityLabel("Valeur au tarif API par jour sur 30 jours")
            }
        }
    }

    var subscription: some View {
        box {
            VStack(alignment: .leading, spacing: 12) {
                Text("Économie de l'abonnement").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                line("30 derniers jours, tarif API", Format.dollars(mix.totalCost))
                line(card.plan.map { L(format: "Abonnement %@", $0) } ?? L("Abonnement"), card.pricePerMonth.map { L(format: "%@ / mois", Format.dollars($0)) } ?? L("inconnu"))
                Divider()
                if let price = card.pricePerMonth, price > 0 {
                    let multiple = mix.totalCost / price
                    HStack(alignment: .firstTextBaseline) {
                        Text("Valeur de l'abonnement").font(Typo.secondary).foregroundStyle(theme.muted)
                        Spacer()
                        Text(multiple.formatted(.number.precision(.fractionLength(multiple >= 10 ? 0 : 1)).locale(Format.locale)) + " ×")
                            .font(.system(size: 20, weight: .semibold, design: .rounded)).monospacedDigit()
                            .foregroundStyle(multiple >= 1 ? theme.ok : theme.warn)
                    }
                    Text(multiple >= 1 ? "Au tarif API, ces 30 jours auraient coûté \(Format.dollars(mix.totalCost - price)) de plus que l'abonnement."
                                       : "L'abonnement coûte plus que ce que tu en tires au tarif API.")
                        .font(.system(size: 11)).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Offre inconnue : le fichier de compte de Claude Code ne la donne pas.")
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
                Text("Modèles").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                HStack {
                    Text("Modèle").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Jetons").frame(width: 90, alignment: .trailing)
                    Text("Valeur").frame(width: 90, alignment: .trailing)
                    Text("Part").frame(width: 150, alignment: .trailing)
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
        let parts: [(String, Int64)] = [("Entrée", mix.input), ("Sortie", mix.output), ("Écriture du cache", mix.cacheWrite), ("Lecture du cache", mix.cacheRead)]
        return box {
            VStack(alignment: .leading, spacing: 10) {
                Text("Jetons par type").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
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
