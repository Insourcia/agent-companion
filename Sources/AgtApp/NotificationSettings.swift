import AgtCore
import SwiftUI

/// Settings › Notifications: sorted notifications coming from Claude Code hooks (`agco hook`), by
/// category, and installing the hooks in each profile. The install first shows what will be written
/// to `settings.json`, and only writes after "Installer".
struct NotificationSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var enabled: [HookNotice.Category: Bool] = [:]
    @State private var stallEnabled = true
    @State private var stallMinutes = StallDetector.defaultMinutes
    @State private var profiles: [ProfileHooks] = []
    @State private var preview: HookPreview?
    @State private var message: SettingsMessage?

    struct ProfileHooks: Identifiable, Hashable {
        var id: String { configDir }
        var configDir: String
        var label: String
        var missing: [String]
    }

    struct HookPreview: Identifiable {
        var id: String { configDir }
        var configDir: String
        var label: String
        var lines: [String]
        var block: String
        var fingerprint: String?
    }

    static func title(_ c: HookNotice.Category) -> String {
        switch c {
        case .permission: L("Permission or question waiting")
        case .turn: L("Turn finished (no background task)")
        case .idle: L("Idle reminder")
        }
    }

    var body: some View {
        Form {
            Section {
                ForEach(HookNotice.Category.allCases, id: \.self) { c in
                    Toggle(Self.title(c), isOn: Binding(get: { enabled[c] ?? c.defaultOn }, set: { v in
                        enabled[c] = v
                        Task { await model.act("settings.set", ["key": .string(c.settingKey), "value": .bool(v)], onRefused: { message = .failure($0) }) }
                    }))
                }
            } header: {
                Text("Session notifications")
            } footer: {
                SettingsNote {
                    Text("No banner when the session's tab is already in front. Clicking the notification brings the tab forward. A turn that leaves background tasks running does not notify: the session will resume on its own.")
                }
            }
            Section {
                Toggle("Session that may be stuck", isOn: Binding(get: { stallEnabled }, set: { v in
                    stallEnabled = v
                    Task { await model.act("settings.set", ["key": .string(StallDetector.enabledKey), "value": .bool(v)], onRefused: { message = .failure($0) }) }
                }))
                Stepper(L(format: "After %lld min with no output", Int64(stallMinutes)), value: Binding(get: { stallMinutes }, set: { v in
                    stallMinutes = v
                    Task { await model.act("settings.set", ["key": .string(StallDetector.minutesKey), "value": .int(Int64(v))], onRefused: { message = .failure($0) }) }
                }), in: StallDetector.minutesRange)
                .disabled(!stallEnabled)
            } header: {
                Text("Stuck sessions")
            } footer: {
                SettingsNote {
                    Text("A session that says it is working, whose transcript has not moved for that long while its processes use almost no CPU: a hung connection, or a tool waiting for something that never comes. A long build or test run keeps the CPU busy and does not count. One notification per episode; the list shows “No output for…” until something comes out.")
                }
            }
            Section {
                if profiles.isEmpty { Text("No tracked profile.").foregroundStyle(.secondary) }
                ForEach(profiles) { p in
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.label)
                            Text(p.missing.isEmpty ? L("Hooks installed") : L(format: "Missing: %@", p.missing.joined(separator: ", ")))
                                .font(Typo.secondary).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !p.missing.isEmpty { Button("Install…") { loadPreview(p) } }
                    }
                }
            } header: {
                Text("Claude Code hooks")
            } footer: {
                SettingsNote {
                    Text("Hooks tell right away that a session is waiting or that a turn is finished, and hand room messages over at the next turn. They are added next to the profile's hooks without changing them; a settings.json.agt-bak copy is made before the first write. They apply to sessions opened after the installation.")
                }
            }
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Claude Code and iTerm2 also send their own notifications. To keep only one:")
                    Text("• Claude Code: /config › Notifications › Disabled (preferredNotifChannel setting).")
                    Text("• iTerm2: Settings › Profiles › Terminal › uncheck “Send escape sequence-generated alerts”.")
                }
                .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("Avoid duplicates")
            }
        }
        .formStyle(.grouped)
        .onAppear { refresh() }
        .sheet(item: $preview) { p in previewSheet(p) }
        .settingsToast($message)
    }

    func previewSheet(_ p: HookPreview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L(format: "Install the hooks in %@", p.label)).font(.headline)
            Text(verbatim: "\(p.configDir)/settings.json").font(Typo.secondary).foregroundStyle(.secondary).textSelection(.enabled)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(p.lines, id: \.self) { Text($0).font(Typo.secondary) }
            }
            ScrollView {
                Text(p.block).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
            .frame(minHeight: 180, maxHeight: 280)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            Text("Nothing else changes in the file: existing hooks stay as they are.")
                .font(Typo.secondary).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { preview = nil }.keyboardShortcut(.cancelAction)
                Button("Install") { apply(p) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    static func changeLine(_ c: JSONValue) -> String {
        let ev = c["event"]?.stringValue ?? "?"
        let m = c["matcher"]?.stringValue.map { " [\($0)]" } ?? ""
        switch c["status"]?.stringValue {
        case "ajoute": return L(format: "%@: added", ev + m)
        case "mis_a_jour": return L(format: "%@: updated (agco moved)", ev + m)
        default: return L(format: "%@: already there", ev + m)
        }
    }

    func loadPreview(_ p: ProfileHooks) {
        Task {
            do {
                let r = try await model.client.call("hooks.install.preview", ["config_dir": .string(p.configDir)])
                preview = HookPreview(configDir: p.configDir, label: p.label,
                                      lines: (r["changes"]?.arrayValue ?? []).map(Self.changeLine),
                                      block: r["block"]?.stringValue ?? "", fingerprint: r["fingerprint"]?.stringValue)
            } catch {
                message = .failure(L(format: "Preview failed: %@", "\(error)"))
            }
        }
    }

    func apply(_ p: HookPreview) {
        preview = nil
        Task {
            var params: [String: JSONValue] = ["config_dir": .string(p.configDir)]
            if let f = p.fingerprint { params["fingerprint"] = .string(f) }
            if await model.act("hooks.install.apply", params, onRefused: { message = .failure($0) }) != nil {
                message = .ok(L(format: "Hooks installed in %@: they apply to sessions opened from now on.", p.label))
            }
            refresh()
        }
    }

    func refresh() {
        Task {
            for c in HookNotice.Category.allCases {
                if let v = try? await model.client.call("settings.get", ["key": .string(c.settingKey)]), let b = v.boolValue { enabled[c] = b }
            }
            if let st = try? await model.client.call("stall.status") {
                stallEnabled = st["enabled"]?.boolValue ?? true
                stallMinutes = Int(st["minutes"]?.intValue ?? Int64(StallDetector.defaultMinutes))
            }
            if let r = try? await model.client.call("hooks.status") {
                profiles = (r.arrayValue ?? []).map {
                    ProfileHooks(configDir: $0["config_dir"]?.stringValue ?? "", label: $0["label"]?.stringValue ?? "",
                                 missing: ($0["missing"]?.arrayValue ?? []).compactMap(\.stringValue))
                }
            }
        }
    }
}
