import AgtCore
import SwiftUI

/// Changing the effort of the open sessions of a profile (`sessions.effort_plan`, `sessions.effort`), the second half of
/// `ProfileSwitchSheet`: the highest effort first, those above the chosen level checked.
struct EffortChangeView: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var model: AppModel
    let from: QuotaCardData
    /// The window cannot switch to the other half while this one works.
    @Binding var locked: Bool

    struct Item: Identifiable {
        var id: String
        var title: String
        var state: String
        var effort: String?
        var previous: String?
        var caution: String?
        var outcome: String?
        var detail: String?
    }

    @State private var level = "low"
    @State private var items: [Item] = []
    @State private var chosen: Set<String> = []
    @State private var loading = true
    @State private var running = false
    @State private var finished = false
    @State private var restoring = false
    @State private var error: String?
    @AppStorage("effort.applyNow") private var applyNow = true

    private var lowered: [Item] { items.filter { $0.previous != nil && $0.previous != $0.effort } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !lowered.isEmpty, !running, !finished {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.uturn.backward").foregroundStyle(theme.accent).accessibilityHidden(true)
                    Text(lowered.count == 1 ? L("1 session was lowered from here.") : L(format: "%lld sessions were lowered from here.", lowered.count))
                        .font(Typo.body).foregroundStyle(theme.text)
                    Spacer(minLength: 8)
                    Button(lowered.count == 1 ? L("Put its effort back") : L("Put their effort back")) { Task { await run(lowered.map(\.id), restore: true) } }.themedButton()
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(theme.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            Picker("Set the effort to", selection: $level) {
                ForEach(EffortLevel.order, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(running || finished)

            if loading {
                ProgressView().frame(maxWidth: .infinity)
            } else if items.isEmpty {
                Text("No open session on this profile.").foregroundStyle(.secondary)
            } else {
                List(items) { row($0) }.frame(minHeight: 180, maxHeight: 320)
            }

            if !finished, !restoring, items.contains(where: { $0.state == "busy" }) {
                VStack(alignment: .leading, spacing: 2) {
                    Toggle("Also for the turns in progress", isOn: $applyNow).disabled(running)
                    Text("Sends “\("Continue.")” to the sessions at work: their turn takes the new effort at its next step. Otherwise it ends on the old one.")
                        .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("Nothing restarts, and only these sessions change: the default effort of the profile stays the same. A session closed then resumed goes back to that default. iTerm only.")
                .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).font(Typo.secondary).foregroundStyle(theme.warn) }

            HStack {
                Spacer()
                if finished {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).themedButton(primary: true)
                } else {
                    Button(running ? L("Close") : L("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                        .help(running ? L("The change continues in the background") : "")
                    Button(running ? L("Changing…") : chosen.count == 1 ? L("Change 1 session") : L(format: "Change %lld sessions", chosen.count)) {
                        Task { await run(items.map(\.id).filter { chosen.contains($0) }, restore: false) }
                    }
                    .keyboardShortcut(.defaultAction).themedButton(primary: true)
                    .disabled(running || chosen.isEmpty)
                }
            }
        }
        .task { await load() }
        .onChange(of: level) { _, _ in check() }
        .onChange(of: running) { _, r in locked = r || finished }
    }

    private func row(_ i: Item) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if finished || running {
                SwitchOutcomeIcon(outcome: i.outcome, running: running)
            } else {
                Toggle("", isOn: Binding(get: { chosen.contains(i.id) }, set: { on in
                    if on { chosen.insert(i.id) } else { chosen.remove(i.id) }
                })).labelsHidden().accessibilityLabel(i.title)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(i.title).lineLimit(1)
                Text(i.outcome.map(outcomeLabel) ?? (i.state == "busy" ? L("open, working") : L("open, idle")))
                    .font(Typo.secondary).foregroundStyle(.secondary)
                if let d = i.detail ?? (i.outcome == nil ? i.caution : nil) {
                    Text(d).font(Typo.secondary).foregroundStyle(theme.warn).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                EffortBadge(level: i.effort)
                if chosen.contains(i.id), !finished, !running, i.effort != level {
                    Image(systemName: "arrow.right").font(.caption).foregroundStyle(theme.muted).accessibilityHidden(true)
                    EffortBadge(level: level)
                }
            }
        }
    }

    private func outcomeLabel(_ s: String) -> String {
        switch s {
        case "changed": return L("effort changed")
        case "changed_now": return L("effort changed, turn in progress included")
        case "changed_after_turn": return L("effort changed, from the next message")
        case "already": return L("already on this effort")
        case "skipped": return L("left in place")
        default: return L("failed")
        }
    }

    /// Lowering is the point: only the sessions above the level are checked, never one with a caution.
    private func check() {
        chosen = Set(items.filter { $0.caution == nil && EffortLevel.rank($0.effort) > EffortLevel.rank(level) }.map(\.id))
    }

    private static func item(_ o: JSONValue) -> Item {
        Item(id: o["id"]?.stringValue ?? "", title: o["title"]?.stringValue ?? "", state: o["state"]?.stringValue ?? "",
             effort: o["effort"]?.stringValue, previous: o["previous"]?.stringValue, caution: o["caution"]?.stringValue,
             outcome: o["outcome"]?.stringValue, detail: o["detail"]?.stringValue)
    }

    private func load() async {
        defer { loading = false }
        // Screenshots: `AGT_SNAPSHOT_EFFORT` holds a `sessions.effort_plan` answer.
        if SceneSnapshots.active, let raw = ProcessInfo.processInfo.environment["AGT_SNAPSHOT_EFFORT"],
           let v = try? JSONDecoder().decode(JSONValue.self, from: Data(raw.utf8)) {
            items = (v["items"]?.arrayValue ?? []).map(Self.item)
            return check()
        }
        guard let r = await model.act("sessions.effort_plan", ["profile": .string("\(from.profileID)")], onRefused: { error = $0 }) else { return }
        items = (r["items"]?.arrayValue ?? []).map(Self.item)
        check()
    }

    private func run(_ ids: [String], restore: Bool) async {
        var p: [String: JSONValue] = ["ids": .array(ids.map { .string($0) }), "now": .bool(applyNow && !restore)]
        if restore { p["restore"] = true } else { p["level"] = .string(level) }
        // The window closest to its limit is the one being spared: its reset is when to offer the old effort back.
        if !restore, let at = from.windows.filter({ $0.resetsAt != nil }).max(by: { $0.utilization < $1.utilization })?.resetsAt {
            p["resets_at"] = .int(at)
        }
        guard await model.act("sessions.effort", p, onRefused: { error = $0 }) != nil else { return }
        error = nil
        restoring = restore
        items = items.filter { ids.contains($0.id) }
        running = true
        while running {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let st = await model.act("sessions.effort_status", [:]) else { continue }
            for o in (st["items"]?.arrayValue ?? []).map(Self.item) {
                guard let k = items.firstIndex(where: { $0.id == o.id }) else { continue }
                items[k].outcome = o.outcome; items[k].detail = o.detail
                if o.effort != nil { items[k].effort = o.effort }
            }
            if st["running"]?.boolValue != true { finished = true; running = false }
        }
    }
}

/// Effort of a session, the high ones standing out.
struct EffortBadge: View {
    @Environment(\.theme) private var theme
    let level: String?

    private var color: Color {
        switch level { case "max": return theme.bad; case "xhigh": return theme.warn; default: return theme.muted }
    }

    var body: some View {
        Text(level ?? "—").font(Typo.secondary.weight(.medium)).foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
            .fixedSize()
            .accessibilityLabel(level.map { L(format: "effort %@", $0) } ?? L("effort unknown"))
    }
}

/// While running, a session not done yet spins; a settled one shows how it ended.
struct SwitchOutcomeIcon: View {
    @Environment(\.theme) private var theme
    let outcome: String?
    let running: Bool

    var body: some View {
        switch outcome {
        case nil:
            if running { ProgressView().controlSize(.small).frame(width: 16, height: 16) }
            else { Image(systemName: "clock").foregroundStyle(.secondary) }
        case "failed": Image(systemName: "xmark.circle.fill").foregroundStyle(theme.warn)
        case "skipped": Image(systemName: "minus.circle").foregroundStyle(.secondary)
        default: Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.ok)
        }
    }
}
