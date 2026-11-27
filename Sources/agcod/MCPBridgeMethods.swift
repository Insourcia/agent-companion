import AgtCore
import AgtMCPBridge
import Foundation

/// Pont des serveurs MCP partagés, sur demande seulement : sans réglage `mcp_bridge`, rien n'écoute.
/// Réglage : `{"port": 4251, "config_file": "~/.claude/mcp-shared.json", "shared": ["tavily"]}`. `shared` est la
/// liste des serveurs servis, vide par défaut. Déclarations lues dans `config_file`, sinon dans
/// `~/.claude/mcp-shared.json` s'il existe, sinon dans la portée utilisateur des profils Claude Code.
extension Services {
    nonisolated(unsafe) static var mcpBridge: MCPBridge?
    nonisolated(unsafe) private static var mcpBridgeState = MCPBridgeState()
    /// Dernière synchronisation des profils après une bascule (`claude-mcp-sync`).
    nonisolated(unsafe) private static var mcpSync: JSONValue = .null
    /// Écritures dans les profils, une à la fois, dans l'ordre des demandes.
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
        /// `false` : pont coupé, la liste des serveurs partagés est gardée pour la prochaine activation.
        var enabled: Bool?

        var isOn: Bool { enabled ?? true }
        var resolvedPort: Int { port ?? Services.mcpBridgeDefaultPort }
        var resolvedFile: String { ((config_file ?? Services.mcpBridgeDefaultFile) as NSString).expandingTildeInPath }
    }

    /// D'où viennent les déclarations des serveurs.
    enum MCPDeclSource {
        /// Un fichier `{"mcpServers": …}` modifié en place (puis recopié dans les profils par `claude-mcp-sync`).
        case file(String)
        /// La portée utilisateur de chaque profil Claude Code (`.claude.json`), modifiée par `claude mcp`.
        case profiles([(label: String, configDir: String, file: URL)])
    }

    static func mcpSource(_ d: Daemon, _ setting: MCPBridgeSetting?) -> MCPDeclSource {
        if let f = setting?.config_file { return .file((f as NSString).expandingTildeInPath) }
        let shared = (mcpBridgeDefaultFile as NSString).expandingTildeInPath
        if FileManager.default.fileExists(atPath: shared) { return .file(shared) }
        return .profiles(toolProfiles(d).map { p in (p.label, p.configDir, MCPDeclarationFile.profileFile(configDir: p.configDir)) }
            .filter { FileManager.default.fileExists(atPath: $0.file.path) })
    }

    /// Serveurs stdio déclarés ; d'un profil à l'autre, la première déclaration d'un nom fait foi (une session dont
    /// la déclaration diffère passe par sa propre copie : l'empreinte ne correspond pas).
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

    /// Serveurs dont la déclaration passe par le relais (dans chaque profil qui le déclare, pour les profils).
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

    /// Dernière application du réglage, rendue par `mcp.bridge.status`.
    struct MCPBridgeState {
        var setting: MCPBridgeSetting?
        /// Réglage enregistré, même coupé : sa liste de serveurs reste affichée.
        var stored: MCPBridgeSetting?
        var available: [String] = []
        var missing: [String] = []
        var error: String?
    }

    static func startMCPBridge(_ d: Daemon) {
        applyMCPBridge(d)
        registerMCPBridgeMethods(d)
    }

    /// Met le pont en accord avec le réglage : démarré, relancé si le port change, arrêté si le réglage disparaît.
    /// Le fichier de déclarations est relu à chaque appel ; un serveur dont la déclaration a changé est relancé.
    @discardableResult
    static func applyMCPBridge(_ d: Daemon) -> MCPBridgeState {
        mcpBridgeLock.lock(); defer { mcpBridgeLock.unlock() }
        let stored = d.setting(mcpBridgeKey, as: MCPBridgeSetting.self)
        var st = MCPBridgeState(setting: stored?.isOn == true ? stored : nil, stored: stored)
        defer { mcpBridgeState = st }
        guard let setting = st.setting else {
            // Pont coupé : la liste des serveurs déclarés reste lisible pour l'écran Outils.
            st.available = ((try? readSpecs(mcpSource(d, stored))) ?? []).map(\.name)
            if let b = mcpBridge {
                b.stop()
                mcpBridge = nil
                AgtLog.shared.info("pont MCP arrêté (réglage retiré)")
            }
            return st
        }
        guard (1...65535).contains(setting.resolvedPort) else {
            st.error = "port \(setting.resolvedPort) hors de 1-65535"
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
                st.error = "démarrage du pont : \(error)"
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
        // Fichier illisible : on garde les serveurs déjà servis plutôt que de couper les sessions en cours.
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

    /// Chemin d'`agco` écrit dans les déclarations relayées : le lien `~/.local/bin/agco` posé par l'assistant
    /// quand il mène à cet `agco`, sinon celui du paquet de l'app.
    static func agcoPath() -> String {
        let bundled = (Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("agco").path) ?? "agco"
        let link = NSHomeDirectory() + "/.local/bin/agco"
        let real = { (p: String) in (try? FileManager.default.destinationOfSymbolicLink(atPath: p)).map { ($0 as NSString).standardizingPath } ?? p }
        if FileManager.default.isExecutableFile(atPath: link), real(link) == (bundled as NSString).standardizingPath { return link }
        return bundled
    }

    /// Script qui recopie le fichier de déclarations dans les profils (`claude-mcp-sync`), s'il existe à côté.
    static func syncScript(for file: String) -> String? {
        let script = NSHomeDirectory() + "/.claude/bin/claude-mcp-sync"
        guard file == (mcpBridgeDefaultFile as NSString).expandingTildeInPath,
              FileManager.default.isExecutableFile(atPath: script) else { return nil }
        return script
    }

    /// Écrit dans les profils en arrière-plan, une écriture à la fois ; l'état passe dans `mcp.bridge.status.sync`.
    /// `coalesce` : une recopie déjà en attente suffit (elle lira le fichier tel qu'il sera à son tour).
    static func enqueueSync(_ d: Daemon, coalesce: Bool = false, _ job: @escaping () -> (ok: Bool, output: String)) {
        let skip = mcpBridgeLock.withLock { () -> Bool in
            if coalesce, mcpScriptQueued { return true }
            if coalesce { mcpScriptQueued = true }
            if mcpSyncPending == 0 { mcpSyncFailures = [] }
            mcpSyncPending += 1
            mcpSync = ["state": "en_cours", "started_at": .int(Int64(Date().timeIntervalSince1970 * 1000))]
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
                    : ["state": "erreur", "output": .string(mcpSyncFailures.joined(separator: "\n")), "ended_at": now]
            }
            AgtLog.shared.info("pont MCP : écriture dans les profils \(ok ? "faite" : "en échec")")
            applyMCPBridge(d)
            d.server.notifyChanged(["mcp_bridge"])
        }
    }

    /// Recopie du fichier partagé dans les profils par son script (`claude-mcp-sync`).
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
        /// Relit le réglage et le fichier de déclarations (après un `settings.set` ou une édition du fichier).
        s.register("mcp.bridge.reload") { _ in
            applyMCPBridge(d)
            d.server.notifyChanged(["mcp_bridge"])
            return mcpBridgeStatus(d)
        }
        /// `{on}` : active ou coupe le pont ; la liste des serveurs partagés est gardée.
        s.register("mcp.bridge.enable") { p in
            guard let on = p?["on"]?.boolValue else { throw AgtError.invalid("on attendu") }
            var setting = d.setting(mcpBridgeKey, as: MCPBridgeSetting.self) ?? MCPBridgeSetting()
            setting.enabled = on ? nil : false
            try setSetting(d, mcpBridgeKey, try JSONValue.from(setting))
            applyMCPBridge(d)
            AgtLog.shared.info("pont MCP \(on ? "activé" : "coupé")")
            d.server.notifyChanged(["mcp_bridge"])
            return mcpBridgeStatus(d)
        }
        /// `{name, relay}` : fait passer la déclaration du serveur par le relais `agco mcp-relais` (et le partage), ou la
        /// rend à sa commande d'origine. Fichier partagé : seuls `command` et `args` de l'entrée changent, copie
        /// `.agt-bak` avant la première écriture, puis recopie dans les profils par `claude-mcp-sync` s'il existe.
        /// Profils Claude Code : `claude mcp remove` puis `add-json` dans chaque profil qui déclare le serveur.
        s.register("mcp.bridge.declare") { p in
            guard let name = p?["name"]?.stringValue, let relay = p?["relay"]?.boolValue else { throw AgtError.invalid("name et relay attendus") }
            var setting = d.setting(mcpBridgeKey, as: MCPBridgeSetting.self) ?? MCPBridgeSetting()
            let agco = agcoPath()
            switch mcpSource(d, setting) {
            case .file(let path):
                let url = URL(fileURLWithPath: path)
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw AgtError.notFound("fichier \(path) illisible") }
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
                // Rien à faire si chaque profil est déjà dans l'état voulu ; erreur si aucun ne déclare ce serveur.
                guard list.contains(where: { MCPDeclarationFile.userServers($0.file)[name]?["command"] != nil }) else {
                    throw AgtError.notFound("serveur stdio \(name) absent des profils Claude Code")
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
        /// `{name, shared}` : ajoute ou retire un serveur de la liste servie.
        s.register("mcp.bridge.share") { p in
            guard let name = p?["name"]?.stringValue, let on = p?["shared"]?.boolValue else { throw AgtError.invalid("name et shared attendus") }
            guard var setting = d.setting(mcpBridgeKey, as: MCPBridgeSetting.self), setting.isOn else {
                throw AgtError.refused("pont MCP désactivé : régler d'abord \(mcpBridgeKey)")
            }
            var list = setting.shared ?? []
            if on {
                let available = ((try? readSpecs(mcpSource(d, setting))) ?? []).map(\.name)
                guard available.contains(name) else {
                    throw AgtError.notFound("serveur stdio \(name) absent des déclarations")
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
