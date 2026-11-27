import AgtCore
import AppKit
import SwiftUI

/// État du pont MCP rendu par `mcp.bridge.status`.
struct MCPBridgeStatus: Decodable {
    var enabled: Bool
    var running: Bool
    var port: Int?
    var config_file: String?
    var shared: [String]?
    var available: [String]
    var missing: [String]
    var error: String?
    var servers: [Server]
    var relayed: [String]?
    var sync: Sync?
    var sync_available: Bool?
    /// `fichier` (config_file) ou `profils` (portée utilisateur des profils Claude Code).
    var source: String?
    var profiles: [String]?

    /// Où vivent les déclarations, pour les messages.
    var place: String {
        if source == "profils" { return L(format: "les profils Claude Code (%@)", (profiles ?? []).joined(separator: ", ")) }
        return config_file ?? "~/.claude/mcp-shared.json"
    }

    struct Sync: Decodable {
        var state: String
        var output: String?
        var ended_at: Int64?
    }

    struct Server: Decodable, Identifiable {
        var name: String
        var state: String
        var sessions: Int?
        var pid: Int?
        var starts: Int?
        var crashes: Int?
        var shareable: Bool?
        var refused: [String: Int]?
        var url: String?
        var last_error: String?
        var id: String { name }
    }
}

