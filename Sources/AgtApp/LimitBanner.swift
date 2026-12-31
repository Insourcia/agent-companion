import AgtCore
import AgtQuota
import SwiftUI

/// "Blocked by a limit" state of a session (`sessions.limit`), read by the sheet.
struct SessionLimitState: Equatable {
    var window: String?
    var resetsAt: Date
    /// `event`: limit message in the transcript; `account`: account window recorded as exhausted.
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

/// Running session whose account is about to hit a usage limit (`sessions.limit` → `near`, `LimitGuard`), with the
/// time Agent Companion asked it to wrap up, if it did.
struct NearLimitState: Equatable {
    struct Move: Equatable { var label: String; var configDir: String; var headroom: Int }
    var window: String
    var used: Double
    var resetsAt: Date
    var runsOutAt: Date?
    var askedAt: Date?
    var profile: String
    var moveTo: Move?

    init?(_ v: JSONValue) {
        guard let n = v["near"], let w = n["window"]?.stringValue, let used = n["used"]?.doubleValue,
              let r = n["resets_at"]?.intValue else { return nil }
        window = w
        self.used = used
        resetsAt = Self.date(r)
        runsOutAt = n["runs_out_at"]?.intValue.map(Self.date)
        askedAt = n["asked_at"]?.intValue.map(Self.date)
        profile = v["profile"]?.stringValue ?? ""
        if let m = v["move_to"], let l = m["label"]?.stringValue, let c = m["config_dir"]?.stringValue {
            moveTo = Move(label: l, configDir: c, headroom: Int(m["headroom"]?.doubleValue ?? 0))
        }
    }

    static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
}

@MainActor
final class LimitLoader: ObservableObject {
    @Published var state: SessionLimitState?
    @Published var near: NearLimitState?
    /// Scheduled wake-up, even when the limit is no longer read (past or lifted): it can still be cancelled.
    @Published var wakeAt: Date?

    func load(_ model: AppModel, _ id: String) {
        // Screenshots: `AGT_SNAPSHOT_LIMIT` holds a `sessions.limit` answer, shown on every session.
        if SceneSnapshots.active, let raw = ProcessInfo.processInfo.environment["AGT_SNAPSHOT_LIMIT"],
           let v = try? JSONDecoder().decode(JSONValue.self, from: Data(raw.utf8)) {
            state = SessionLimitState(v)
            near = NearLimitState(v)
            return
        }
        guard model.daemonConnected else { return }
        Task {
            guard let v = try? await model.client.call("sessions.limit", ["id": .string(id)]) else { return }
            let s = SessionLimitState(v)
            if s != state { state = s }
            let n = NearLimitState(v)
            if n != near { near = n }
            wakeAt = v["wake_at"]?.intValue.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        }
    }
}

/// Sheet banner of a session blocked by a limit: move it to the account
/// with the most headroom, or wake it up at the reset. Nothing goes out without a click; a new turn in
/// the session cancels the wake-up.
struct LimitBanner: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @ObservedObject var loader: LimitLoader
    let session: SessionSummary
    @State private var busy = false

    var body: some View {
        Group {
            if let s = loader.state, session.state != .readOnly {
                banner(s)
            } else if let n = loader.near, session.state.isLive {
                nearBanner(n)
            } else if let w = loader.wakeAt {
                HStack(spacing: 10) {
                    Image(systemName: "alarm").foregroundStyle(theme.muted).accessibilityHidden(true)
                    Text("Wake-up set for \(Self.time(w))").font(Typo.secondary).foregroundStyle(theme.muted)
                    Button("Cancel wake-up") { cancelWake() }.themedButton()
                    Spacer(minLength: 0)
                }
            }
        }
    }

    static func time(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "EEE HH:mm"
        return f.string(from: d)
    }

