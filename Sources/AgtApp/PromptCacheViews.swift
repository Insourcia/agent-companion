import AgtCore
import AgtQuota
import SwiftUI

/// How close a warm prompt cache is to expiring. The countdown only gets loud near the end: a session
/// that just finished its turn has minutes left, and saying so in orange from the first second would be noise.
enum CacheUrgency: Equatable {
    case calm, soon, last, cold

    /// The last stretch, when the menu bar starts counting down: 2 minutes of a 5-minute cache,
    /// 10 minutes of a 1-hour one.
    static func window(_ c: PromptCache) -> TimeInterval { c.isLong ? 600 : 120 }

    init(_ c: PromptCache, at now: Date) {
        let left = c.remaining(at: now)
        self = left <= 0 ? .cold : left <= 30 ? .last : left <= Self.window(c) ? .soon : .calm
    }

    /// m:ss, rounded up so the count ends on 0:01 rather than showing 0:00 on a cache still warm.
    static func clock(_ t: TimeInterval) -> String {
        let s = Int(t.rounded(.up))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

extension PromptCache {
    /// Tooltip and spoken text: what replying now saves.
    func explanation(at now: Date) -> String {
        let tokens = Format.tokens(contextTokens)
        guard isWarm(at: now) else {
            if let cold = coldCost {
                return L(format: "Prompt cache expired: the next message writes %@ tokens again (%@ at API prices).", tokens, Format.dollars(cold))
            }
            return L(format: "Prompt cache expired: the next message writes %@ tokens again.", tokens)
        }
        let left = CacheUrgency.clock(remaining(at: now))
        if let warm = warmCost, let cold = coldCost {
            return L(format: "Prompt cache warm for %@: a reply before then reads %@ tokens from the cache (%@ at API prices) instead of writing them again (%@).",
                     left, tokens, Format.dollars(warm), Format.dollars(cold))
        }
        return L(format: "Prompt cache warm for %@: a reply before then reads %@ tokens from the cache instead of writing them again.", left, tokens)
    }
}

/// Flame and time left while the cache is warm, a snowflake once it has expired. Used next to a waiting
/// session (list strip, menu bar window) where it answers "is it worth replying now?".
struct CacheTimer: View {
    @Environment(\.theme) private var theme
    let cache: PromptCache
    var size: CGFloat = 11

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let u = CacheUrgency(cache, at: ctx.date)
            HStack(spacing: 3) {
                Image(systemName: u == .cold ? "snowflake" : "flame.fill").font(.system(size: size - 1, weight: .semibold))
                if u != .cold {
                    Text(verbatim: CacheUrgency.clock(cache.remaining(at: ctx.date)))
                        .font(.system(size: size, weight: u == .calm ? .regular : .semibold)).monospacedDigit()
                }
            }
            .foregroundStyle(color(u))
            .help(cache.explanation(at: ctx.date))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(cache.explanation(at: ctx.date))
        }
        .fixedSize()
    }

    private func color(_ u: CacheUrgency) -> Color {
        switch u {
        case .calm: theme.muted
        case .soon: theme.warn
        case .last: theme.bad
        case .cold: theme.faint
        }
    }
}

/// Inspector group: warm or cold, the time left drawn as a bar that drains, and what the next message costs
/// either way.
struct PromptCacheGroup: View {
    @Environment(\.theme) private var theme
    let cache: PromptCache
    let state: SessionState

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let now = ctx.date
            let u = CacheUrgency(cache, at: now)
            VStack(alignment: .leading, spacing: 5) {
                SectionHeader(text: "Prompt cache")
                HStack(spacing: 6) {
                    Image(systemName: u == .cold ? "snowflake" : "flame.fill")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(glyph(u)).accessibilityHidden(true)
                    if u == .cold {
                        Text("Cold since \(coldSince)").font(Typo.secondary).foregroundStyle(theme.text)
                    } else {
                        Text("Warm").font(Typo.secondary.weight(.medium)).foregroundStyle(theme.text)
                        Spacer(minLength: 4)
                        Text(verbatim: CacheUrgency.clock(cache.remaining(at: now)))
                            .font(Typo.monoSmall.weight(u == .calm ? .regular : .semibold)).foregroundStyle(u == .calm ? theme.text : glyph(u))
                    }
                }
                if u != .cold {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(theme.line)
                            Capsule().fill(glyph(u)).frame(width: max(2, g.size.width * cache.remaining(at: now) / cache.ttl))
                        }
                    }
                    .frame(height: 3)
                    .animation(.linear(duration: 1), value: Int(cache.remaining(at: now)))
                    .accessibilityHidden(true)
                }
                Text(cache.isLong ? "Kept 1 hour after each reply." : "Kept 5 minutes after each reply.")
                    .font(Typo.secondary).foregroundStyle(theme.muted)
                row("Context", L(format: "%@ tokens", Format.tokens(cache.contextTokens)))
                if let cost = cache.nextMessageCost(at: now) {
                    row(state.isLive ? "Next message" : state == .asleep ? "Waking it costs" : "Resuming it costs", Format.dollars(cost))
                }
                if u != .cold, let cold = cache.coldCost {
                    row("Once cold", Format.dollars(cold))
                }
            }
            .accessibilityElement(children: .combine)
            .help(cache.explanation(at: now))
        }
    }

    private var coldSince: String {
        Calendar.current.isDateInToday(cache.expiresAt) ? LimitBanner.time(cache.expiresAt)
            : Format.date(Int64(cache.expiresAt.timeIntervalSince1970 * 1000))
    }

    private func glyph(_ u: CacheUrgency) -> Color {
        switch u {
        case .calm: theme.warn
        case .soon: theme.warn
        case .last: theme.bad
        case .cold: theme.accent
        }
    }

    private func row(_ k: LocalizedStringKey, _ v: String) -> some View {
        HStack {
            Text(k).font(Typo.secondary).foregroundStyle(theme.muted)
            Spacer()
            Text(verbatim: v).font(Typo.monoSmall).foregroundStyle(theme.text)
        }
    }
}

/// The waiting session whose cache expires first, while it is in its last stretch: what the menu bar counts
/// down. `nil` the rest of the time, so the bar stays as it was.
struct CacheCountdown: Equatable {
    static let settingKey = "menubar.cacheCountdown"
    var sessionID: String
    var title: String
    var seconds: Int
    var urgency: CacheUrgency
}

@MainActor
final class CacheCountdownStore: ObservableObject {
    @Published var value: CacheCountdown?
}