/// Serveurs MCP que le démon lance une seule fois et sert en HTTP local à toutes les sessions.
struct MCPBridgeSection: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @State private var status: MCPBridgeStatus?
    @State private var busy = false
    @State private var message: String?
    @State private var copied: String?
    /// Bascule à confirmer : (serveur, vers le relais ?).
    @State private var confirm: (name: String, relay: Bool)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Serveurs partagés par le démon").font(Typo.section).foregroundStyle(theme.muted)
                Spacer()
                if let s = status {
                    Toggle("Activer le pont", isOn: Binding(get: { s.enabled }, set: { enable($0) }))
                        .toggleStyle(.switch).controlSize(.small).disabled(busy)
                }
            }
            Text("Le démon lance une seule copie de chaque serveur coché et la sert à toutes les sessions. Cocher un serveur fait passer sa déclaration par le relais agco mcp-relais : une session utilise la copie partagée quand elle a la même déclaration, et lance sa propre copie sinon (démon arrêté, pont coupé).")
                .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
            if let message { Text(message).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled) }
            if let s = status {
                if let sync = s.sync { syncLine(sync) }
                if let e = s.error { Text(e).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled) }
                if !s.missing.isEmpty {
                    Text(L(format: "Partagés mais absents du fichier : %@", s.missing.joined(separator: ", ")))
                        .font(Typo.secondary).foregroundStyle(theme.warn)
                }
                if s.available.isEmpty {
                    Text(L(format: "Aucun serveur stdio déclaré dans %@.", s.place))
                        .font(Typo.secondary).foregroundStyle(theme.muted)
                } else {
                    ForEach(s.available, id: \.self) { name in row(name, s) }
                }
            } else {
                Text("Le démon ne répond pas.").font(Typo.secondary).foregroundStyle(theme.muted)
            }
        }
        .onAppear { load() }
        .onChange(of: model.lastDataAt) { _, _ in load() }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                            presenting: confirm) { c in
            Button(c.relay ? L("Partager par le relais") : L("Rendre la commande d'origine")) { declare(c.name, c.relay) }
        } message: { c in
            Text(confirmMessage(c))
        }
    }

    var confirmTitle: String {
        guard let c = confirm else { return "" }
        return c.relay ? L(format: "Faire passer « %@ » par le relais ?", c.name) : L(format: "Rendre à « %@ » sa commande d'origine ?", c.name)
    }

    func confirmMessage(_ c: (name: String, relay: Bool)) -> String {
        let place = status?.place ?? "~/.claude/mcp-shared.json"
        if status?.source == "profils" {
            if c.relay {
                return L(format: "Dans %@, la commande de « %@ » devient agco mcp-relais, qui garde la commande d'origine à la suite. Le changement passe par claude mcp (portée utilisateur). Les sessions déjà ouvertes gardent leur copie jusqu'à leur redémarrage.", place, c.name)
            }
            return L(format: "Dans %@, « %@ » retrouve sa commande d'origine, par claude mcp : chaque nouvelle session lancera de nouveau sa propre copie.", place, c.name)
        }
        let sync = status?.sync_available == true ? L("Les profils Claude Code sont ensuite resynchronisés par claude-mcp-sync.") : ""
        if c.relay {
            return L(format: "Dans %@, la commande de « %@ » devient agco mcp-relais, qui garde la commande d'origine à la suite. Une copie du fichier (.agt-bak) est gardée avant la première modification. %@ Les sessions déjà ouvertes gardent leur copie jusqu'à leur redémarrage.", place, c.name, sync)
        }
        return L(format: "Dans %@, « %@ » retrouve sa commande d'origine : chaque nouvelle session lancera de nouveau sa propre copie. %@", place, c.name, sync)
    }

    func syncLine(_ sync: MCPBridgeStatus.Sync) -> some View {
        let (text, color): (String, Color) = switch sync.state {
        case "en_cours": (L("Écriture dans les profils Claude Code en cours…"), theme.muted)
        case "ok": (L("Profils Claude Code à jour : les nouvelles sessions prennent la nouvelle déclaration."), theme.muted)
        default: (L(format: "Écriture dans les profils en échec : %@", sync.output ?? "?"), .red)
        }
        return Text(text).font(Typo.secondary).foregroundStyle(color).lineLimit(4).textSelection(.enabled)
    }

    func row(_ name: String, _ s: MCPBridgeStatus) -> some View {
        let on = (s.shared ?? []).contains(name)
        let relayed = (s.relayed ?? []).contains(name)
        let srv = s.servers.first { $0.name == name }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Toggle(isOn: Binding(get: { on }, set: { v in
                    if v, !relayed { confirm = (name, true) } else { share(name, v) }
                })) {
                    Text(name).font(Typo.body.weight(.semibold)).foregroundStyle(theme.text)
                }
                .toggleStyle(.checkbox).disabled(busy || !s.enabled)
                if relayed { Chip(text: L("via le relais"), tone: .accent).help(L("La déclaration passe par agco mcp-relais.")) }
                if s.enabled, on, let srv { Chip(text: Self.stateLabel(srv.state), tone: Self.tone(srv.state)) }
                Spacer()
                if s.enabled, on, let srv {
                    Text(Self.counts(srv)).font(Typo.secondary).monospacedDigit().foregroundStyle(theme.muted)
                }
            }
            if s.enabled, on, !relayed {
                HStack(spacing: 6) {
                    Text("Déclaration directe : chaque session lance encore sa propre copie.").font(Typo.secondary).foregroundStyle(theme.warn)
                    Button("Passer par le relais") { confirm = (name, true) }.buttonStyle(.borderless).font(Typo.secondary).disabled(busy)
                }
                if let url = srv?.url {
                    HStack(spacing: 6) {
                        Text(url).font(Typo.monoSmall).foregroundStyle(theme.muted).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        Button(copied == name ? "Copiée" : "Copier l'adresse") { copy(url, name) }
                            .buttonStyle(.borderless).font(Typo.secondary)
                    }
                }
            }
            if relayed, !on || !s.enabled {
                Text("Non partagé : le relais lance la commande d'origine, comme sans lui.").font(Typo.secondary).foregroundStyle(theme.muted)
            }
            if relayed {
                Button("Rendre la commande d'origine") { confirm = (name, false) }.buttonStyle(.borderless).font(Typo.secondary).disabled(busy)
            }
            if let srv, srv.shareable == false {
                Text(L(format: "Ne peut pas être partagé : le serveur a demandé %@ à sa session, ce que le pont refuse.", (srv.refused ?? [:]).keys.sorted().joined(separator: ", ")))
                    .font(Typo.secondary).foregroundStyle(theme.warn)
            }
            if s.enabled, on, let e = srv?.last_error, !e.isEmpty {
                Text(e).font(Typo.secondary).foregroundStyle(.red).lineLimit(3).textSelection(.enabled)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(theme.panel))
    }

    static func stateLabel(_ state: String) -> String {
        switch state {
        case "arrete": return L("arrêté")
        case "demarrage": return L("démarrage")
        case "pret": return L("prêt")
        case "relance": return L("relance")
        default: return state
        }
    }

    static func tone(_ state: String) -> Chip.Tone {
        switch state {
        case "pret": return .ok
        case "relance": return .warn
        default: return .neutral
        }
    }

    static func counts(_ srv: MCPBridgeStatus.Server) -> String {
        let sessions = srv.sessions ?? 0
        var parts = [sessions == 1 ? L("1 session") : L(format: "%lld sessions", sessions)]
        if let n = srv.starts, n > 0 { parts.append(n == 1 ? L("1 démarrage") : L(format: "%lld démarrages", n)) }
        if let n = srv.crashes, n > 0 { parts.append(n == 1 ? L("1 plantage") : L(format: "%lld plantages", n)) }
        return parts.joined(separator: " · ")
    }

    func copy(_ url: String, _ name: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
        copied = name
    }

    func load() {
        Task {
            guard let raw = try? await model.client.call("mcp.bridge.status") else { status = nil; return }
            status = try? raw.decode(MCPBridgeStatus.self)
        }
    }

    func enable(_ on: Bool) { run("mcp.bridge.enable", ["on": .bool(on)]) }
    func share(_ name: String, _ on: Bool) { run("mcp.bridge.share", ["name": .string(name), "shared": .bool(on)]) }
    func declare(_ name: String, _ relay: Bool) { run("mcp.bridge.declare", ["name": .string(name), "relay": .bool(relay)]) }

    func run(_ method: String, _ params: [String: JSONValue]) {
        busy = true
        Task {
            defer { busy = false }
            do {
                let raw = try await model.client.call(method, .object(params))
                status = try raw.decode(MCPBridgeStatus.self)
                message = nil
            } catch {
                message = "\(error)"
            }
        }
    }
}
