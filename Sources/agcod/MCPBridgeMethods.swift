import AgtCore
import AgtMCPBridge
import Foundation

/// Bridge for shared MCP servers, on request only: without the `mcp_bridge` setting, nothing listens.
/// Setting: `{"port": 4251, "config_file": "~/.claude/mcp-shared.json", "shared": ["tavily"]}`. `shared` is the
/// list of served servers, empty by default. Declarations read from `config_file`, otherwise from
/// `~/.claude/mcp-shared.json` if it exists, otherwise from the user scope of the Claude Code profiles.
extension Services {
    nonisolated(unsafe) static var mcpBridge: MCPBridge?
    nonisolated(unsafe) private static var mcpBridgeState = MCPBridgeState()
    /// Last profile sync after a switch (`claude-mcp-sync`).
    nonisolated(unsafe) private static var mcpSync: JSONValue = .null
    /// Writes to the profiles, one at a time, in request order.
    private static let mcpSyncQueue = DispatchQueue(label: "agcod.mcp.sync")
    nonisolated(unsafe) private static var mcpSyncPending = 0
    nonisolated(unsafe) private static var mcpScriptQueued = false
    nonisolated(unsafe) private static var mcpSyncFailures: [String] = []
    private static let mcpBridgeLock = NSLock()

    static let mcpBridgeKey = "mcp_bridge"
    static let mcpBridgeDefaultPort = 4251
    static let mcpBridgeDefaultFile = "~/.claude/mcp-shared.json"

    struct MCPBridgeSetting: Codable, Equatable {
        var port: Int?
        var config_file: String?
        var shared: [String]?
        /// `false`: bridge turned off, the list of shared servers is kept for the next activation.
        var enabled: Bool?

        var isOn: Bool { enabled ?? true }
        var resolvedPort: Int { port ?? Services.mcpBridgeDefaultPort }
        var resolvedFile: String { ((config_file ?? Services.mcpBridgeDefaultFile) as NSString).expandingTildeInPath }
    }

    /// Where the server declarations come from.
    enum MCPDeclSource {
        /// A `{"mcpServers": …}` file edited in place (then copied into the profiles by `claude-mcp-sync`).
        case file(String)
        /// The user scope of each Claude Code profile (`.claude.json`), edited by `claude mcp`.
        case profiles([(label: String, configDir: String, file: URL)])
    }

    static func mcpSource(_ d: Daemon, _ setting: MCPBridgeSetting?) -> MCPDeclSource {
        if let f = setting?.config_file { return .file((f as NSString).expandingTildeInPath) }
        let shared = (mcpBridgeDefaultFile as NSString).expandingTildeInPath
        if FileManager.default.fileExists(atPath: shared) { return .file(shared) }
        return .profiles(toolProfiles(d).map { p in (p.label, p.configDir, MCPDeclarationFile.profileFile(configDir: p.configDir)) }
            .filter { FileManager.default.fileExists(atPath: $0.file.path) })
    }

    /// Declared stdio servers; across profiles, the first declaration of a name wins (a session whose declaration
    /// differs goes through its own copy: the fingerprint does not match).
    static func readSpecs(_ src: MCPDeclSource) throws -> [MCPServerSpec] {
        switch src {
        case .file(let f): return try MCPSpecReader.read(URL(fileURLWithPath: f))
        case .profiles(let list):
            var seen: [String: MCPServerSpec] = [:]
            for p in list where !MCPDeclarationFile.userServers(p.file).isEmpty {
                for spec in (try? MCPSpecReader.read(p.file)) ?? [] where seen[spec.name] == nil { seen[spec.name] = spec }
            }
            return seen.values.sorted { $0.name < $1.name }
        }
    }

    /// Servers whose declaration goes through the relay (in each profile declaring it, for the profiles).
    static func relayedNames(_ src: MCPDeclSource) -> [String] {
        switch src {
        case .file(let f): return MCPDeclarationFile.relayed(URL(fileURLWithPath: f))
        case .profiles(let list):
            var all: [String: Bool] = [:]
            for p in list {
                for (name, entry) in MCPDeclarationFile.userServers(p.file) where entry["command"] != nil {
                    all[name] = (all[name] ?? true) && MCPDeclarationFile.isRelayed(entry)
                }
            }
            return all.filter(\.value).keys.sorted()
        }
    }