    func title(_ s: SessionLimitState) -> String {
        let at = Self.time(s.resetsAt)
        switch s.window {
        case "five_hour": return L(format: "5-hour limit reached on %@: resumes at %@", s.profile, at)
        case "seven_day": return L(format: "Weekly limit reached on %@: resumes at %@", s.profile, at)
        default: return L(format: "Limit reached on %@: resumes at %@", s.profile, at)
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
                Text("The account is used up according to the latest reading: the session will stop on its next turn.")
                    .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            FlowLayout(spacing: 8, lineSpacing: 6) {
                if let m = s.moveTo {
                    Button { relocate(m.configDir) } label: {
                        Label(L(format: "Move to %@", m.label), systemImage: "arrow.left.arrow.right")
                    }
                    .themedButton(primary: true)
                    .help(L(format: "%@ has %lld%% left. The session is put to sleep, copied to that account, then resumed in a new tab.", m.label, m.headroom))
                }
                if let w = s.wakeAt {
                    Text("Wake-up set for \(Self.time(w))").font(Typo.secondary).foregroundStyle(theme.muted)
                    Button("Cancel wake-up") { cancelWake() }.themedButton()
                } else {
                    Button { scheduleWake() } label: {
                        Label(L(format: "Wake at %@", Self.time(s.resetsAt.addingTimeInterval(60))), systemImage: "alarm")
                    }
                    .themedButton(primary: s.moveTo == nil)
                    .help("The session sleeps until then, then resumes in a new tab when the limit resets. A new message in the session cancels the wake-up.")
                }
            }
            .disabled(busy || !model.daemonConnected)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(theme.warn.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// Before the limit: how close the account is, what was asked of the session, and the move to an account with
    /// headroom. The move waits for the end of the turn: a working session cannot be moved.
    func nearBanner(_ n: NearLimitState) -> some View {
        let working = session.liveStatus == "busy"
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "gauge.with.dots.needle.67percent").foregroundStyle(theme.warn).accessibilityHidden(true)
                Text(L(format: "%1$@ at %2$lld%% of its %3$@", n.profile, Int64(n.used.rounded()), LimitGuard.windowName(n.window)))
                    .font(Typo.body.weight(.semibold)).foregroundStyle(theme.text).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            HStack(spacing: 10) {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(theme.raise)
                        Capsule().fill(n.used >= LimitGuard.alwaysAbove ? theme.bad : theme.warn)
                            .frame(width: max(2, g.size.width * min(n.used, 100) / 100))
                    }
                }
                .frame(height: 4)
                .accessibilityHidden(true)
                Text(L(format: "resets at %@", Self.time(n.resetsAt))).font(Typo.secondary).foregroundStyle(theme.muted)
                    .monospacedDigit().fixedSize()
            }
            .padding(.leading, 26)
            Text(nearDetail(n, working: working)).font(Typo.secondary).foregroundStyle(theme.muted).monospacedDigit()
                .fixedSize(horizontal: false, vertical: true).padding(.leading, 26)
            let card = model.quotaCards.first { $0.label == n.profile }
            if n.moveTo != nil || card != nil {
                FlowLayout(spacing: 10, lineSpacing: 6) {
                    if let m = n.moveTo {
                        Button { relocate(m.configDir) } label: {
                            Label(L(format: "Move to %@", m.label), systemImage: "arrow.left.arrow.right")
                        }
                        .themedButton(primary: !working)
                        .fixedSize()
                        .disabled(busy || working || !model.daemonConnected)
                        .help(L(format: "%@ has %lld%% left. The session is put to sleep, copied to that account, then resumed in a new tab.", m.label, Int64(m.headroom)))
                    }
                    // Possible in the middle of a turn, unlike the move, and for every session of the account.
                    if let card {
                        Button { model.switchRequest = .init(card: card, mode: .effort) } label: {
                            Label("Lower the effort…", systemImage: "slider.horizontal.3")
                        }
                        .themedButton(primary: working || n.moveTo == nil)
                        .fixedSize()
                        .help("Change the effort of the open sessions of this profile, to spare its quota.")
                    }
                    if let m = n.moveTo {
                        Text(working ? L("Move possible once its turn ends") : L(format: "%lld%% left there", Int64(m.headroom)))
                            .font(Typo.secondary).foregroundStyle(theme.muted).monospacedDigit()
                    }
                }
                .padding(.leading, 26)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(theme.warn.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    func nearDetail(_ n: NearLimitState, working: Bool) -> String {
        if let a = n.askedAt {
            return working ? L(format: "Asked at %@ to finish its step and to end its turn with what is left.", Self.time(a))
                : L(format: "Asked at %@ to wrap up before the limit: its last reply lists what is left.", Self.time(a))
        }
        if let r = n.runsOutAt {
            return L(format: "At this pace the limit is reached around %@, before the reset.", Self.time(r))
        }
        return L("Close to the limit: the session stops wherever it is when the limit is reached.")
    }

    func relocate(_ configDir: String) {
        busy = true
        Task {
            if let r = await model.act("sessions.relocate", ["id": .string(session.id), "to": .string(configDir)]) {
                model.undo = UndoBanner(text: L(format: "Session moved to %@ and resumed", r["to"]?.stringValue ?? configDir), sessions: [])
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
                model.undo = UndoBanner(text: r["slept"]?.boolValue == true ? L(format: "Session asleep, wake-up at %@", t)
                                        : L(format: "Wake-up set for %@", t), sessions: [])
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
