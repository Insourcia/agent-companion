import AgtCore
import SwiftUI

// MARK: Settings › Integrations › ntfy

/// ntfy settings, read from and written to the daemon (`integrations.ntfy.*`).
@MainActor
final class NtfySettingsModel: ObservableObject {
    @Published var config: JSONValue = .null
    @Published var url = ""
    @Published var token = ""
    @Published var result: String?
    @Published var testing = false

    func load(_ model: AppModel) {
        Task {
            guard model.daemonConnected, let r = try? await model.client.call("integrations.ntfy.get") else { return }
            apply(r, resetURL: url.isEmpty)
        }
    }

    func apply(_ r: JSONValue, resetURL: Bool = true) {
        config = r
        if resetURL { url = r["url"]?.stringValue ?? "" }
    }

    func set(_ model: AppModel, _ params: [String: JSONValue]) {
        Task {
            if let r = await model.act("integrations.ntfy.set", params, onRefused: { self.result = L(format: "Refused: %@", $0) }) {
                result = nil
                apply(r)
            }
        }
    }

    func test(_ model: AppModel) {
        testing = true
        result = L("Sending…")
        Task {
            let r = await model.act("integrations.ntfy.test", [:], onRefused: { self.result = L(format: "Refused: %@", $0) })
            testing = false
            guard let r else { return }
            let detail = r["detail"]?.stringValue ?? ""
            result = r["ok"]?.boolValue == true ? L("Sent: check the ntfy app on your phone.") : L(format: "Failed: %@", detail)
            load(model)
        }
    }
}

/// Section « ntfy » of Settings › Integrations: topic URL, categories, detail level, token, test, last delivery.
struct NtfySettingsSection: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var m = NtfySettingsModel()

    static func label(_ category: String) -> String {
        switch category {
        case "quota": L("Quota alerts and accounts available again")
        case "attention": L("A session waits for you or finished its turn")
        case "resume": L("A session woken up or resumed after a limit")
        case "messages": L("Bus messages, auto-replies and rooms")
        case "team": L("Team space and kit")
        default: category
        }
    }

    var body: some View {
        let c = m.config
        let enabled = c["enabled"]?.boolValue ?? false
        let chosen = Set(c["categories"]?.stringArray ?? [])
        Section {
            Text("Sends the notifications shown on this Mac to an ntfy topic, so they reach your phone: install the ntfy app and subscribe to the same topic.")
                .font(Typo.secondary).foregroundStyle(.secondary)
            Toggle("Enable", isOn: Binding(get: { enabled }, set: { on in
                var p: [String: JSONValue] = ["enabled": .bool(on)]
                if on { p["url"] = .string(m.url) }
                m.set(model, p)
            }))
            HStack {
                TextField("Topic URL", text: $m.url, prompt: Text(verbatim: "https://ntfy.sh/…"))
                    .onSubmit { m.set(model, ["url": .string(m.url)]) }
                Button("Save") { m.set(model, ["url": .string(m.url)]) }
                    .disabled(m.url == (c["url"]?.stringValue ?? ""))
                Button("New topic") {
                    if let t = c["suggested_topic"]?.stringValue { m.url = "https://ntfy.sh/" + t }
                }
            }
            Text("On ntfy.sh, anyone who knows a topic's name can read its notifications: keep the long random name “New topic” makes, or use your own server.")
                .font(Typo.secondary).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text("Notifications sent").font(Typo.body.weight(.semibold))
                ForEach(c["available_categories"]?.stringArray ?? [], id: \.self) { cat in
                    Toggle(Self.label(cat), isOn: Binding(get: { chosen.contains(cat) }, set: { on in
                        var next = chosen
                        if on { next.insert(cat) } else { next.remove(cat) }
                        m.set(model, ["categories": .array(next.sorted().map(JSONValue.string))])
                    }))
                    .toggleStyle(.checkbox)
                }
            }
            Picker("Content", selection: Binding(get: { c["detail"]?.stringValue ?? "full" }, set: { m.set(model, ["detail": .string($0)]) })) {
                Text("Title and text, as on the Mac").tag("full")
                Text("One generic line per category").tag("category")
            }
            HStack {
                SecureField("Access token", text: $m.token,
                            prompt: Text(c["has_token"]?.boolValue == true ? L("stored in the keychain") : L("only for a protected server")))
                Button("Store") {
                    let t = m.token
                    m.token = ""
                    m.set(model, ["token": .string(t)])
                }.disabled(m.token.isEmpty)
                if c["has_token"]?.boolValue == true {
                    Button("Remove") { m.set(model, ["token": ""]) }
                }
            }
            Button("Send test notification") { m.test(model) }
                .disabled(m.testing || (c["url"]?.stringValue ?? "").isEmpty)
            if let r = m.result { Text(r).font(Typo.secondary).foregroundStyle(.secondary).textSelection(.enabled) }
            Text(WebhookSettingsSection.statusLine(c["status"] ?? .null)).font(Typo.secondary).foregroundStyle(.secondary).textSelection(.enabled)
        } header: {
            Text(verbatim: "ntfy")
        }
        .onAppear { m.load(model) }
    }
}
