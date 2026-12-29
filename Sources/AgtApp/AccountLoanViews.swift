import AgtCore
import SwiftUI

/// Lending flow: the owner runs Claude Code's official setup-token flow after reviewing exactly what the recipient can do.
struct AccountLoanSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    let team: String
    let devices: [TeamStatus.Device]
    let profiles: [ProfileRow]
    let done: () -> Void

    @State private var device = ""
    @State private var profileID: Int64?
    @State private var busy = false
    @State private var message: String?

    var recipients: [TeamStatus.Device] { devices.filter { !$0.isMe } }
    var sources: [ProfileRow] {
        let secrets = AccountLoanSecrets()
        return profiles.filter { $0.agent == "claude-code" && $0.enabled && !secrets.isLoanProfile(configDir: $0.configDir) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Anthropic's terms do not allow this", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(theme.warn)
                        Text("Its Consumer Terms (Free, Pro and Max plans) forbid sharing an account or making it available to anyone else. Anthropic can suspend or close the account you lend, and that risk is yours.")
                            .font(Typo.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Section("Recipient and account") {
                    Picker("Recipient's Mac", selection: $device) {
                        Text("Choose…").tag("")
                        ForEach(recipients, id: \.id) { d in
                            Text("\(d.person ?? d.email ?? d.account) · \(d.name ?? d.id)").tag(d.id)
                        }
                    }
                    Picker("Claude account to lend", selection: $profileID) {
                        Text("Choose…").tag(Int64?.none)
                        ForEach(sources, id: \.id) { p in
                            Text(p.displayLabel + (p.accountEmail.map { " · \($0)" } ?? "")).tag(Int64?.some(p.id))
                        }
                    }
                }
                Section("What the loan allows") {
                    Text("The recipient will use your Claude subscription from their Mac, with their own sessions and tools. No quota limit can be enforced: they can use everything left on this account. Revoke the token with Anthropic to end their access; removing a local profile does not revoke it.")
                        .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Text("Continue to open Claude Code's official setup-token flow. You approve the connection yourself in the browser. The token goes only to the selected Mac, encrypted end to end, and is stored in its Keychain.")
                        .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let message { Section { Text(message).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled) } }
            }
            .formStyle(.grouped)
            .navigationTitle("Lend account access")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(busy) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "Waiting for Claude Code…" : "Create setup token…") { lend() }
                        .disabled(busy || device.isEmpty || profileID == nil)
                }
            }
        }
        .frame(minWidth: 560, minHeight: 420)
    }

    func lend() {
        guard let profileID else { return }
        busy = true; message = nil
        Task {
            let r = await model.act("peer.account-loans.lend",
                                    ["team": .string(team), "device": .string(device), "profile": .int(profileID)],
                                    onRefused: { message = $0 })
            busy = false
            if r != nil { dismiss(); done() }
        }
    }
}

/// Loans shown in the team pane. Only metadata reaches this view; there is no token to reveal here.
struct AccountLoanList: View {
    @EnvironmentObject var model: AppModel
    let records: [AccountLoanRecord]
    let reload: () -> Void
    @State private var removing: AccountLoanRecord?
    @State private var message: String?

    var body: some View {
        if !records.isEmpty {
            Section("Account loans") {
                ForEach(records) { r in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(r.direction == .incoming
                                 ? L(format: "%@ lent you %@", r.lenderName, r.profileLabel)
                                 : L(format: "You lent %@ to %@", r.profileLabel, r.recipientName))
                            Spacer()
                            if r.direction == .incoming && r.status == .active {
                                Button("Remove…") { removing = r }.buttonStyle(.link)
                            }
                        }
                        Text(detail(r)).font(Typo.secondary).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                Text("Removing a borrowed profile deletes its local token and moves its folder to the Trash. It does not revoke the token with Anthropic. Cancelling an outgoing item only works if it has not been delivered yet.")
                    .font(Typo.secondary).foregroundStyle(.secondary)
                if let message { Text(message).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled) }
            }
            .confirmationDialog("Remove this borrowed profile and its local token?", isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
                Button("Remove profile and token", role: .destructive) {
                    guard let r = removing else { return }
                    removing = nil
                    Task {
                        _ = await model.act("peer.account-loans.remove", ["id": .string(r.id)], onRefused: { message = $0 })
                        reload()
                    }
                }
                Button("Cancel", role: .cancel) { removing = nil }
            } message: {
                Text("The profile folder moves to the Trash. This does not revoke the OAuth token with Anthropic.")
            }
        }
    }

    func detail(_ r: AccountLoanRecord) -> String {
        var parts = [r.status.rawValue]
        if let email = r.accountEmail { parts.append(email) }
        if let dir = r.configDir { parts.append(dir) }
        if r.direction == .outgoing { parts.append(L("only the recipient can remove their local token")) }
        return parts.joined(separator: " · ")
    }
}
