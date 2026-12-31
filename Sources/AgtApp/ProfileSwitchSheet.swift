import AgtCore
import SwiftUI

/// Moving the recent sessions of a profile short of quota to another (`sessions.switch_plan`, `sessions.switch`):
/// the sessions are listed and checked, then moved one after the other; the outcome shows on each row. The same window
/// also changes the effort of the open ones (`EffortChangeView`), the other way to spare a quota.
struct ProfileSwitchSheet: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var model: AppModel
    let from: QuotaCardData
    @State var mode = Mode.move
    @State private var locked = false

    enum Mode: String { case move, effort }
    struct Request: Identifiable {
        var card: QuotaCardData
        var mode: Mode
        var id: String { "\(card.profileID).\(mode.rawValue)" }
    }

    struct Item: Identifiable {
        var id: String
        var title: String
        var state: String
        var caution: String?
        var outcome: String?
        var detail: String?
    }

    @State private var target: Int64?
    @State private var hours: Double = 24
    @State private var items: [Item] = []
    @State private var chosen: Set<String> = []
    @State private var missingHooks: [String] = []
    @State private var missingMCP: [String] = []
    @State private var loading = false
    @State private var running = false
    @State private var finished = false
    @State private var error: String?

    /// A profile that does not share the quotas of `card` (another account) and still has a reading.
    static func isTarget(_ c: QuotaCardData, for card: QuotaCardData) -> Bool {
        c.profileID != card.profileID && !c.windows.isEmpty && !card.sameAccountAs.contains(c.label) && !c.sameAccountAs.contains(card.label)
    }

    private var targets: [QuotaCardData] {
        model.quotaCards.filter { Self.isTarget($0, for: from) }
            .sorted { week($0) < week($1) }
    }

    private func week(_ c: QuotaCardData) -> Double { c.windows.first { $0.window == "seven_day" }?.utilization ?? 0 }

    private var targetLabel: String { targets.first { $0.profileID == target }?.label ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(mode == .move ? L(format: "Move recent sessions of %@", from.label) : L(format: "Effort of the open sessions of %@", from.label))
                .font(.title3.weight(.semibold))
            // Without another account to move to, only the effort is left.
            if !targets.isEmpty {
                Picker("", selection: $mode) {
                    Text("Move to another account").tag(Mode.move)
                    Text("Change the effort").tag(Mode.effort)
                }
                .pickerStyle(.segmented).labelsHidden()
                .disabled(running || finished || locked)
            }
            if mode == .move { moveBody } else { EffortChangeView(from: from, locked: $locked) }
        }
        .padding(20)
        .frame(width: 600)
    }

    private var moveBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 16) {
                Picker("To", selection: $target) {
                    ForEach(targets) { c in
                        Text(L(format: "%@ (%@ left this week)", c.label, "\(Int(max(0, 100 - week(c)).rounded())) %")).tag(Optional(c.profileID))
                    }
                }
                Picker("Active within", selection: $hours) {
                    Text("2 h").tag(2.0); Text("6 h").tag(6.0); Text("24 h").tag(24.0); Text("3 days").tag(72.0)
                }
            }
            .disabled(running || finished)

            if loading {
                ProgressView().frame(maxWidth: .infinity)
            } else if items.isEmpty {
                Text("No session of this profile was active in that time.").foregroundStyle(.secondary)
            } else {
                List(items) { i in row(i) }
                    .frame(minHeight: 180, maxHeight: 320)
            }

            if !missingHooks.isEmpty {
                warning(L(format: "%@ lacks the Agent Companion hooks: bus messages and wake-ups will not reach the moved sessions. Settings › Notifications installs them.", targetLabel))
            }
            if !missingMCP.isEmpty {
                warning(L(format: "MCP servers missing from %@: %@. Settings › Profiles › Share from… adds them.", targetLabel, missingMCP.joined(separator: ", ")))
            }
            Text("Open sessions finish their turn, stop, then resume in their tab on the target profile (iTerm). Text typed in their prompt and not sent is lost. Sleeping sessions will wake up there. The original copies stay, so they can be moved back later.")
                .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).font(Typo.secondary).foregroundStyle(theme.warn) }

            HStack {
                Spacer()
                if finished {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).themedButton(primary: true)
                } else {
                    // Never locked in: a session can take minutes to finish its turn, and the daemon carries on alone.
                    Button(running ? L("Close") : L("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                        .help(running ? L("The move continues in the background") : "")
                    Button(running ? L("Moving…") : L(format: "Move %lld sessions", chosen.count)) { Task { await run() } }
                        .keyboardShortcut(.defaultAction).themedButton(primary: true)
                        .disabled(running || chosen.isEmpty || target == nil)
                }
            }
        }
        .onAppear { if target == nil { target = targets.first?.profileID }; Task { await load() } }
        .onChange(of: target) { _, _ in Task { await load() } }
        .onChange(of: hours) { _, _ in Task { await load() } }
    }

    private func row(_ i: Item) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if finished || running {
                SwitchOutcomeIcon(outcome: i.outcome, running: running)
            } else {
                Toggle("", isOn: Binding(get: { chosen.contains(i.id) }, set: { on in
                    if on { chosen.insert(i.id) } else { chosen.remove(i.id) }
                })).labelsHidden()
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(i.title).lineLimit(1)
                Text(i.outcome.map(outcomeLabel) ?? stateLabel(i.state)).font(Typo.secondary).foregroundStyle(.secondary)
                if let d = i.detail ?? (i.outcome == nil ? i.caution : nil) {
                    Text(d).font(Typo.secondary).foregroundStyle(theme.warn).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func warning(_ s: String) -> some View {
        Label(s, systemImage: "exclamationmark.triangle").font(Typo.secondary).foregroundStyle(theme.warn)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func stateLabel(_ s: String) -> String {
        switch s {
        case "idle": return L("open, idle")
        case "busy": return L("open, working: moved once its turn ends")
        case "asleep": return L("asleep")
        default: return L("stopped")
        }
    }

    private func outcomeLabel(_ s: String) -> String {
        switch s {
        case "relaunched": return L("resumed on the target profile")
        case "ready_in_tab": return L("stopped: Return in its tab resumes it on the target profile")
        case "asleep_moved": return L("will wake up on the target profile")
        case "moved": return L("copied")
        case "skipped": return L("left in place")
        default: return L("failed")
        }
    }

    private func load() async {
        guard let target, !running, !finished else { return }
        loading = true
        defer { loading = false }
        guard let r = await model.act("sessions.switch_plan", ["from": .string("\(from.profileID)"), "to": .string("\(target)"),
                                                                "since_hours": .double(hours)], onRefused: { error = $0 }) else { return }
        error = nil
        items = (r["items"]?.arrayValue ?? []).map { o in
            Item(id: o["id"]?.stringValue ?? "", title: o["title"]?.stringValue ?? "", state: o["state"]?.stringValue ?? "",
                 caution: o["caution"]?.stringValue)
        }
        chosen = Set(items.filter { $0.caution == nil }.map(\.id))
        missingHooks = r["missing_hooks"]?.stringArray ?? []
        missingMCP = r["missing_mcp"]?.stringArray ?? []
    }

    private func run() async {
        guard let target else { return }
        let ids = items.map(\.id).filter { chosen.contains($0) }
        guard await model.act("sessions.switch", ["from": .string("\(from.profileID)"), "to": .string("\(target)"),
                                                  "ids": .array(ids.map { .string($0) })], onRefused: { error = $0 }) != nil else { return }
        items = items.filter { chosen.contains($0.id) }
        running = true
        while running {
            try? await Task.sleep(for: .seconds(1))
            guard let st = await model.act("sessions.switch_status", [:]) else { continue }
            for o in st["items"]?.arrayValue ?? [] {
                guard let id = o["id"]?.stringValue, let k = items.firstIndex(where: { $0.id == id }) else { continue }
                items[k].outcome = o["outcome"]?.stringValue
                items[k].detail = o["detail"]?.stringValue
            }
            if st["running"]?.boolValue != true { running = false }
        }
        finished = true
        model.refreshQuotas()
    }
}
