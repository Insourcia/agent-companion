import AgtCore
import Foundation

/// Bridge for shared MCP servers: one copy of each selected stdio server, exposed to all sessions at
/// `http://127.0.0.1:<port>/<server>/mcp`. Only the servers passed to `setServers` are served (allow
/// list, empty by default); any other address answers 404.
public final class MCPBridge: @unchecked Sendable {
    public let tuning: MCPTuning
    private let path: String
    private let lock = NSLock()
    private var hubs: [String: MCPHub] = [:]
    private var http: MCPHTTPServer!
    private var sweepTimer: DispatchSourceTimer?

    /// Name of the key file in the support folder: the daemon writes it, the relay reads it.
    public static let keyFileName = "mcp-bridge.key"

    /// `keyFile`: key that signs the session ids, kept from one daemon launch to the next.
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

    /// Interval of the SSE keep-alive comments (shortened in tests).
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

    /// Served servers. A server that is removed, or whose declaration changes, is stopped along with its sessions;
    /// those then get a 404 and Claude Code reinitializes (on the new server, or notices it is gone).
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
