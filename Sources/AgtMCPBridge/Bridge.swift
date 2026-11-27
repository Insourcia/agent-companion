import AgtCore
import Foundation

/// Pont des serveurs MCP partagés : une copie de chaque serveur stdio retenu, exposée à toutes les sessions sur
/// `http://127.0.0.1:<port>/<serveur>/mcp`. Seuls les serveurs passés à `setServers` sont servis (liste
/// d'autorisation, vide par défaut) ; toute autre adresse répond 404.
public final class MCPBridge: @unchecked Sendable {
    public let tuning: MCPTuning
    private let path: String
    private let lock = NSLock()
    private var hubs: [String: MCPHub] = [:]
    private var http: MCPHTTPServer!
    private var sweepTimer: DispatchSourceTimer?

    /// Nom du fichier de la clé dans le dossier de support : le démon l'écrit, le relais la lit.
    public static let keyFileName = "mcp-bridge.key"

    /// `keyFile` : clé qui signe les identifiants de session, gardée d'un lancement du démon à l'autre.
    public init(port: UInt16, keyFile: URL, path: String = MCPSpecReader.defaultPath(), tuning: MCPTuning = MCPTuning()) throws {
        self.path = path
        self.tuning = tuning
        let tokens = try SessionTokens(keyFile: keyFile)
        http = MCPHTTPServer(port: port, tokens: tokens) { [weak self] name in self?.hub(name) }
    }

    public var port: UInt16 { http.port }

    public func url(for name: String) -> String {
        "http://127.0.0.1:\(port)/\(name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name)/mcp"
    }

    /// Délai des commentaires SSE de maintien (réduit dans les tests).
    public var keepAlive: Double {
        get { http.keepAlive }
        set { http.keepAlive = newValue }
    }

    func hub(_ name: String) -> MCPHub? {
        lock.lock(); defer { lock.unlock() }
        return hubs[name]
    }

    public func start() throws {
        try http.start()
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 60, repeating: 60)
        t.setEventHandler { [weak self] in self?.sweep() }
        sweepTimer = t
        t.resume()
        AgtLog.shared.info("pont MCP à l'écoute sur 127.0.0.1:\(port)")
    }

    public func sweep(now: Date = Date()) {
        lock.lock(); let all = Array(hubs.values); lock.unlock()
        for h in all { h.sweep(now: now) }
    }

    /// Serveurs servis. Un serveur retiré, ou dont la déclaration change, est arrêté avec ses sessions ; celles-ci
    /// reçoivent ensuite un 404 et Claude Code se réinitialise (sur le nouveau serveur, ou constate sa disparition).
    public func setServers(_ specs: [MCPServerSpec]) {
        lock.lock()
        var removed: [MCPHub] = []
        let wanted = Dictionary(specs.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        for (name, h) in hubs where wanted[name] != h.spec {
            removed.append(h)
            hubs[name] = nil
        }
        for (name, s) in wanted where hubs[name] == nil { hubs[name] = MCPHub(spec: s, path: path, tuning: tuning) }
        lock.unlock()
        for h in removed { h.shutdown() }
    }

    public var serverNames: [String] {
        lock.lock(); defer { lock.unlock() }
        return hubs.keys.sorted()
    }

    public func status() -> JSONValue {
        lock.lock(); let all = hubs.values.sorted { $0.spec.name < $1.spec.name }; lock.unlock()
        return ["port": .int(Int64(port)), "servers": .array(all.map { h in
            var o = h.status().objectValue ?? [:]
            o["url"] = .string(url(for: h.spec.name))
            return .object(o)
        })]
    }

    public func stop() {
        sweepTimer?.cancel()
        sweepTimer = nil
        http.stop()
        lock.lock(); let all = Array(hubs.values); hubs.removeAll(); lock.unlock()
        for h in all { h.shutdown() }
    }
}
