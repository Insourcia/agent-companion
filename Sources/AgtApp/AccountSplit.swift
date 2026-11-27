import AgtCore
import SwiftUI

/// Formulaire « un dossier par compte » : crée `~/.claude-<nom>` pour l'autre compte, partage la configuration
/// du dossier d'origine, et ouvre le `/login` de Claude Code une dernière fois (`profiles.add`). Le compte actif
/// reste dans son dossier ; aucune session n'est déplacée. Sert au bandeau, à sa feuille et à l'assistant.
struct AccountSplitForm: View {
    @EnvironmentObject var model: AppModel
    /// Changement de compte détecté, s'il y en a un ; sinon ajout d'un second compte.
    let sw: AccountSwitch?
    /// Dossier dont la configuration est partagée.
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
                Label("\(created) créé. Connecte-toi avec \(sw?.otherName ?? "l'autre compte") dans le terminal quand Claude Code le propose : ce sera la dernière fois. Ensuite, les deux comptes restent connectés, chacun dans son dossier.",
                      systemImage: "checkmark.circle")
                    .fixedSize(horizontal: false, vertical: true)
                if !shellInstalled && shellConflict == nil && model.profiles.filter({ $0.agent == "claude-code" && $0.enabled }).count > 1 {
                    HStack {
                        Text("Fonction claude du shell : claude part sur le compte qui garde le plus de marge, ou sur celui que tu épingles.")
                            .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Installer") {
                            do {
                                try ShellHook.install(rc: ShellHook.rcFile(home: NSHomeDirectory()), agco: AgcoLink.helper)
                                shellInstalled = true
                            } catch { self.error = "Échec : \(error)" }
                        }
                    }
                } else if shellInstalled {
                    Text("La fonction claude du shell est installée : elle choisit le compte à chaque lancement.")
                        .font(Typo.secondary).foregroundStyle(.secondary)
                }
            } else {
                HStack {
                    Text("Dossier du second compte")
                    Spacer()
                    Text("~/.claude-").foregroundStyle(.secondary)
                    TextField("", text: $name).frame(width: 140)
                }
                if let source {
                    Toggle("Partager la configuration de \(AccountSwitch.shorten(source.configDir))", isOn: $share)
                    Text("Skills, agents, commandes, CLAUDE.md et mémoire des projets par lien ; settings.json copié ; serveurs MCP ajoutés. Rien n'est écrasé.")
                        .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button("Créer le dossier et se connecter") { create() }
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

/// Feuille ouverte par « Séparer… » du bandeau de changement de compte.
struct AccountSplitSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    let sw: AccountSwitch

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Garder les deux comptes connectés").font(.title3.weight(.semibold))
            Text("Tu changes de compte dans \(AccountSwitch.shorten(sw.configDir)) : \(sw.otherName), puis \(sw.currentName). Claude Code garde une connexion par dossier. Avec un dossier par compte, les deux restent connectés et tu ne te déconnectes plus.")
                .fixedSize(horizontal: false, vertical: true)
            Text("\(sw.currentName) reste dans \(AccountSwitch.shorten(sw.configDir)), avec toutes les sessions déjà là. L'autre compte, \(sw.otherName), aura son propre dossier.")
                .font(Typo.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            AccountSplitForm(sw: sw, source: model.profiles.first { $0.id == sw.profileID })
            Divider()
            HStack {
                Button("Ne plus demander pour ce dossier") {
                    Task { await model.act("profiles.ignore_switch", ["profile": .int(sw.profileID)]); dismiss() }
                }
                Spacer()
                Button("Fermer") { dismiss() }
            }
        }
        .padding(24)
        .frame(width: 520)
        .background(theme.bg)
    }
}
