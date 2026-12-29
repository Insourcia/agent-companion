import AgtCore
import AppKit
import SwiftUI

/// MCP bridge state as returned by `mcp.bridge.status`.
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
    /// `fichier` (config_file) or `profils` (user scope of the Claude Code profiles).
    var source: String?
    var profiles: [String]?

    /// Where the declarations live, for messages.
    var place: String {
        if source == "profils" { return L(format: "the Claude Code profiles (%@)", (profiles ?? []).joined(separator: ", ")) }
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

/// MCP servers that the daemon launches only once and serves over local HTTP to all sessions.
struct MCPBridgeSection: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var model: AppModel
    @State private var status: MCPBridgeStatus?
    @State private var busy = false
    @State private var message: String?
    @State private var copied: String?
    /// Toggle to confirm: (server, to the relay?).
    @State private var confirm: (name: String, relay: Bool)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Servers shared by the daemon").font(Typo.section).foregroundStyle(theme.muted)
                Spacer()
                if let s = status {
                    Toggle("Enable the bridge", isOn: Binding(get: { s.enabled }, set: { enable($0) }))
                        .toggleStyle(.switch).controlSize(.small).disabled(busy)
                }
            }
            Text("The daemon runs a single copy of each checked server and serves it to every session. Checking a server routes its declaration through the agco mcp-relay relay: a session uses the shared copy when its declaration is the same, and runs its own copy otherwise (daemon stopped, bridge off).")
                .font(Typo.secondary).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
            if let message { Text(message).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled) }
            if let s = status {
                if let sync = s.sync { syncLine(sync) }
                if let e = s.error { Text(e).font(Typo.secondary).foregroundStyle(.red).textSelection(.enabled) }
                if !s.missing.isEmpty {
                    Text(L(format: "Shared but missing from the file: %@", s.missing.joined(separator: ", ")))
                        .font(Typo.secondary).foregroundStyle(theme.warn)
                }
                if s.available.isEmpty {
                    Text(L(format: "No stdio server declared in %@.", s.place))
                        .font(Typo.secondary).foregroundStyle(theme.muted)
                } else {
                    ForEach(s.available, id: \.self) { name in row(name, s) }
                }
            } else {
                Text("The daemon is not responding.").font(Typo.secondary).foregroundStyle(theme.muted)
            }
        }
        .onAppear { load() }
        .onChange(of: model.lastDataAt) { _, _ in load() }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                            presenting: confirm) { c in
            Button(c.relay ? L("Share through the relay") : L("Restore the original command")) { declare(c.name, c.relay) }
        } message: { c in
            Text(confirmMessage(c))
        }
    }

    var confirmTitle: String {
        guard let c = confirm else { return "" }
        return c.relay ? L(format: "Route “%@” through the relay?", c.name) : L(format: "Restore the original command of “%@”?", c.name)
    }

    func confirmMessage(_ c: (name: String, relay: Bool)) -> String {
        let place = status?.place ?? "~/.claude/mcp-shared.json"
        if status?.source == "profils" {
            if c.relay {
                return L(format: "In %@, the command of “%@” becomes agco mcp-relay, which keeps the original command after it. The change goes through claude mcp (user scope). Sessions already open keep their own copy until they restart.", place, c.name)
            }
            return L(format: "In %@, “%@” gets its original command back, through claude mcp: each new session will run its own copy again.", place, c.name)
        }
        let sync = status?.sync_available == true ? L("Claude Code profiles are then resynced by claude-mcp-sync.") : ""
        if c.relay {
            return L(format: "In %@, the command of “%@” becomes agco mcp-relay, which keeps the original command after it. A copy of the file (.agt-bak) is kept before the first change. %@ Sessions already open keep their own copy until they restart.", place, c.name, sync)
        }
        return L(format: "In %@, “%@” gets its original command back: each new session will run its own copy again. %@", place, c.name, sync)
    }

    func syncLine(_ sync: MCPBridgeStatus.Sync) -> some View {
        let (text, color): (String, Color) = switch sync.state {
        case "in_progress": (L("Updating Claude Code profiles…"), theme.muted)
        case "ok": (L("Claude Code profiles updated: new sessions pick up the new declaration."), theme.muted)
        default: (L(format: "Profile update failed: %@", sync.output ?? "?"), .red)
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
                if relayed { Chip(text: L("via the relay"), tone: .accent).help(L("The declaration goes through agco mcp-relay.")) }
                if s.enabled, on, let srv { Chip(text: Self.stateLabel(srv.state), tone: Self.tone(srv.state)) }
                Spacer()
                if s.enabled, on, let srv {
                    Text(Self.counts(srv)).font(Typo.secondary).monospacedDigit().foregroundStyle(theme.muted)
                }
            }
            if s.enabled, on, !relayed {
                HStack(spacing: 6) {
                    Text("Direct declaration: each session still runs its own copy.").font(Typo.secondary).foregroundStyle(theme.warn)
                    Button("Use the relay") { confirm = (name, true) }.buttonStyle(.borderless).font(Typo.secondary).disabled(busy)
                }
                if let url = srv?.url {
                    HStack(spacing: 6) {
                        Text(url).font(Typo.monoSmall).foregroundStyle(theme.muted).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        Button(copied == name ? "Address copied" : "Copy address") { copy(url, name) }
                            .buttonStyle(.borderless).font(Typo.secondary)
                    }
                }
            }
            if relayed, !on || !s.enabled {
                Text("Not shared: the relay runs the original command, as if it were not there.").font(Typo.secondary).foregroundStyle(theme.muted)
            }
            if relayed {
                Button("Restore the original command") { confirm = (name, false) }.buttonStyle(.borderless).font(Typo.secondary).disabled(busy)
            }
            if let srv, srv.shareable == false {
                Text(L(format: "Cannot be shared: the server asked its session for %@, which the bridge refuses.", (srv.refused ?? [:]).keys.sorted().joined(separator: ", ")))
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
        case "stopped": return L("stopped")
        case "starting": return L("starting")
        case "ready": return L("ready")
        case "backoff": return L("restarting")
        default: return state
        }
    }

    static func tone(_ state: String) -> Chip.Tone {
        switch state {
        case "ready": return .ok
        case "backoff": return .warn
        default: return .neutral
        }
    }

    static func counts(_ srv: MCPBridgeStatus.Server) -> String {
        let sessions = srv.sessions ?? 0
        var parts = [sessions == 1 ? L("1 session") : L(format: "%lld sessions", sessions)]
        if let n = srv.starts, n > 0 { parts.append(n == 1 ? L("1 start") : L(format: "%lld starts", n)) }
        if let n = srv.crashes, n > 0 { parts.append(n == 1 ? L("1 crash") : L(format: "%lld crashes", n)) }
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
