import AgtCore
import SwiftUI

/// Restarting open sessions in place after a Claude Code update or a new model (`sessions.restart_plan`,
/// `sessions.restart`): the sessions are listed and checked, then restarted; the outcome shows on each row.
struct RestartSessionsSheet: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var model: AppModel

    struct Item: Identifiable {
        var id: String
        var title: String
        var state: String
        var version: String?
        var outdated: Bool
        var caution: String?
        var outcome: String?
        var detail: String?
    }

    @AppStorage("restart.model") private var savedModel = "opus"
    @State private var forceModel = false
    @State private var installed = ""
    @State private var items: [Item] = []
    @State private var chosen: Set<String> = []
    @State private var loading = false
    @State private var running = false
    @State private var finished = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Restart open sessions").font(.title3.weight(.semibold))
            if !installed.isEmpty, installed != "?" {
                Text(L(format: "Installed Claude Code: %@", installed)).font(Typo.secondary).foregroundStyle(.secondary)
            }
            if loading {
                ProgressView().frame(maxWidth: .infinity)
            } else if items.isEmpty {
                Text("No open session.").foregroundStyle(.secondary)
            } else {
                List(items) { i in row(i) }
                    .frame(minHeight: 180, maxHeight: 360)
            }
            HStack(spacing: 8) {
                Toggle("Force the model", isOn: $forceModel)
                TextField("opus", text: $savedModel).frame(width: 140).disabled(!forceModel)
            }
            .disabled(running || finished)
            Text("Each session finishes its turn, stops, then resumes in its tab (iTerm) with the installed Claude Code. Text typed in its prompt and not sent is lost. Its first message after the restart reads the whole context again without cache. With Force the model, the session resumes with --model and that alias or name.")
                .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).font(Typo.secondary).foregroundStyle(theme.warn) }
            HStack {
                Spacer()
                if finished {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).themedButton(primary: true)
                } else {
                    // Never locked in: a session can take minutes to finish its turn, and the daemon carries on alone.
                    Button(running ? L("Close") : L("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                        .help(running ? L("The restart continues in the background") : "")
                    Button(running ? L("Restarting…") : L(format: "Restart %lld sessions", chosen.count)) { Task { await run() } }
                        .keyboardShortcut(.defaultAction).themedButton(primary: true)
                        .disabled(running || chosen.isEmpty || (forceModel && savedModel.trimmingCharacters(in: .whitespaces).isEmpty))
                }
            }
        }
        .padding(20)
        .frame(width: 600)
        .onAppear { Task { await load() } }
    }

    private func row(_ i: Item) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if finished || running {
                statusIcon(i.outcome)
            } else {
                Toggle("", isOn: Binding(get: { chosen.contains(i.id) }, set: { on in
                    if on { chosen.insert(i.id) } else { chosen.remove(i.id) }
                })).labelsHidden()
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(i.title).lineLimit(1)
                HStack(spacing: 6) {
                    Text(i.outcome.map(outcomeLabel) ?? stateLabel(i.state)).font(Typo.secondary).foregroundStyle(.secondary)
                    if let v = i.version {
                        Text(verbatim: v).font(Typo.secondary.monospacedDigit())
                            .foregroundStyle(i.outdated ? theme.warn : .secondary)
                            .help(i.outdated ? L("Runs an older Claude Code than the one installed") : L("Claude Code version of this session"))
                    }
                }
                if let d = i.detail ?? (i.outcome == nil ? i.caution : nil) {
                    Text(d).font(Typo.secondary).foregroundStyle(theme.warn).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder private func statusIcon(_ outcome: String?) -> some View {
        switch outcome {
        case nil:
            if running { ProgressView().controlSize(.small).frame(width: 16, height: 16) }
            else { Image(systemName: "clock").foregroundStyle(.secondary) }
        case "failed": Image(systemName: "xmark.circle.fill").foregroundStyle(theme.warn)
        case "skipped": Image(systemName: "minus.circle").foregroundStyle(.secondary)
        default: Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.ok)
        }
    }

    private func stateLabel(_ s: String) -> String {
        s == "busy" ? L("working: restarted once its turn ends") : L("idle")
    }

    private func outcomeLabel(_ s: String) -> String {
        switch s {
        case "relaunched": return L("restarted in its tab")
        case "ready_in_tab": return L("stopped: Return in its tab resumes it")
        case "skipped": return L("left running")
        default: return L("failed")
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        guard let r = await model.act("sessions.restart_plan", [:], onRefused: { error = $0 }) else { return }
        error = nil
        installed = r["installed"]?.stringValue ?? ""
        items = (r["items"]?.arrayValue ?? []).map { o in
            Item(id: o["id"]?.stringValue ?? "", title: o["title"]?.stringValue ?? "", state: o["state"]?.stringValue ?? "",
                 version: o["version"]?.stringValue, outdated: o["outdated"]?.boolValue ?? false, caution: o["caution"]?.stringValue)
        }
        // The outdated sessions are checked; if none is, every session without a background command.
        let outdated = items.filter { $0.outdated && $0.caution == nil }
        chosen = Set((outdated.isEmpty ? items.filter { $0.caution == nil } : outdated).map(\.id))
    }

    private func run() async {
        let ids = items.map(\.id).filter { chosen.contains($0) }
        var p: [String: JSONValue] = ["ids": .array(ids.map { .string($0) })]
        let m = savedModel.trimmingCharacters(in: .whitespaces)
        if forceModel, !m.isEmpty { p["model"] = .string(m) }
        guard await model.act("sessions.restart", p, onRefused: { error = $0 }) != nil else { return }
        items = items.filter { chosen.contains($0.id) }
        running = true
        while running {
            try? await Task.sleep(for: .seconds(1))
            guard let st = await model.act("sessions.restart_status", [:]) else { continue }
            for o in st["items"]?.arrayValue ?? [] {
                guard let id = o["id"]?.stringValue, let k = items.firstIndex(where: { $0.id == id }) else { continue }
                items[k].outcome = o["outcome"]?.stringValue
                items[k].detail = o["detail"]?.stringValue
            }
            if st["running"]?.boolValue != true { running = false }
        }
        finished = true
        model.refreshOutdatedSessions(force: true)
    }
}
