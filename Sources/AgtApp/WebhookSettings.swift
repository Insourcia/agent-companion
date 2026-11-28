import AgtCore
import AppKit
import SwiftUI

// MARK: Settings › Integrations › Webhook

/// Webhook settings, read from and written to the daemon (`integrations.webhook.*`).
@MainActor
final class WebhookSettingsModel: ObservableObject {
    @Published var config: JSONValue = .null
    @Published var url = ""
    @Published var thresholds = ""
    @Published var result: String?
    @Published var testing = false
    @Published var copied = false

    func load(_ model: AppModel) {
        Task {
            guard model.daemonConnected, let r = try? await model.client.call("integrations.webhook.get") else { return }
            apply(r, resetFields: url.isEmpty && thresholds.isEmpty)
        }
    }

    func apply(_ r: JSONValue, resetFields: Bool = true) {
        config = r
        if resetFields {
            url = r["url"]?.stringValue ?? ""
            thresholds = (r["quota_thresholds"]?.arrayValue ?? []).compactMap(\.intValue).map(String.init).joined(separator: ", ")
        }
    }

    func set(_ model: AppModel, _ params: [String: JSONValue]) {
        Task {
            if let r = await model.act("integrations.webhook.set", params, onRefused: { self.result = L(format: "Refused: %@", $0) }) {
                result = nil
                apply(r)
            }
        }
    }

    func test(_ model: AppModel) {
        testing = true
        result = L("Sending…")
        Task {
            let r = await model.act("integrations.webhook.test", [:], onRefused: { self.result = L(format: "Refused: %@", $0) })
            testing = false
            guard let r else { return }
            let detail = r["detail"]?.stringValue ?? ""
            result = r["ok"]?.boolValue == true ? L(format: "Test event received (%@).", detail) : L(format: "Failed: %@", detail)
            load(model)
        }
    }

    func copySecret(_ model: AppModel) {
        Task {
            guard let r = await model.act("integrations.webhook.secret", [:], onRefused: { self.result = L(format: "Refused: %@", $0) }),
                  let s = r["secret"]?.stringValue else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(s, forType: .string)
            copied = true
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            copied = false
        }
    }
}

/// Section « Webhook » of Settings › Integrations: toggle, URL, events, privacy, secret, test, last delivery.
struct WebhookSettingsSection: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var m = WebhookSettingsModel()

    static func label(_ type: String) -> String {
        switch type {
        case "session.started": L("Session started")
        case "session.state_changed": L("Session state changed")
        case "session.waiting_input": L("Session waiting for an answer")
        case "session.ended": L("Session ended or put to sleep")
        case "quota.threshold_crossed": L("Quota threshold crossed")
        case "quota.reset": L("Quota reset")
        case "bus.message_received": L("Message received on the bus (without its text)")
        case "task.failed": L("LLM task failed")
        default: type
        }
    }

    var body: some View {
        let c = m.config
        let enabled = c["enabled"]?.boolValue ?? false
        let types = Set(c["types"]?.stringArray ?? [])
        Section {
            Text("Sends the app's events (session waiting, quota, failed task) as signed JSON to a URL: Home Assistant, n8n, Node-RED, Zapier… Never any prompt text, message or transcript.")
                .font(Typo.secondary).foregroundStyle(.secondary)
            Toggle("Enable", isOn: Binding(get: { enabled }, set: { on in
                var p: [String: JSONValue] = ["enabled": .bool(on)]
                if on { p["url"] = .string(m.url) }
                m.set(model, p)
            }))
            HStack {
                TextField("URL", text: $m.url, prompt: Text(verbatim: "https://example.com/hook"))
                    .onSubmit { m.set(model, ["url": .string(m.url)]) }
                Button("Save") { m.set(model, ["url": .string(m.url)]) }
                    .disabled(m.url == (c["url"]?.stringValue ?? ""))
            }
            Text("http:// only to this Mac or the local network (http://homeassistant.local:8123/api/webhook/…), https:// anywhere else.")
                .font(Typo.secondary).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text("Events sent").font(Typo.body.weight(.semibold))
                let available = c["available_types"]?.stringArray ?? []
                ForEach(available, id: \.self) { t in
                    Toggle(isOn: Binding(get: { Self.matches(t, types) }, set: { on in
                        // Patterns (`*`, `session.*`) set from the command line become the types they cover.
                        var next = Set(available.filter { Self.matches($0, types) })
                        if on { next.insert(t) } else { next.remove(t) }
                        m.set(model, ["types": .array(next.sorted().map(JSONValue.string))])
                    })) {
                        HStack(spacing: 6) {
                            Text(Self.label(t))
                            Text(verbatim: t).font(Typo.mono).foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
            HStack {
                TextField("Quota thresholds in percent", text: $m.thresholds, prompt: Text(verbatim: "50, 75, 90, 100"))
                    .onSubmit { saveThresholds() }
                Button("Save") { saveThresholds() }
            }
            Picker("Content", selection: Binding(get: { c["privacy"]?.stringValue ?? "metadata" }, set: { m.set(model, ["privacy": .string($0)]) })) {
                Text("Metadata: ids, project, states, numbers").tag("metadata")
                Text("Metadata and session titles").tag("titles")
            }
            HStack {
                Button(m.copied ? L("Secret copied") : L("Copy signing secret")) { m.copySecret(model) }
                    .disabled(c["has_secret"]?.boolValue != true)
                Button("Send test event") { m.test(model) }
                    .disabled(m.testing || (c["url"]?.stringValue ?? "").isEmpty)
            }
            if let r = m.result { Text(r).font(Typo.secondary).foregroundStyle(.secondary).textSelection(.enabled) }
            Text(Self.statusLine(c["status"] ?? .null)).font(Typo.secondary).foregroundStyle(.secondary).textSelection(.enabled)
        } header: {
            Text("Webhook")
        }
        .onAppear { m.load(model) }
    }

    /// Same rule as the daemon's filter: empty or `*` is every type, `prefix.*` a family, otherwise exact.
    static func matches(_ type: String, _ patterns: Set<String>) -> Bool {
        patterns.isEmpty || patterns.contains { p in
            p == "*" || p == type || (p.hasSuffix(".*") && type.hasPrefix(String(p.dropLast(1))))
        }
    }

    func saveThresholds() {
        let values = m.thresholds.split(whereSeparator: { $0 == "," || $0 == " " }).compactMap { Double($0) }
        m.set(model, ["quota_thresholds": .array(values.map { .double($0) })])
    }

    static func statusLine(_ s: JSONValue) -> String {
        guard let at = s["last_attempt_at"]?.stringValue else { return L("Nothing sent since the daemon started.") }
        let when = ISO8601DateFormatter.withFractions.date(from: at).map { Format.date(Int64($0.timeIntervalSince1970 * 1000)) } ?? at
        let counts = L(format: "%lld delivered, %lld failed", s["delivered"]?.intValue ?? 0, s["failed"]?.intValue ?? 0)
        if let e = s["last_error"]?.stringValue { return L(format: "Last delivery %@: failed (%@). %@.", when, e, counts) }
        return L(format: "Last delivery %@: received (HTTP %lld). %@.", when, s["last_http_status"]?.intValue ?? 0, counts)
    }
}

extension ISO8601DateFormatter {
    static let withFractions: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}
