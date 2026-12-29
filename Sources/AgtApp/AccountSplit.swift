import AgtCore
import SwiftUI

/// "One folder per account" form: creates `~/.claude-<name>` for the other account, shares the configuration of
/// the original folder, and opens Claude Code's `/login` one last time (`profiles.add`). The active account stays
/// in its folder; no session is moved. Used by the banner, its sheet and the setup assistant.
struct AccountSplitForm: View {
    @EnvironmentObject var model: AppModel
    /// Detected account switch, if any; otherwise, adding a second account.
    let sw: AccountSwitch?
    /// Folder whose configuration is shared.
    let source: ProfileRow?
    @State private var name = ""
    @State private var share = true
    @State private var created: String?
    @State private var error: String?
    @State private var shellInstalled = ShellHook.installed(rc: ShellHook.rcFile(home: NSHomeDirectory()))
    @State private var shellConflict = ShellHook.conflict(rc: ShellHook.rcFile(home: NSHomeDirectory()))

    private var takenNames: Set<String> {
        Set(model.profiles.map { ($0.configDir as NSString).lastPathComponent.replacingOccurrences(of: ".claude-", with: "") })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let created {
                Label("\(created) created. Sign in with \(sw?.otherName ?? L("the other account")) in the terminal when Claude Code asks: it will be the last time. After that, both accounts stay signed in, each in its own folder.",
                      systemImage: "checkmark.circle")
                    .fixedSize(horizontal: false, vertical: true)
                if !shellInstalled && shellConflict == nil && model.profiles.filter({ $0.agent == "claude-code" && $0.enabled }).count > 1 {
                    HStack {
                        Text("Shell claude function: claude starts on the account with the most headroom, or on the one you pin.")
                            .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Install") {
                            do {
                                try ShellHook.install(rc: ShellHook.rcFile(home: NSHomeDirectory()), agco: AgcoLink.helper)
                                shellInstalled = true
                            } catch { self.error = L(format: "Failed: %@", "\(error)") }
                        }
                    }
                } else if shellInstalled {
                    Text("The shell claude function is installed: it picks the account at each launch.")
                        .font(Typo.secondary).foregroundStyle(.secondary)
                }
            } else {
                HStack {
                    Text("Second account folder")
                    Spacer()
                    Text("~/.claude-").foregroundStyle(.secondary)
                    TextField("", text: $name).frame(width: 140)
                }
                if let source {
                    Toggle("Share the configuration of \(AccountSwitch.shorten(source.configDir))", isOn: $share)
                    Text("Skills, agents, commands, CLAUDE.md and project memory by link; settings.json copied; MCP servers added. Nothing is overwritten.")
                        .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button("Create the folder and sign in") { create() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(ProfileSetup.sanitize(name) == nil)
                }
            }
            if let error { Text(error).font(Typo.secondary).foregroundStyle(.red) }
        }
        .onAppear {
            if name.isEmpty { name = AccountSwitch.suggestedName(email: sw?.otherEmail, taken: takenNames) }
        }
    }

    private func create() {
        var params: [String: JSONValue] = ["name": .string(name), "open": true]
        if share, let source { params["share_from"] = .int(source.id) }
        error = nil
        Task {
            if let r = await model.act("profiles.add", params, onRefused: { error = $0 }) {
                created = AccountSwitch.shorten(r["config_dir"]?.stringValue ?? "~/.claude-\(name)")
                if let b = r["terminal_bundle"]?.stringValue { AppModel.bringTerminalForward(b) }
            }
        }
    }
}

/// Sheet opened by "Séparer…" in the account switch banner.
struct AccountSplitSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    let sw: AccountSwitch

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Keep both accounts signed in").font(.title3.weight(.semibold))
            Text("You switch accounts in \(AccountSwitch.shorten(sw.configDir)): \(sw.otherName), then \(sw.currentName). Claude Code keeps one sign-in per folder. With one folder per account, both stay signed in and you no longer sign out.")
                .fixedSize(horizontal: false, vertical: true)
            Text("\(sw.currentName) stays in \(AccountSwitch.shorten(sw.configDir)), with all the sessions already there. The other account, \(sw.otherName), will get its own folder.")
                .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            AccountSplitForm(sw: sw, source: model.profiles.first { $0.id == sw.profileID })
            Divider()
            HStack {
                Button("Don't ask again for this folder") {
                    Task { await model.act("profiles.ignore_switch", ["profile": .int(sw.profileID)]); dismiss() }
                }
                Spacer()
                Button("Close") { dismiss() }
            }
        }
        .padding(24)
        .frame(width: 520)
        .background(theme.bg)
    }
}