    /// Last application of the setting, returned by `mcp.bridge.status`.
    struct MCPBridgeState {
        var setting: MCPBridgeSetting?
        /// Saved setting, even when turned off: its list of servers stays displayed.
        var stored: MCPBridgeSetting?
        var available: [String] = []
        var missing: [String] = []
        var error: String?
    }

    static func startMCPBridge(_ d: Daemon) {
        applyMCPBridge(d)
        registerMCPBridgeMethods(d)
    }

    /// Brings the bridge in line with the setting: started, restarted if the port changes, stopped if the setting
    /// goes away. The declarations file is reread on each call; a server whose declaration changed is restarted.
    @discardableResult
    static func applyMCPBridge(_ d: Daemon) -> MCPBridgeState {
        mcpBridgeLock.lock(); defer { mcpBridgeLock.unlock() }
        let stored = d.setting(mcpBridgeKey, as: MCPBridgeSetting.self)
        var st = MCPBridgeState(setting: stored?.isOn == true ? stored : nil, stored: stored)
        defer { mcpBridgeState = st }
        guard let setting = st.setting else {
            // Bridge turned off: the list of declared servers stays readable for the Tools screen.
            st.available = ((try? readSpecs(mcpSource(d, stored))) ?? []).map(\.name)
            if let b = mcpBridge {
                b.stop()
                mcpBridge = nil
                AgtLog.shared.info("pont MCP arrêté (réglage retiré)")
            }
            return st
        }
        guard (1...65535).contains(setting.resolvedPort) else {
            st.error = L(format: "port %@ outside 1-65535", "\(setting.resolvedPort)")
            return st
        }
        if let b = mcpBridge, Int(b.port) != setting.resolvedPort {
            b.stop()
            mcpBridge = nil
        }
        if mcpBridge == nil {
            do {
                let b = try MCPBridge(port: UInt16(setting.resolvedPort), keyFile: d.paths.supportDir.appendingPathComponent(MCPBridge.keyFileName))
                try b.start()
                mcpBridge = b
            } catch {
                st.error = L(format: "bridge startup: %@", "\(error)")
                AgtLog.shared.error("pont MCP : \(error)")
                return st
            }
        }
        let wanted = Set(setting.shared ?? [])
        var specs: [MCPServerSpec] = []
        do {
            specs = try readSpecs(mcpSource(d, setting))
        } catch {
            st.error = "\(error)"
            AgtLog.shared.warn("pont MCP : \(error)")
        }
        st.available = specs.map(\.name)
        st.missing = wanted.subtracting(st.available).sorted()
        // Unreadable file: keep the servers already served rather than cut off running sessions.
        if st.error == nil { mcpBridge?.setServers(specs.filter { wanted.contains($0.name) }) }
        return st
    }

    static func mcpBridgeStatus(_ d: Daemon) -> JSONValue {
        mcpBridgeLock.lock(); let st = mcpBridgeState; let b = mcpBridge; mcpBridgeLock.unlock()
        var o: [String: JSONValue] = ["enabled": .bool(st.setting != nil), "running": .bool(b != nil)]
        if let s = st.setting ?? st.stored {
            o["port"] = .int(Int64(s.resolvedPort))
            o["shared"] = .array((s.shared ?? []).map(JSONValue.string))
        }
        let src = mcpSource(d, st.setting ?? st.stored)
        switch src {
        case .file(let f):
            o["source"] = "fichier"
            o["config_file"] = .string(f)
            o["sync_available"] = .bool(syncScript(for: f) != nil)
        case .profiles(let list):
            o["source"] = "profils"
            o["profiles"] = .array(list.map { .string($0.label) })
            o["sync_available"] = false
        }
        o["available"] = .array(st.available.map(JSONValue.string))
        o["missing"] = .array(st.missing.map(JSONValue.string))
        o["error"] = st.error.map(JSONValue.string) ?? .null
        o["servers"] = b?.status()["servers"] ?? .array([])
        o["relayed"] = .array(relayedNames(src).map(JSONValue.string))
        o["agco"] = .string(agcoPath())
        o["sync"] = mcpBridgeLock.withLock { mcpSync }
        return .object(o)
    }

