import AgtCore
import AgtQuota
import SwiftUI

/// Quotas colleagues share with a peer-to-peer team (`peer.quotas`), and whether this Mac shares its own.
struct TeamQuotaTeam: Decodable, Identifiable, Hashable {
    var team: String
    var name: String
    var sharing: Bool
    var colleagues: Int
    var people: [Person]
    var id: String { team }

    struct Person: Decodable, Identifiable, Hashable {
        var account: String
        var name: String
        var updated_at: Int64
        var accounts: [Account]
        var id: String { account }
    }

    struct Account: Decodable, Identifiable, Hashable {
        var id: String
        var label: String
        var plan: String?
        var read_at: Int64
        var windows: [Win]
    }

    struct Win: Decodable, Hashable {
        var window: String
        var used: Int
        var resets_at: Int64?
    }
}

extension AppModel {
    func refreshTeamQuotas() {
        Task {
            guard let r = try? await client.call("peer.quotas"), let teams = try? r["teams"]?.decode([TeamQuotaTeam].self) else { return }
            if teams != teamQuotas { teamQuotas = teams }
        }
    }
}

/// Quotas view: what is left to the colleagues who share their quotas, per team.
struct TeamQuotasCard: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    let teams: [TeamQuotaTeam]

    /// A snapshot older than this: the colleague's Mac is probably asleep or offline.
    static let staleMs: Int64 = 2 * 3_600_000

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { ctx in
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "person.2").foregroundStyle(theme.accent).accessibilityHidden(true)
                    Text("Team quotas").font(.system(size: 15, weight: .semibold)).foregroundStyle(theme.text)
                    Spacer()
                }
                ForEach(teams) { t in
                    if teams.count > 1 { Text(t.name).font(Typo.section).foregroundStyle(theme.muted) }
                    if t.people.isEmpty {
                        Text(t.colleagues == 0 ? L("No colleague in this team yet.") : L("No colleague shares their quotas yet."))
                            .font(Typo.secondary).foregroundStyle(theme.muted)
                    }
                    ForEach(t.people) { p in person(p, now: ctx.date) }
                    if !t.sharing {
                        HStack(spacing: 8) {
                            Text(L(format: "You do not share yours with %@.", t.name)).font(Typo.secondary).foregroundStyle(theme.muted)
                            Button("Share mine…") { model.settingsRequest = SettingsPane.team.rawValue }.buttonStyle(.link).font(Typo.secondary)
                        }
                    }
                }
            }
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.cardLine))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Team quotas")
    }

    @ViewBuilder func person(_ p: TeamQuotaTeam.Person, now: Date) -> some View {
        let stale = Int64(now.timeIntervalSince1970 * 1000) - p.updated_at > Self.staleMs
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(p.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
                Spacer()
                Circle().fill(stale ? theme.warn : theme.ok).frame(width: 7, height: 7)
                Text(QuotaText.format(Date(ms: p.updated_at), Calendar.current.isDate(Date(ms: p.updated_at), inSameDayAs: now) ? "HH:mm" : "EEE HH:mm"))
                    .font(Typo.secondary).foregroundStyle(theme.muted).monospacedDigit()
            }
            .help(stale ? L("Not updated for over two hours: their Mac is probably asleep or offline.") : L("Updated after each change, every 30 minutes at most."))
            if p.accounts.isEmpty {
                Text("No reading on their Mac yet.").font(Typo.secondary).foregroundStyle(theme.muted)
            }
            ForEach(p.accounts) { a in
                // Their Mac may keep sending a reading it can no longer renew: its date says so, and the pace is dropped.
                let old = Int64(now.timeIntervalSince1970 * 1000) - a.read_at > Self.staleMs
                VStack(alignment: .leading, spacing: 6) {
                    Text([a.label, a.plan.map { "Claude \($0)" },
                          old ? L(format: "read %@", QuotaText.readDate(Date(ms: a.read_at), now: now)) : nil].compactMap { $0 }.joined(separator: " · "))
                        .font(Typo.secondary).foregroundStyle(theme.muted)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 28, alignment: .top), count: min(2, max(1, a.windows.count))),
                              alignment: .leading, spacing: 8) {
                        ForEach(a.windows, id: \.window) { w in
                            HStack(spacing: 10) {
                                MeterRow(title: QuotaCardData.windowLabel(w.window), used: Double(w.used), tint: theme.accent)
                                if !old, let d = Self.pace(w, readAt: a.read_at) { PaceBadge(delta: d) }
                            }
                        }
                    }
                    if let resets = resets(a, now: now) {
                        Text(resets).font(Typo.secondary).foregroundStyle(theme.muted)
                    }
                }
                .padding(.leading, 12)
            }
        }
        .opacity(stale ? 0.7 : 1)
        .accessibilityElement(children: .combine)
    }

    /// Gap to the steady pace at the colleague's reading, as on this Mac's own cards (`QuotaForecast.paceDelta`): what is
    /// left minus what would be left at a steady pace until the reset. nil without a reset after the reading.
    static func pace(_ w: TeamQuotaTeam.Win, readAt: Int64) -> Double? {
        guard let r = w.resets_at, r > readAt else { return nil }
        return QuotaForecast(window: w.window, used: Double(w.used), observedAt: Date(ms: readAt), reset: Date(ms: r)).paceDelta
    }

    /// "5 h: resets 14:20 · Week: resets Fri 20:59", for the windows whose reset is known.
    func resets(_ a: TeamQuotaTeam.Account, now: Date) -> String? {
        let parts = a.windows.compactMap { w -> String? in
            guard let r = w.resets_at.map({ Date(ms: $0) }), r > now else { return nil }
            let when = QuotaText.format(r, Calendar.current.isDate(r, inSameDayAs: now) ? "HH:mm" : "EEE HH:mm")
            return L(format: "%@: resets %@", QuotaCardData.windowLabel(w.window), when)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
