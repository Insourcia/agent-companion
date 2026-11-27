import AgtCore
import AgtQuota
import SwiftUI

/// État « bloquée par une limite » d'une session (`sessions.limit`), lu par la fiche.
struct SessionLimitState: Equatable {
    var window: String?
    var resetsAt: Date
    /// `event` : message de limite dans le transcript ; `account` : fenêtre du compte relevée épuisée.
    var source: String
    var profile: String
    var moveTo: (label: String, configDir: String, headroom: Int)?
    var wakeAt: Date?

    static func == (a: Self, b: Self) -> Bool {
        a.window == b.window && a.resetsAt == b.resetsAt && a.source == b.source && a.profile == b.profile
            && a.moveTo?.configDir == b.moveTo?.configDir && a.moveTo?.headroom == b.moveTo?.headroom && a.wakeAt == b.wakeAt
    }

    init?(_ v: JSONValue) {
        guard let b = v["blocked"], let r = b["resets_at"]?.intValue else { return nil }
        window = b["window"]?.stringValue
        resetsAt = Date(timeIntervalSince1970: Double(r) / 1000)
        source = b["source"]?.stringValue ?? "event"
        profile = v["profile"]?.stringValue ?? ""
        if let m = v["move_to"], let l = m["label"]?.stringValue, let c = m["config_dir"]?.stringValue {
            moveTo = (l, c, Int(m["headroom"]?.doubleValue ?? 0))
        }
        wakeAt = v["wake_at"]?.intValue.map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }
}

@MainActor
final class LimitLoader: ObservableObject {
    @Published var state: SessionLimitState?
    /// Réveil programmé, même quand la limite n'est plus lue (passée ou levée) : on peut encore l'annuler.
    @Published var wakeAt: Date?

    func load(_ model: AppModel, _ id: String) {
        guard model.daemonConnected else { return }
        Task {
            guard let v = try? await model.client.call("sessions.limit", ["id": .string(id)]) else { return }
            let s = SessionLimitState(v)
            if s != state { state = s }
            wakeAt = v["wake_at"]?.intValue.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        }
    }
}

/// Bandeau de la fiche d'une session bloquée par une limite : la déplacer vers le compte
/// qui a le plus de marge, ou la réveiller à la réinitialisation. Rien ne part sans clic ; un nouveau tour dans
/// la session annule le réveil.
struct LimitBanner: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @StateObject private var loader = LimitLoader()
    let session: SessionSummary
    @State private var busy = false

    var body: some View {
        Group {
            if let s = loader.state, session.state != .archivee {
                banner(s)
            } else if let w = loader.wakeAt {
                HStack(spacing: 10) {
                    Image(systemName: "alarm").foregroundStyle(theme.muted).accessibilityHidden(true)
                    Text("Réveil prévu à \(Self.time(w))").font(Typo.secondary).foregroundStyle(theme.muted)
                    Button("Annuler le réveil") { cancelWake() }.themedButton()
                    Spacer(minLength: 0)
                }
            }
        }
        .onAppear { loader.load(model, session.id) }
        .onChange(of: model.lastDataAt) { _, _ in loader.load(model, session.id) }
    }

    static func time(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "EEE HH:mm"
        return f.string(from: d)
    }

    func title(_ s: SessionLimitState) -> String {
        let at = Self.time(s.resetsAt)
        switch s.window {
        case "five_hour": return L(format: "Limite de 5 h atteinte sur %@ : reprise à %@", s.profile, at)
        case "seven_day": return L(format: "Limite de la semaine atteinte sur %@ : reprise à %@", s.profile, at)
        default: return L(format: "Limite atteinte sur %@ : reprise à %@", s.profile, at)
        }
    }

    func banner(_ s: SessionLimitState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "hourglass").foregroundStyle(theme.warn).accessibilityHidden(true)
                Text(title(s)).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            if s.source == "account" {
                Text("Le compte est épuisé d'après le dernier relevé : la session s'arrêtera au prochain tour.")
                    .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            FlowLayout(spacing: 8, lineSpacing: 6) {
                if let m = s.moveTo {
                    Button { relocate(m.configDir) } label: {
                        Label(L(format: "Déplacer vers %@", m.label), systemImage: "arrow.left.arrow.right")
                    }
                    .themedButton(primary: true)
                    .help(L(format: "%@ garde %lld %% de marge. La session est endormie, copiée vers ce compte, puis reprise dans un nouvel onglet.", m.label, m.headroom))
                }
                if let w = s.wakeAt {
                    Text("Réveil prévu à \(Self.time(w))").font(Typo.secondary).foregroundStyle(theme.muted)
                    Button("Annuler le réveil") { cancelWake() }.themedButton()
                } else {
                    Button { scheduleWake() } label: {
                        Label(L(format: "Réveiller à %@", Self.time(s.resetsAt.addingTimeInterval(60))), systemImage: "alarm")
                    }
                    .themedButton(primary: s.moveTo == nil)
                    .help("La session est endormie d'ici là, puis reprise dans un nouvel onglet à la réinitialisation. Un nouveau message dans la session annule le réveil.")
                }
            }
            .disabled(busy || !model.daemonConnected)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(theme.warn.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    func relocate(_ configDir: String) {
        busy = true
        Task {
            if let r = await model.act("sessions.relocate", ["id": .string(session.id), "to": .string(configDir)]) {
                model.undo = UndoBanner(text: L(format: "Session déplacée vers %@ et reprise", r["to"]?.stringValue ?? configDir), sessions: [])
            }
            busy = false
            loader.load(model, session.id)
        }
    }

    func scheduleWake() {
        busy = true
        Task {
            if let r = await model.act("sessions.limit.wake", ["id": .string(session.id)]), let at = r["wake_at"]?.intValue {
                let t = Self.time(Date(timeIntervalSince1970: Double(at) / 1000))
                model.undo = UndoBanner(text: r["slept"]?.boolValue == true ? L(format: "Session endormie, réveil à %@", t)
                                        : L(format: "Réveil prévu à %@", t), sessions: [])
            }
            busy = false
            loader.load(model, session.id)
        }
    }

    func cancelWake() {
        Task {
            _ = await model.act("sessions.limit.wake", ["id": .string(session.id), "cancel": true])
            loader.load(model, session.id)
        }
    }
}
