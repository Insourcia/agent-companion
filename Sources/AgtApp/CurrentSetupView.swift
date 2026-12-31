import AgtCore
import SwiftUI

extension AppModel {
    /// Read again when the settings change (`setup.set`, `agco use`, Settings › Profiles).
    func refreshSetup() {
        // Screenshots: `AGT_SNAPSHOT_SETUP=<profile id>,<model>,<effort>`.
        if SceneSnapshots.active, let v = ProcessInfo.processInfo.environment["AGT_SNAPSHOT_SETUP"] {
            let p = v.split(separator: ",").map(String.init)
            if p.count == 3 { currentSetup = CurrentSetup(account: Int64(p[0]), model: p[1], effort: p[2], resumes: true) }
            return
        }
        guard let db = openDB(), let r = try? db.read({ (try CurrentSetup.load($0), try CurrentSetup.ownSessions($0)) }) else { return }
        if r.0 != currentSetup { currentSetup = r.0 }
        if Set(r.1) != ownSetupSessions { ownSetupSessions = Set(r.1) }
    }

    func setSetup(_ change: [String: JSONValue], onRefused: ((String) -> Void)? = nil) {
        Task { await act("setup.set", change, onRefused: onRefused); refreshSetup() }
    }

    func setOwnSetup(_ s: SessionSummary, _ on: Bool) {
        Task { await act("setup.own", ["id": .string(s.id), "on": .bool(on)]); refreshSetup() }
    }

    func resumeAsItWas(_ s: SessionSummary) {
        Task { await act(s.state == .asleep ? "sessions.wake" : "sessions.open", ["id": .string(s.id), "ask": true, "as_is": true]) }
    }

    /// "claude-1 · Opus · low", without the parts left automatic.
    func setupText(account: String?, model: String?, effort: String?) -> String {
        [account, model.map(CurrentSetupView.modelName), effort].compactMap { $0 }.joined(separator: " · ")
    }
}

/// "Right now, I use": the account, the model and the effort of new sessions and of the resumed ones (`CurrentSetup`),
/// at the top of Quotas and in the menu bar window.
struct CurrentSetupView: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    /// Menu bar window: two lines, no explanation.
    var compact = false

    static func modelName(_ m: String) -> String { CurrentSetup.models.contains(m) ? m.capitalized : m }

    private var accounts: [ProfileRow] { model.enabledProfiles.filter { $0.agent == "claude-code" } }
    private var setup: CurrentSetup { model.currentSetup }
    private var accountTitle: String {
        setup.account.flatMap { id in accounts.first { $0.id == id }?.displayLabel } ?? L("Automatic account")
    }

    var body: some View {
        let size: CGFloat = compact ? 12 : 13
        VStack(alignment: .leading, spacing: compact ? 8 : 10) {
            if compact {
                Text("Right now, I use").font(.system(size: 11, weight: .semibold)).textCase(.uppercase).tracking(0.5).foregroundStyle(theme.muted)
                HStack(spacing: 6) { choices(size) }
                resumed.font(.system(size: 11))
            } else {
                HStack(spacing: 8) {
                    Text("Right now, I use").font(Typo.body.weight(.semibold))
                    choices(size)
                    Spacer(minLength: 12)
                    resumed.font(Typo.secondary)
                }
                Text(setup.resumes
                     ? "Sessions you resume switch to this too, copied to the account if needed. One used within the last hour keeps its account and its model, because its cache is still warm."
                     : "New sessions start with this. The ones you resume keep the account and the model they had.")
                    .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, compact ? 12 : 16).padding(.vertical, compact ? 10 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.raise.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.line))
        .onAppear { model.refreshSetup() }
    }

    private var resumed: some View {
        Toggle("Also for resumed sessions", isOn: Binding(get: { setup.resumes }, set: { model.setSetup(["resumes": .bool($0)]) }))
            .toggleStyle(.switch).controlSize(.mini).foregroundStyle(theme.muted).fixedSize()
    }

    @ViewBuilder private func choices(_ size: CGFloat) -> some View {
        chip("person.crop.circle", accountTitle, size, set: setup.account != nil, help: L("Account")) {
            item(L("Automatic: folder rule, otherwise the most headroom"), on: setup.account == nil) { model.setSetup(["account": .null]) }
            Divider()
            ForEach(accounts, id: \.id) { p in
                item(p.displayLabel, on: setup.account == p.id) { model.setSetup(["account": .int(p.id)]) }
            }
        }
        chip("cpu", setup.model.map(Self.modelName) ?? L("Model unchanged"), size, set: setup.model != nil, help: L("Model")) {
            item(L("Unchanged: the session's own, or the account's default"), on: setup.model == nil) { model.setSetup(["model": .null]) }
            Divider()
            ForEach(CurrentSetup.models, id: \.self) { m in
                item(L(format: "%@, latest version", Self.modelName(m)), on: setup.model == m) { model.setSetup(["model": .string(m)]) }
            }
        }
        chip("slider.horizontal.3", setup.effort ?? L("Default effort"), size, set: setup.effort != nil, help: L("Effort")) {
            item(L("The account's default"), on: setup.effort == nil) { model.setSetup(["effort": .null]) }
            Divider()
            ForEach(EffortLevel.order, id: \.self) { e in
                item(e, on: setup.effort == e) { model.setSetup(["effort": .string(e)]) }
            }
        }
    }

    @ViewBuilder private func item(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { if on { Label(title, systemImage: "checkmark") } else { Text(title) } }
    }

    private func chip(_ symbol: String, _ title: String, _ size: CGFloat, set: Bool, help: String,
                      @ViewBuilder _ content: () -> some View) -> some View {
        Menu(content: content) {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: size - 2)).foregroundStyle(set ? theme.accent : theme.muted)
                Text(title).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: size - 5, weight: .semibold)).foregroundStyle(theme.muted)
            }
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(set ? theme.text : theme.muted)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(set ? theme.accent.opacity(0.12) : theme.raise, in: Capsule())
            .contentShape(Capsule())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(help).accessibilityLabel("\(help): \(title)")
    }
}