    /// `agco` path written into relayed declarations: the `~/.local/bin/agco` link set up by the assistant
    /// when it points to this `agco`, otherwise the one in the app bundle.
    static func agcoPath() -> String {
        let bundled = (Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("agco").path) ?? "agco"
        let link = NSHomeDirectory() + "/.local/bin/agco"
        let real = { (p: String) in (try? FileManager.default.destinationOfSymbolicLink(atPath: p)).map { ($0 as NSString).standardizingPath } ?? p }
        if FileManager.default.isExecutableFile(atPath: link), real(link) == (bundled as NSString).standardizingPath { return link }
        return bundled
    }

    /// Script that copies the declarations file into the profiles (`claude-mcp-sync`), if it exists alongside.
    static func syncScript(for file: String) -> String? {
        let script = NSHomeDirectory() + "/.claude/bin/claude-mcp-sync"
        guard file == (mcpBridgeDefaultFile as NSString).expandingTildeInPath,
              FileManager.default.isExecutableFile(atPath: script) else { return nil }
        return script
    }

    /// Writes to the profiles in the background, one write at a time; the state goes into `mcp.bridge.status.sync`.
    /// `coalesce`: one copy already pending is enough (it will read the file as it is when its turn comes).
    static func enqueueSync(_ d: Daemon, coalesce: Bool = false, _ job: @escaping () -> (ok: Bool, output: String)) {
        let skip = mcpBridgeLock.withLock { () -> Bool in
            if coalesce, mcpScriptQueued { return true }
            if coalesce { mcpScriptQueued = true }
            if mcpSyncPending == 0 { mcpSyncFailures = [] }
            mcpSyncPending += 1
            mcpSync = ["state": "in_progress", "started_at": .int(Int64(Date().timeIntervalSince1970 * 1000))]
            return false
        }
        if skip { return }
        d.server.notifyChanged(["mcp_bridge"])
        mcpSyncQueue.async {
            if coalesce { mcpBridgeLock.withLock { mcpScriptQueued = false } }
            let (ok, output) = job()
            mcpBridgeLock.withLock {
                mcpSyncPending -= 1
                if !ok { mcpSyncFailures.append(output) }
                let now = JSONValue.int(Int64(Date().timeIntervalSince1970 * 1000))
                if mcpSyncPending > 0 { return }
                mcpSync = mcpSyncFailures.isEmpty
                    ? ["state": "ok", "output": .string(output), "ended_at": now]
                    : ["state": "error", "output": .string(mcpSyncFailures.joined(separator: "\n")), "ended_at": now]
            }
            AgtLog.shared.info("pont MCP : écriture dans les profils \(ok ? "faite" : "en échec")")
            applyMCPBridge(d)
            d.server.notifyChanged(["mcp_bridge"])
        }
    }

