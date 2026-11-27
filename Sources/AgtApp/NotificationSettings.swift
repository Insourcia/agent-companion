import AgtCore
import SwiftUI

/// Réglages › Notifications : les notifications triées venues des hooks de Claude Code (`agco hook`), par
/// catégorie, et l'installation des hooks dans chaque profil. L'installation montre d'abord ce qui sera écrit
/// dans `settings.json`, et n'écrit qu'après « Installer ».
struct NotificationSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var enabled: [HookNotice.Category: Bool] = [:]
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
        case .permission: L("Permission ou question en attente")
        case .turn: L("Tour fini (sans tâche de fond)")
        case .idle: L("Rappel d'inactivité")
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
                Text("Notifications des sessions")
            } footer: {
                SettingsNote {
                    Text("Aucune bannière quand l'onglet de la session est déjà au premier plan. Un clic sur la notification amène l'onglet. Un tour qui laisse des tâches de fond ne notifie pas : la session repartira d'elle-même.")
                }
            }
            Section {
                if profiles.isEmpty { Text("Aucun profil suivi.").foregroundStyle(.secondary) }
                ForEach(profiles) { p in
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.label)
                            Text(p.missing.isEmpty ? L("Hooks installés") : L(format: "Manquent : %@", p.missing.joined(separator: ", ")))
                                .font(Typo.secondary).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !p.missing.isEmpty { Button("Installer…") { loadPreview(p) } }
                    }
                }
            } header: {
                Text("Hooks de Claude Code")
            } footer: {
                SettingsNote {
                    Text("Les hooks disent tout de suite qu'une session attend ou qu'un tour est fini, et remettent les messages de salle au tour suivant. Ils s'ajoutent à ceux du profil sans les modifier ; une copie settings.json.agt-bak est faite avant la première écriture. Ils servent aux sessions ouvertes après l'installation.")
                }
            }
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Claude Code et iTerm2 envoient aussi leurs propres notifications. Pour n'en garder qu'une :")
                    Text("• Claude Code : /config › Notifications › Disabled (réglage preferredNotifChannel).")
                    Text("• iTerm2 : Réglages › Profiles › Terminal › décocher « Send escape sequence-generated alerts ».")
                }
                .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("Éviter les doublons")
            }
        }
        .formStyle(.grouped)
        .onAppear { refresh() }
        .sheet(item: $preview) { p in previewSheet(p) }
        .settingsToast($message)
    }

    func previewSheet(_ p: HookPreview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L(format: "Installer les hooks dans %@", p.label)).font(.headline)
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
            Text("Rien d'autre ne change dans le fichier : les hooks existants restent tels quels.")
                .font(Typo.secondary).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Annuler") { preview = nil }.keyboardShortcut(.cancelAction)
                Button("Installer") { apply(p) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    static func changeLine(_ c: JSONValue) -> String {
        let ev = c["event"]?.stringValue ?? "?"
        let m = c["matcher"]?.stringValue.map { " [\($0)]" } ?? ""
        switch c["status"]?.stringValue {
        case "ajoute": return L(format: "%@ : ajouté", ev + m)
        case "mis_a_jour": return L(format: "%@ : mis à jour (autre chemin d'agco)", ev + m)
        default: return L(format: "%@ : déjà là", ev + m)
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
                message = .failure(L(format: "Aperçu impossible : %@", "\(error)"))
            }
        }
    }

    func apply(_ p: HookPreview) {
        preview = nil
        Task {
            var params: [String: JSONValue] = ["config_dir": .string(p.configDir)]
            if let f = p.fingerprint { params["fingerprint"] = .string(f) }
            if await model.act("hooks.install.apply", params, onRefused: { message = .failure($0) }) != nil {
                message = .ok(L(format: "Hooks installés dans %@ : ils servent aux sessions ouvertes à partir de maintenant.", p.label))
            }
            refresh()
        }
    }

    func refresh() {
        Task {
            for c in HookNotice.Category.allCases {
                if let v = try? await model.client.call("settings.get", ["key": .string(c.settingKey)]), let b = v.boolValue { enabled[c] = b }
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