    /// Copies the shared file into the profiles through its script (`claude-mcp-sync`).
    static func runScript(_ script: String) -> (ok: Bool, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: script)
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = MCPSpecReader.defaultPath()
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        do {
            try p.run()
            let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 180, execute: timer)
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            timer.cancel()
            let text = String(decoding: data, as: UTF8.self).split(separator: "\n").suffix(6).joined(separator: "\n")
            return (p.terminationStatus == 0, text)
        } catch {
            return (false, "\(error)")
        }
    }

    static func registerMCPBridgeMethods(_ d: Daemon) {
        let s = d.server
        s.register("mcp.bridge.status") { _ in mcpBridgeStatus(d) }
        /// Rereads the setting and the declarations file (after a `settings.set` or an edit of the file).
        s.register("mcp.bridge.reload") { _ in
            applyMCPBridge(d)
            d.server.notifyChanged(["mcp_bridge"])
            return mcpBridgeStatus(d)
        }
        /// `{on}`: turns the bridge on or off; the list of shared servers is kept.
        s.register("mcp.bridge.enable") { p in
            guard let on = p?["on"]?.boolValue else { throw AgtError.invalid(L("on expected")) }
            var setting = d.setting(mcpBridgeKey, as: MCPBridgeSetting.self) ?? MCPBridgeSetting()
            setting.enabled = on ? nil : false
            try setSetting(d, mcpBridgeKey, try JSONValue.from(setting))
            applyMCPBridge(d)
            AgtLog.shared.info("pont MCP \(on ? "activé" : "coupé")")
            d.server.notifyChanged(["mcp_bridge"])
            return mcpBridgeStatus(d)
        }
        /// `{name, relay}`: routes the server's declaration through the `agco mcp-relay` relay (and shares it), or
        /// gives it back its original command. Shared file: only the entry's `command` and `args` change, a
        /// `.agt-bak` copy before the first write, then a copy into the profiles by `claude-mcp-sync` if it exists.
        /// Claude Code profiles: `claude mcp remove` then `add-json` in each profile declaring the server.
        s.register("mcp.bridge.declare") { p in
            guard let name = p?["name"]?.stringValue, let relay = p?["relay"]?.boolValue else { throw AgtError.invalid(L("name and relay expected")) }
            var setting = d.setting(mcpBridgeKey, as: MCPBridgeSetting.self) ?? MCPBridgeSetting()
            let agco = agcoPath()
            switch mcpSource(d, setting) {
            case .file(let path):
                let url = URL(fileURLWithPath: path)
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw AgtError.notFound(L(format: "unreadable file %@", path)) }
                let edited: String?
                do { edited = try MCPDeclarationFile.setRelay(text, name: name, relay: relay, agco: agco) } catch {
                    throw AgtError.refused("\(error)")
                }
                if let edited {
                    try MCPDeclarationFile.write(edited, to: url)
                    AgtLog.shared.info("pont MCP : déclaration de \(name) \(relay ? "relayée" : "rendue à sa commande d'origine") dans \(path)")
                    if let script = syncScript(for: path) { enqueueSync(d, coalesce: true) { runScript(script) } }
                }
            case .profiles(let list):
                let todo = list.compactMap { prof -> ((label: String, configDir: String, file: URL), [String: Any])? in
                    guard let entry = MCPDeclarationFile.userServers(prof.file)[name],
                          let next = MCPDeclarationFile.relayEntry(entry, name: name, relay: relay, agco: agco) else { return nil }
                    return (prof, next)
                }
                // Nothing to do if every profile is already in the wanted state; error if none declares this server.
                guard list.contains(where: { MCPDeclarationFile.userServers($0.file)[name]?["command"] != nil }) else {
                    throw AgtError.notFound(L(format: "stdio server %@ missing from the Claude Code profiles", name))
                }
                for (prof, entry) in todo {
                    enqueueSync(d) { MCPDeclarationFile.redeclare(name, entry: entry, label: prof.label, configDir: prof.configDir, file: prof.file) }
                }
            }
            if relay, setting.isOn {
                var list = setting.shared ?? []
                if !list.contains(name) { list.append(name) }
                setting.shared = list.sorted()
                try setSetting(d, mcpBridgeKey, try JSONValue.from(setting))
            }
            applyMCPBridge(d)
            d.server.notifyChanged(["mcp_bridge"])
            return mcpBridgeStatus(d)
        }
        /// `{name, shared}`: adds or removes a server from the served list.
        s.register("mcp.bridge.share") { p in
            guard let name = p?["name"]?.stringValue, let on = p?["shared"]?.boolValue else { throw AgtError.invalid(L("name and shared expected")) }
            guard var setting = d.setting(mcpBridgeKey, as: MCPBridgeSetting.self), setting.isOn else {
                throw AgtError.refused(L(format: "MCP bridge off: set %@ first", mcpBridgeKey))
            }
            var list = setting.shared ?? []
            if on {
                let available = ((try? readSpecs(mcpSource(d, setting))) ?? []).map(\.name)
                guard available.contains(name) else {
                    throw AgtError.notFound(L(format: "stdio server %@ missing from the declarations", name))
                }
                if !list.contains(name) { list.append(name) }
            } else {
                list.removeAll { $0 == name }
            }
            setting.shared = list.sorted()
            try setSetting(d, mcpBridgeKey, try JSONValue.from(setting))
            applyMCPBridge(d)
            AgtLog.shared.info("pont MCP : \(name) \(on ? "partagé" : "retiré")")
            d.server.notifyChanged(["mcp_bridge"])
            return mcpBridgeStatus(d)
        }
    }
}
